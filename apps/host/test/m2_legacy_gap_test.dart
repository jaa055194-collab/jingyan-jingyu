/// M2 独立验收（verify-m2）：旧库缺号盘点 / 删除补标。
///
/// 复现路径：用 1308 之前的迁移集建库（真实 `SqliteMessageStore` 追加消息、真实
/// `SqliteDepartureStore.purge` 产生保留群缺号），先升级到 1309（P1-01/P2-01 已
/// 发布但尚无旧缺号盘点），再升级到当前完整迁移集。此时 `message_seq_deletions`
/// 为空，差集同步返回 500 `message sequence gap`，账号导出按坏页失败。
///
/// 断言目标：旧缺号盘点能把**可证明**的离开删除补标（同步/导出恢复、幂等），而
/// 没有离开证据的损坏缺号永远不被标成已删除，也不会让坏页悄悄通过。
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/chat_history_export_source.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/message_seq_deletions.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _AllowAll implements MembershipCheck, HistoryMembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => true;

  @override
  Future<bool> canRead(String accountId, String conversationId) async => true;

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) async =>
      1;
}

/// 1308 引入删除标记；1310 是 B1 升级框架。旧库只到 1308 之前。
List<Migration> _planUpTo(int version) => [
  for (final migration in defaultMigrationPlan())
    if (migration.version <= version) migration,
];

