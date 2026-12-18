/// M2 独立验收（verify-m2）：独立副本重排（P1-02）。
///
/// 用真实导出（`ExportService` + `ChatHistoryExportSource`）、真实导入落库
/// （`ImportService` + `SqliteImportSink`）与真实差集路由验证：
/// * 中途入群成员的导出是首序号 3 的可见后缀；导入空宿主后成为连续 seq 1..N、
///   `first_visible_seq=1`，重启/重开后会话可读回，客户端从 0 拉取不遇格式错误；
/// * 带合法离开删除空洞的导出（1,3,4,5）导入后不再有空洞；再次导出序号连续；
/// * 导入后新消息继续使用更大的 seq。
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
import 'package:jingyu_host/src/lifecycle/import.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_import_sink.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/message_seq_deletions.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// 真实成员/历史下界：直接读取 `social_members`。
class _SqlMembership implements MembershipCheck, HistoryMembershipCheck {
  _SqlMembership(this.db);
  final Database db;

  @override
  Future<bool> canPost(String accountId, String conversationId) =>
      canRead(accountId, conversationId);

  @override
  Future<bool> canRead(String accountId, String conversationId) async {
    final rows = await db.query(
      'SELECT 1 FROM social_members WHERE conversation_id = ? AND account_id = ?',
      [conversationId, accountId],
    );
    return rows.isNotEmpty;
  }

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) async {
    final rows = await db.query(
      'SELECT first_visible_seq FROM social_members '
      'WHERE conversation_id = ? AND account_id = ?',
      [conversationId, accountId],
    );
    if (rows.isEmpty) return null;
    return rows.single['first_visible_seq']! as int;
  }
}

