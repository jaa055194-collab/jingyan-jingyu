/// P1-01 回归：账号离开保留群后的真实序号空洞必须可证明。
///
/// 账号离开宿主时（FR-49）保留群只删除离开者的消息、`seq` 不重编号，于是会话
/// 里留下真实空洞。旧实现让新设备无法同步（客户端严格连续校验）且让导出整体
/// 失败。本文件验证：删除标记与差集/导出共用同一缺口判定，只有**没有删除记录**
/// 的缺号才被视为存储损坏。
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/chat_history_export_source.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/storage/message_seq_deletions.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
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

void main() {
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore store;

  setUp(() async {
    database = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher.dartBackend(List<int>.generate(32, (i) => i));
    store = SqliteMessageStore(database: database, cipher: cipher);
  });
  tearDown(() => database.close());

  Future<void> seedAccount(String id, {bool admin = false}) => database.execute(
    'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
    'password_hash, failed_passwords, locked_until) '
    "VALUES (?, ?, 'human', ?, 0, 'hash', 0, 0)",
    [id, id, admin ? 1 : 0],
  );

  Future<void> seedGroup(List<String> members) async {
    await database.execute(
      'INSERT INTO social_conversations'
      '(id, owner_account_id, name, history_visibility, created_at) '
      "VALUES ('g', 'admin', '群', 'all', 0)",
    );
    for (final member in members) {
      await database.execute(
        'INSERT INTO social_members'
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, 0, 1)',
        ['g', member],
      );
    }
  }

  Future<int> append(String sender, String text) async => (await store.append(
    conversationId: 'g',
    senderId: sender,
    clientMsgId: 'cm-$text',
    kind: MessageKind.text,
    body: {'text': text},
  )).value.message.seq;

  Future<HostResponse> sync(
    MessagesModule module,
    Map<String, String> query,
  ) async {
    final router = Router();
    module.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'admin', deviceId: 'device'),
    );
    return pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', 'g'),
        query: query,
      ),
    );
  }

  Future<MessagesModule> moduleWith(MessageDeletionLog? deletions) async {
    final services = HostServices();
    final membership = _AllowAll();
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(store: store, deletions: deletions);
    await module.configure(services);
    return module;
  }

  test('差集为已记录删除的空洞下发 deletedSeqs，新序号继续单调递增', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedAccount('c');
    await seedGroup(['admin', 'b', 'c']);
    for (final (sender, text) in [
      ('admin', 'a1'),
      ('b', 'b2'),
      ('admin', 'a3'),
      ('c', 'c4'),
      ('c', 'c5'),
    ]) {
      await append(sender, text);
    }
    // 中间发送者与末尾发送者先后走账号离开流程：保留群留下 2、4、5 空洞。
    final departures = SqliteDepartureStore(database: database);
    await departures.purge('b', aiDisposition: AiDisposition.delete);
    await departures.purge('c', aiDisposition: AiDisposition.delete);

    final log = SqliteMessageDeletionLog(database: database);
    expect(await log.deletedSeqs('g', fromSeq: 1, toSeq: 99), {
      2,
      4,
      5,
    }, reason: '删除标记只记序号');
    expect(await store.headSeq('g'), 5, reason: '已分配序号不被回收');
    final module = await moduleWith(log);

    // 新设备：从 0 开始就能越过已证明删除的空洞。
    final fresh = await sync(module, const {'afterSeq': '0'});
    expect(fresh.status, 200);
    final freshData = fresh.json! as Map;
    expect((freshData['messages']! as List).map((m) => (m as Map)['seq']), [
      1,
      3,
    ]);
    expect(freshData['deletedSeqs'], [2]);
    expect(freshData.containsKey('nextAfterSeq'), isFalse);

    // 旧设备：已经读到 1 的设备继续同步同样拿到删除记录。
    final caughtUp = await sync(module, const {'afterSeq': '1'});
    expect(caughtUp.status, 200);
    expect(
      ((caughtUp.json! as Map)['messages']! as List).map(
        (m) => (m as Map)['seq'],
      ),
      [3],
    );
    expect((caughtUp.json! as Map)['deletedSeqs'], [2]);

    // 新消息继续使用更大的序号，空洞不阻断会话；尾部的 4、5 在扫描到 6 时
    // 一并作为已证明删除下发。
    expect(await append('admin', 'a6'), 6);
    final next = await sync(module, const {'afterSeq': '3'});
    expect(next.status, 200);
    expect(
      ((next.json! as Map)['messages']! as List).map((m) => (m as Map)['seq']),
      [6],
    );
    expect((next.json! as Map)['deletedSeqs'], [4, 5]);
  });

  test('导出只包含保留内容，并容许已记录删除造成的中间与尾部空洞', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedAccount('c');
    await seedGroup(['admin', 'b', 'c']);
    for (final (sender, text) in [
      ('admin', 'a1'),
      ('b', 'b2'),
      ('admin', 'a3'),
      ('c', 'c4'),
      ('c', 'c5'),
    ]) {
      await append(sender, text);
    }
    final departures = SqliteDepartureStore(database: database);
    await departures.purge('b', aiDisposition: AiDisposition.delete);
    await departures.purge('c', aiDisposition: AiDisposition.delete);

    final log = SqliteMessageDeletionLog(database: database);
    ChatHistoryExportSource source({MessageDeletionLog? deletions}) =>
        ChatHistoryExportSource(
          listConversationIds: (_) async => ['g'],
          firstVisibleSeq: (_, _) async => 1,
          readVisibilitySnapshot: (_, ids) async => {
            for (final id in ids) id: 1,
          },
          headSeq: store.headSeq,
          readPage: store.since,
          deletions: deletions,
          pageSize: 2,
        );

    final exported = await ExportService(
      source: source(deletions: log),
    ).export('admin');
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
    final rows = exported.value
        .file('conversations/g.jsonl')!
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .map((line) => jsonDecode(line) as Map<String, Object?>)
        .toList();
    expect(rows.map((row) => row['seq']), [1, 3]);
    expect(rows.map((row) => (row['body']! as Map)['text']), ['a1', 'a3']);

    // 没有删除记录时同一份数据仍是坏页：绝不把损坏当成功导出。
    final unexplained = await ExportService(source: source()).export('admin');
    expect(unexplained.isOk, isFalse);
    expect(unexplained.failureOrNull!.code, FailureCode.internal);
  });

  test('离场时按 AI 处置删除的 AI 消息也记录删除标记，保留群仍可同步/导出', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await database.execute(
      '''INSERT INTO account
         (id, display_name, kind, is_admin, disabled, password_hash,
          failed_passwords, locked_until)
         VALUES ('ai1', 'AI', 'ai', 0, 0, NULL, 0, 0)''',
    );
    await database.execute(
      "INSERT INTO ai_operator(ai_id, operator_id) VALUES ('ai1', 'b')",
    );
    await seedGroup(['admin', 'b', 'ai1']);
    for (final (sender, text) in [
      ('admin', 'a1'),
      ('ai1', 'a2'),
      ('b', 'a3'),
      ('ai1', 'a4'),
      ('admin', 'a5'),
    ]) {
      await append(sender, text);
    }
    // 人类离开时 AI 处置为 delete：AI 在保留群里发出的消息会被级联清理，
    // 这些真实删除必须和离场删除一样留下序号标记，否则 2、4 成为无法解释的
    // 缺号，整段保留群历史都无法同步/导出。
    await SqliteDepartureStore(
      database: database,
    ).purge('b', aiDisposition: AiDisposition.delete);

    final log = SqliteMessageDeletionLog(database: database);
    expect(await log.deletedSeqs('g', fromSeq: 1, toSeq: 99), {2, 3, 4});
    expect(await store.headSeq('g'), 5, reason: '已分配序号不被回收');
    expect(
      await database.query(
        'SELECT owner_id, kind, item_id, scope_key FROM owner_delete_tombstones '
        "WHERE kind = 'message' AND scope_key = 'g' ORDER BY owner_id",
      ),
      hasLength(3),
      reason: '每条被删消息（包括 AI 的）都应有独立墓碑',
    );

    final module = await moduleWith(log);
    final response = await sync(module, const {'afterSeq': '0'});
    expect(response.status, 200, reason: '${response.json}');
    final data = response.json! as Map;
    expect((data['messages']! as List).map((m) => (m as Map)['seq']), [1, 5]);
    expect(data['deletedSeqs'], [2, 3, 4]);
    expect(await append('admin', 'a6'), 6);
  });

  test('尾部无删除记录的缺号：差集也显式失败；已记录删除的尾空洞保持原语义', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedGroup(['admin', 'b']);
    await append('admin', 'a1');
    await append('b', 'b2');
    await append('admin', 'a3');
    // 末尾被删但没有删除记录：差集扫描不到后续消息，仍必须按损坏失败。
    await database.execute('DELETE FROM messages WHERE seq = 3');
    final module = await moduleWith(SqliteMessageDeletionLog(database: database));
    final corrupt = await sync(module, const {'afterSeq': '0'});
    expect(corrupt.status, 500);
    expect((corrupt.json! as Map)['error'], 'internal');

    // 有删除记录后恢复：尾空洞不产生可见行，deletedSeqs 仍随下一次扫描下发
    // （既有契约），差集与导出都成功。
    await database.execute(
      'INSERT INTO message_seq_deletions(conversation_id, seq, deleted_at) '
      "VALUES ('g', 3, 0)",
    );
    final healed = await sync(module, const {'afterSeq': '0'});
    expect(healed.status, 200);
    final data = healed.json! as Map;
    expect((data['messages']! as List).map((m) => (m as Map)['seq']), [1, 2]);
    expect(data.containsKey('deletedSeqs'), isFalse);
    final exported = await ExportService(
      source: ChatHistoryExportSource(
        listConversationIds: (_) async => ['g'],
        firstVisibleSeq: (_, _) async => 1,
        readVisibilitySnapshot: (_, ids) async => {for (final id in ids) id: 1},
        headSeq: store.headSeq,
        readPage: store.since,
        deletions: SqliteMessageDeletionLog(database: database),
      ),
    ).export('admin');
    expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
  });

  test('没有删除记录的缺号：差集与导出都显式失败', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedGroup(['admin', 'b']);
    await append('admin', 'a1');
    await append('b', 'b2');
    await append('admin', 'a3');
    // 模拟存储损坏：直接删掉一条消息且不写删除标记。
    await database.execute('DELETE FROM messages WHERE seq = 2');

    final module = await moduleWith(
      SqliteMessageDeletionLog(database: database),
    );
    final response = await sync(module, const {'afterSeq': '0'});
    expect(response.status, 500);
    expect((response.json! as Map)['error'], 'internal');

    final exported = await ExportService(
      source: ChatHistoryExportSource(
        listConversationIds: (_) async => ['g'],
        firstVisibleSeq: (_, _) async => 1,
        readVisibilitySnapshot: (_, ids) async => {for (final id in ids) id: 1},
        headSeq: store.headSeq,
        readPage: store.since,
        deletions: SqliteMessageDeletionLog(database: database),
      ),
    ).export('admin');
    expect(exported.isOk, isFalse);
    expect(exported.failureOrNull!.code, FailureCode.internal);
  });
}