void main() {
  late Directory temp;
  late AesGcmColumnCipher cipher;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('m2-legacy-gap-');
    cipher = AesGcmColumnCipher.dartBackend(List<int>.generate(32, (i) => i));
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<SqliteDatabase> openDb(String name, List<Migration> plan) =>
      SqliteDatabase.open(
        '${temp.path}${Platform.pathSeparator}$name',
        migrations: plan,
      );

  Future<void> seedAccount(Database db, String id) => db.execute(
    'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
    'password_hash, failed_passwords, locked_until) '
    "VALUES (?, ?, 'human', ?, 0, 'hash', 0, 0)",
    [id, id, id == 'admin' ? 1 : 0],
  );

  Future<void> seedGroup(Database db, List<String> members) async {
    await db.execute(
      'INSERT INTO social_conversations'
      '(id, owner_account_id, name, history_visibility, created_at) '
      "VALUES ('g', 'admin', '群', 'all', 0)",
    );
    for (final member in members) {
      await db.execute(
        'INSERT INTO social_members'
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, 0, 1)',
        ['g', member],
      );
    }
  }

  Future<SqliteMessageStore> storeFor(SqliteDatabase db) async =>
      SqliteMessageStore(database: db, cipher: cipher);

  Future<int> appendText(
    SqliteMessageStore store,
    String sender,
    String text,
  ) => store
      .append(
        conversationId: 'g',
        senderId: sender,
        clientMsgId: 'cm-$text',
        kind: MessageKind.text,
        body: {'text': text},
      )
      .then((result) => result.value.message.seq);

  /// 真实旧库：1308 之前建库，b/c 在 1308 之前离开（没有任何删除标记），
  /// 再升级到 1309（线上已发布状态），[corruptSeq] 模拟一条无证据的损坏缺号。
  Future<SqliteDatabase> legacyDatabase({
    bool departure = true,
    int? corruptSeq,
    List<(String, String)>? script,
  }) async {
    var db = await openDb('legacy.sqlite', _planUpTo(1307));
    await seedAccount(db, 'admin');
    await seedAccount(db, 'b');
    await seedAccount(db, 'c');
    await seedGroup(db, ['admin', 'b', 'c']);
    final store = await storeFor(db);
    final steps =
        script ??
        <(String, String)>[
          ('admin', 'a1'), // 1
          ('b', 'b2'), // 2
          ('admin', 'a3'), // 3
          ('c', 'c4'), // 4
          ('c', 'c5'), // 5
        ];
    for (final (sender, text) in steps) {
      await appendText(store, sender, text);
    }
    if (departure) {
      final departures = SqliteDepartureStore(database: db);
      await departures.purge('b', aiDisposition: AiDisposition.delete);
      await departures.purge('c', aiDisposition: AiDisposition.delete);
    }
    if (corruptSeq != null) {
      // 存储损坏：没有任何离开/删除证据的物理缺行。
      await db.execute('DELETE FROM messages WHERE seq = ?', [corruptSeq]);
    }
    await db.close();

    // 已发布的 P1-01/P2-01 版本只建表，不做旧缺号盘点。
    db = await openDb('legacy.sqlite', _planUpTo(1309));
    final marked = await db.query('SELECT seq FROM message_seq_deletions');
    expect(marked, isEmpty, reason: '旧库升级后没有任何删除标记（复现前置条件）');
    await db.close();
    return openDb('legacy.sqlite', defaultMigrationPlan());
  }

  Future<MessagesModule> moduleFor(SqliteDatabase db) async {
    final services = HostServices();
    final membership = _AllowAll();
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(
      store: await storeFor(db),
      deletions: SqliteMessageDeletionLog(database: db),
    );
    await module.configure(services);
    return module;
  }

  Future<Map<String, Object?>> syncPage(
    MessagesModule module,
    String afterSeq,
  ) async {
    final router = Router();
    module.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'admin', deviceId: 'device'),
    );
    final response = await pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', 'g'),
        query: {'afterSeq': afterSeq},
      ),
    );
    return {'status': response.status, 'json': response.json};
  }

  Future<Result<ExportBundle>> exportAccount(SqliteDatabase db) async {
    final store = await storeFor(db);
    return ExportService(
      source: ChatHistoryExportSource(
        listConversationIds: (_) async => ['g'],
        firstVisibleSeq: (_, _) async => 1,
        readVisibilitySnapshot: (_, ids) async => {for (final id in ids) id: 1},
        headSeq: store.headSeq,
        readPage: store.since,
        deletions: SqliteMessageDeletionLog(database: db),
        pageSize: 2,
      ),
    ).export('admin');
  }

  Future<Set<int>> markersOf(SqliteDatabase db) async => {
    for (final row in await db.query(
      "SELECT seq FROM message_seq_deletions WHERE conversation_id = 'g'",
    ))
      row['seq']! as int,
  };

  Future<void> runBackfill(SqliteDatabase db) async {
    await LegacySeqGapBackfill(database: db).runAndCutover();
  }

  test('旧离开缺号：盘点补标后差集与导出恢复，且可重复执行', () async {
    final db = await legacyDatabase();
    addTearDown(db.close);
    final module = await moduleFor(db);

    // 复现前置：旧缺号让新设备同步失败。
    final before = await syncPage(module, '0');
    expect((before['json'] as Map)['error'], 'internal');

    await runBackfill(db);
    expect(await markersOf(db), {2, 4, 5}, reason: '只补标有离开证据的序号');

    final fresh = await syncPage(module, '0');
    expect(fresh['status'], 200);
    expect(
      ((fresh['json'] as Map)['messages'] as List).map(
        (row) => (row as Map)['seq'],
      ),
      [1, 3],
    );
    expect((fresh['json'] as Map)['deletedSeqs'], [2]);
    expect((fresh['json'] as Map).containsKey('nextAfterSeq'), isFalse);

    // 新消息继续单调分配，已分配序号不被回收。
    final store = await storeFor(db);
    expect(await appendText(store, 'admin', 'a6'), 6);
    final next = await syncPage(module, '3');
    expect(next['status'], 200);
    expect(
      ((next['json'] as Map)['messages'] as List).map(
        (row) => (row as Map)['seq'],
      ),
      [6],
    );
    expect((next['json'] as Map)['deletedSeqs'], [4, 5]);

    final exported = await exportAccount(db);
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
    final rows = exported.value
        .file('conversations/g.jsonl')!
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .map((line) => jsonDecode(line) as Map<String, Object?>)
        .toList();
    expect(rows.map((row) => row['seq']), [1, 3, 6]);
    expect(rows.map((row) => (row['body'] as Map)['text']), ['a1', 'a3', 'a6']);

    // 幂等：再次盘点不改变任何标记；升级状态不重复计数。
    await runBackfill(db);
    expect(await markersOf(db), {2, 4, 5});
    final report = await LegacySeqGapBackfill(database: db).reconcile();
    // ignore: avoid_print
    print('legacy gap reconcile: $report');
  });

  test('无离开证据的损坏缺号：补标不得把它标成已删除', () async {
    final db = await legacyDatabase(departure: false, corruptSeq: 2);
    addTearDown(db.close);
    await runBackfill(db);
    expect(await markersOf(db), isEmpty, reason: '损坏缺号不是合法删除');

    final module = await moduleFor(db);
    final response = await syncPage(module, '0');
    expect(response['status'], 500);
    expect((response['json'] as Map)['error'], 'internal');
    final exported = await exportAccount(db);
    expect(exported.isOk, isFalse);
    expect(exported.failureOrNull!.code, FailureCode.internal);
  });

  test('离开缺号与损坏缺号混合：损坏序号绝不补标，坏页仍然失败', () async {
    // b/c 离开留下合法缺号 2、4、5；seq 3 是没有任何证据的损坏缺行（b/c 的消息
    // 已被离开流程删除，只有 admin 的 seq 3 还活着，删它才会留下无证据缺号）。
    final db = await legacyDatabase(corruptSeq: 3);
    addTearDown(db.close);
    await runBackfill(db);
    final markers = await markersOf(db);
    expect(markers.contains(3), isFalse, reason: '损坏缺号不得被补标成删除');
    // ignore: avoid_print
    print('mixed-case markers: $markers');

    final module = await moduleFor(db);
    final response = await syncPage(module, '0');
    expect(response['status'], 500, reason: '仍有无法解释的缺号必须失败');
    final exported = await exportAccount(db);
    expect(exported.isOk, isFalse, reason: '${exported.failureOrNull}');
  });

  test('保留群全部消息都属于离开者：补标后可同步为空且导出成功', () async {
    final db = await legacyDatabase(
      script: [('b', 'b1'), ('c', 'c2'), ('b', 'b3')],
    );
    addTearDown(db.close);
    await runBackfill(db);
    expect(await markersOf(db), {1, 2, 3}, reason: '全部缺号都可由墓碑守恒证明');

    final module = await moduleFor(db);
    final page = await syncPage(module, '0');
    expect(page['status'], 200, reason: '${page['json']}');
    expect((page['json'] as Map)['messages'] as List, isEmpty);
    expect((page['json'] as Map)['hasMore'], isFalse);

    final exported = await exportAccount(db);
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
    final rows = (exported.value.file('conversations/g.jsonl') ?? '')
        .split('\n')
        .where((line) => line.trim().isNotEmpty);
    expect(rows, isEmpty, reason: '导出只含保留内容（这里没有保留行）');
  });

  test('离开流程的 AI 清扫删除保留群消息时也留下可证明的删除标记', () async {
    // AI disposition=delete 的清扫路径同样会在保留群留下缺号；这条路径也必须
    // 写删除标记，否则新设备同步/账号导出会在真实离开后立即失败。
    final db = await openDb('ai.sqlite', defaultMigrationPlan());
    addTearDown(db.close);
    await seedAccount(db, 'admin');
    await seedAccount(db, 'owner');
    // AI 账号必须满足 account 的 kind CHECK：kind='ai' 时 password_hash 为 NULL。
    await db.execute(
      'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
      'password_hash, failed_passwords, locked_until) '
      "VALUES ('ai1', 'ai1', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute(
      "INSERT INTO ai_operator(ai_id, operator_id) VALUES ('ai1', 'owner')",
    );
    await seedGroup(db, ['admin', 'owner', 'ai1']);
    final store = await storeFor(db);
    await appendText(store, 'admin', 'a1'); // 1
    await appendText(store, 'ai1', 'ai2'); // 2
    await appendText(store, 'admin', 'a3'); // 3
    await appendText(store, 'ai1', 'ai4'); // 4
    await appendText(store, 'admin', 'a5'); // 5

    await SqliteDepartureStore(
      database: db,
    ).purge('owner', aiDisposition: AiDisposition.delete);

    // ignore: avoid_print
    print('ai purge markers: ${await markersOf(db)}');
    final module = await moduleFor(db);
    final response = await syncPage(module, '0');
    expect(response['status'], 200, reason: '${response['json']}');
    final exported = await exportAccount(db);
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
  });
}