void main() {
  late Directory temp;
  late AesGcmColumnCipher cipher;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('m2-copy-');
    cipher = AesGcmColumnCipher.dartBackend(List<int>.generate(32, (i) => i));
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<SqliteDatabase> openDb(String name) => SqliteDatabase.open(
    '${temp.path}${Platform.pathSeparator}$name',
    migrations: defaultMigrationPlan(),
  );

  Future<void> seedAccount(Database db, String id, {bool ai = false}) =>
      db.execute(
        'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
        'password_hash, failed_passwords, locked_until) '
        'VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
        [id, id, ai ? 'ai' : 'human', ai ? null : 'hash'],
      );

  Future<void> seedGroup(
    Database db,
    List<(String account, int floor)> members,
  ) async {
    await db.execute(
      'INSERT INTO social_conversations'
      '(id, owner_account_id, name, history_visibility, created_at) '
      "VALUES ('g', 'admin', '群', 'all', 0)",
    );
    for (final (account, floor) in members) {
      await db.execute(
        'INSERT INTO social_members'
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, 0, ?)',
        ['g', account, floor],
      );
    }
  }

  Future<int> append(SqliteDatabase db, String sender, String text) async {
    final store = SqliteMessageStore(database: db, cipher: cipher);
    final result = await store.append(
      conversationId: 'g',
      senderId: sender,
      clientMsgId: 'cm-$text',
      kind: MessageKind.text,
      body: {'text': text},
    );
    return result.value.message.seq;
  }

  Future<ExportBundle> exportFor(SqliteDatabase db, String owner) async {
    final store = SqliteMessageStore(database: db, cipher: cipher);
    final membership = _SqlMembership(db);
    final result = await ExportService(
      source: ChatHistoryExportSource(
        listConversationIds: (_) async => ['g'],
        firstVisibleSeq: (account, conversation) =>
            membership.firstVisibleSeq(account, conversation),
        readVisibilitySnapshot: (account, ids) async {
          final snapshot = <String, int>{};
          for (final id in ids) {
            final floor = await membership.firstVisibleSeq(account, id);
            if (floor != null) snapshot[id] = floor;
          }
          return snapshot;
        },
        headSeq: store.headSeq,
        readPage: store.since,
        deletions: SqliteMessageDeletionLog(database: db),
        pageSize: 2,
      ),
    ).export(owner);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  List<int> exportedSeqs(ExportBundle bundle, String conversation) => [
    for (final line
        in bundle
            .file('conversations/$conversation.jsonl')!
            .split('\n')
            .where((line) => line.trim().isNotEmpty))
      (jsonDecode(line) as Map)['seq']! as int,
  ];

  Future<Result<ImportReport>> importInto(
    SqliteDatabase target,
    ExportBundle bundle,
  ) => ImportService().import(
    bundle: bundle,
    mode: ImportMode.personaAndConversations,
    ownerAccountId: 'joiner',
    sink: SqliteImportSink(database: target, cipher: cipher),
  );

  Future<Map<String, Object?>> syncAs(
    SqliteDatabase db,
    String account, {
    required String afterSeq,
  }) async {
    final services = HostServices();
    final membership = _SqlMembership(db);
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(
      store: SqliteMessageStore(database: db, cipher: cipher),
      deletions: SqliteMessageDeletionLog(database: db),
    );
    await module.configure(services);
    final router = Router();
    module.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          Principal(accountId: account, deviceId: 'device'),
    );
    final response = await pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', 'g'),
        query: {'afterSeq': afterSeq},
      ),
    );
    return {
      'status': response.status,
      if (response.json is Map)
        ...(response.json as Map).cast<String, Object?>(),
    };
  }

  List<int> seqsOf(Map<String, Object?> page) => [
    for (final row in (page['messages'] as List).cast<Map<String, Object?>>())
      row['seq']! as int,
  ];

  test('中途入群导出（首序号 3）→ 空宿主导入 → 客户端可读、再次导出连续', () async {
    final source = await openDb('source-suffix.sqlite');
    addTearDown(source.close);
    for (final id in ['admin', 'b', 'joiner']) {
      await seedAccount(source, id);
    }
    // joiner 从 seq 3 起可见（中途入群），导出得到可见后缀 3、4、5。
    await seedGroup(source, [('admin', 1), ('b', 1), ('joiner', 3)]);
    expect(await append(source, 'admin', '第一句'), 1);
    expect(await append(source, 'b', '第二句'), 2);
    expect(await append(source, 'admin', '第三句'), 3);
    expect(await append(source, 'b', '第四句'), 4);
    expect(await append(source, 'admin', '第五句'), 5);

    final bundle = await exportFor(source, 'joiner');
    expect(exportedSeqs(bundle, 'g'), [3, 4, 5], reason: '导出保留原序号后缀');

    final target = await openDb('target-suffix.sqlite');
    addTearDown(target.close);
    await seedAccount(target, 'joiner');
    final report = await importInto(target, bundle);
    expect(report.isOk, isTrue, reason: '${report.failureOrNull}');
    expect(report.value.importedMessages, 3);

    // 导入副本连续重排：seq 1..3，owner 的可见下界为 1。
    final store = SqliteMessageStore(database: target, cipher: cipher);
    final stored = (await store.since(conversationId: 'g', afterSeq: 0)).value;
    expect(stored.messages.map((m) => m.seq), [1, 2, 3]);
    expect(stored.messages.map((m) => m.body['text']), ['第三句', '第四句', '第五句']);
    expect(await store.headSeq('g'), 3);
    expect(await _SqlMembership(target).firstVisibleSeq('joiner', 'g'), 1);
    await target.close();

    // 重启后客户端从 0 拉取：连续、无格式错误、无缺口字段。
    final reopened = await SqliteDatabase.open(
      '${temp.path}${Platform.pathSeparator}target-suffix.sqlite',
      migrations: defaultMigrationPlan(),
    );
    addTearDown(reopened.close);
    final sync = await syncAs(reopened, 'joiner', afterSeq: '0');
    expect(sync['status'], 200, reason: '$sync');
    expect(seqsOf(sync), [1, 2, 3]);
    expect(sync['hasMore'], isFalse);
    expect(sync.containsKey('nextAfterSeq'), isFalse);
    expect(sync.containsKey('deletedSeqs'), isFalse);

    // 导入后新消息继续使用更大的序号，客户端增量同步可见。
    expect(await append(reopened, 'admin', '第六句'), 4);
    final next = await syncAs(reopened, 'joiner', afterSeq: '3');
    expect(next['status'], 200, reason: '$next');
    expect(seqsOf(next), [4]);

    // 再次导出副本：连续序号 1..4，内容完整。
    final reexport = await exportFor(reopened, 'joiner');
    expect(exportedSeqs(reexport, 'g'), [1, 2, 3, 4]);
    final texts = [
      for (final line
          in reexport
              .file('conversations/g.jsonl')!
              .split('\n')
              .where((line) => line.trim().isNotEmpty))
        ((jsonDecode(line) as Map)['body'] as Map)['text'],
    ];
    expect(texts, ['第三句', '第四句', '第五句', '第六句']);
  });

  test('带离开删除空洞的导出（1,3,4,5）导入后没有空洞，客户端可直接读回', () async {
    final source = await openDb('source-hole.sqlite');
    addTearDown(source.close);
    for (final id in ['admin', 'b', 'joiner']) {
      await seedAccount(source, id);
    }
    await seedGroup(source, [('admin', 1), ('b', 1), ('joiner', 1)]);
    expect(await append(source, 'admin', '第一句'), 1);
    expect(await append(source, 'b', '第二句'), 2);
    expect(await append(source, 'admin', '第三句'), 3);
    expect(await append(source, 'joiner', '第四句'), 4);
    expect(await append(source, 'admin', '第五句'), 5);
    // b 离开保留群：seq 2 成为有删除记录的合法空洞。
    await SqliteDepartureStore(
      database: source,
    ).purge('b', aiDisposition: AiDisposition.delete);

    final bundle = await exportFor(source, 'joiner');
    expect(exportedSeqs(bundle, 'g'), [1, 3, 4, 5]);

    final target = await openDb('target-hole.sqlite');
    addTearDown(target.close);
    await seedAccount(target, 'joiner');
    final report = await importInto(target, bundle);
    expect(report.isOk, isTrue, reason: '${report.failureOrNull}');
    expect(report.value.importedMessages, 4);

    final store = SqliteMessageStore(database: target, cipher: cipher);
    final stored = (await store.since(conversationId: 'g', afterSeq: 0)).value;
    expect(stored.messages.map((m) => m.seq), [1, 2, 3, 4]);
    expect(stored.messages.map((m) => m.body['text']), [
      '第一句',
      '第三句',
      '第四句',
      '第五句',
    ]);
    expect(await store.headSeq('g'), 4);
    expect(await _SqlMembership(target).firstVisibleSeq('joiner', 'g'), 1);

    // 导入副本没有空洞：同步不需要任何删除标记即可返回全部行。
    final sync = await syncAs(target, 'joiner', afterSeq: '0');
    expect(sync['status'], 200, reason: '$sync');
    expect(seqsOf(sync), [1, 2, 3, 4]);
    expect(sync.containsKey('deletedSeqs'), isFalse);

    final reexport = await exportFor(target, 'joiner');
    expect(exportedSeqs(reexport, 'g'), [1, 2, 3, 4]);
  });
}
