/// R3/M2 旧库缺号盘点/删除补标回归。
///
/// 旧库（1308 之前）的离场删除只留下 636 的水位/墓碑，没有序号删除标记；
/// 升级后差集与导出把这些合法空洞当成存储损坏。这里用**真实的旧 schema**
/// （只跑到 <1308 的迁移）执行离场，再用完整迁移计划重开，验证：
/// * 守恒证明通过的缺号被补标，差集/导出恢复，已分配序号保持单调；
/// * 无法证明的缺号绝不补标，盘点显式记录，差集/导出继续 fail-closed；
/// * 有界批次、断点续跑、幂等、验证/切换/回滚都安全。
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

void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore store;

  /// 1308 之前的旧库 schema：有序号、636 水位/墓碑，没有删除标记表。
  List<Migration> legacyPlan() => [
    for (final migration in defaultMigrationPlan())
      if (migration.version < 1308) migration,
  ];

  Future<void> open({bool legacy = false}) async {
    database = await SqliteDatabase.open(
      path,
      migrations: legacy ? legacyPlan() : defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher.dartBackend(List<int>.generate(32, (i) => i));
    store = SqliteMessageStore(database: database, cipher: cipher);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-legacy-gap-');
    path = '${dir.path}/legacy.sqlite';
    await open(legacy: true);
  });

  tearDown(() async {
    await database.close();
    await dir.delete(recursive: true);
  });

  Future<void> reopenUpgraded() async {
    await database.close();
    await open();
  }

  Future<void> seedAccount(String id, {bool admin = false}) => database.execute(
    'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
    'password_hash, failed_passwords, locked_until) '
    "VALUES (?, ?, 'human', ?, 0, 'hash', 0, 0)",
    [id, id, admin ? 1 : 0],
  );

  Future<void> seedGroup(String id, List<String> members) async {
    await database.execute(
      'INSERT INTO social_conversations'
      '(id, owner_account_id, name, history_visibility, created_at) '
      "VALUES (?, 'admin', '群', 'all', 0)",
      [id],
    );
    for (final member in members) {
      await database.execute(
        'INSERT INTO social_members'
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, 0, 1)',
        [id, member],
      );
    }
  }

  Future<int> append(String conversation, String sender, String text) async =>
      (await store.append(
        conversationId: conversation,
        senderId: sender,
        clientMsgId: 'cm-$text',
        kind: MessageKind.text,
        body: {'text': text},
      )).value.message.seq;

  Future<Set<int>> deletedMarkers(String conversation) async {
    final rows = await database.query(
      'SELECT seq FROM message_seq_deletions WHERE conversation_id = ?',
      [conversation],
    );
    return {for (final row in rows) row['seq']! as int};
  }

  Future<Map<String, Object?>> inventoryRow(String conversation) async {
    final rows = await database.query(
      'SELECT * FROM message_seq_gap_inventory WHERE conversation_id = ?',
      [conversation],
    );
    return rows.single;
  }

  Future<HostResponse> sync(String conversation, {String afterSeq = '0'}) async {
    final services = HostServices();
    final membership = _AllowAll();
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(
      store: store,
      deletions: SqliteMessageDeletionLog(database: database),
    );
    await module.configure(services);
    final router = Router();
    module.mount(router);
    return Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'admin', deviceId: 'device'),
    ).handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', conversation),
        query: {'afterSeq': afterSeq},
      ),
    );
  }

  Future<Result<ExportBundle>> export() => ExportService(
    source: ChatHistoryExportSource(
      listConversationIds: (_) async => ['g'],
      firstVisibleSeq: (_, _) async => 1,
      readVisibilitySnapshot: (_, ids) async => {for (final id in ids) id: 1},
      headSeq: store.headSeq,
      readPage: store.since,
      deletions: SqliteMessageDeletionLog(database: database),
      pageSize: 2,
    ),
  ).export('admin');

  Future<List<int>> exportedSeqs() async {
    final result = await export();
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value
        .file('conversations/g.jsonl')!
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .map((line) => (jsonDecode(line) as Map<String, Object?>)['seq']! as int)
        .toList();
  }

  Future<void> seedLegacyDepartedGroup() async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedAccount('c');
    await seedGroup('g', ['admin', 'b', 'c']);
    for (final (sender, text) in [
      ('admin', 'a1'),
      ('b', 'b2'),
      ('admin', 'a3'),
      ('c', 'c4'),
      ('c', 'c5'),
    ]) {
      await append('g', sender, text);
    }
    final departures = SqliteDepartureStore(database: database);
    await departures.purge('b', aiDisposition: AiDisposition.delete);
    await departures.purge('c', aiDisposition: AiDisposition.delete);
    // 旧库：墓碑/水位在，序号删除标记表还不存在。
    final markerTable = await database.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' "
      "AND name='message_seq_deletions'",
    );
    expect(markerTable, isEmpty);
    final tombstones = await database.query(
      "SELECT COUNT(*) AS c FROM owner_delete_tombstones WHERE kind = 'message'",
    );
    expect(tombstones.single['c'], 3);
  }

  test('旧库升级后：盘点补标让差集/导出恢复，序号保持单调', () async {
    await seedLegacyDepartedGroup();
    await reopenUpgraded();

    // 补标之前：合法缺号被判为损坏（修复前行为）。
    expect((await sync('g')).status, 500);
    expect((await export()).isOk, isFalse);

    final backfill = LegacySeqGapBackfill(database: database);
    final report = await backfill.runAndCutover();
    expect(report['verified'], isTrue, reason: '$report');
    expect(report['cutover'], isTrue, reason: '$report');

    expect(await deletedMarkers('g'), {2, 4, 5});
    final row = await inventoryRow('g');
    expect(row['status'], 'proven');
    expect(row['reason'], 'conservation');
    expect(row['gap_count'], 3);
    expect(row['marked_count'], 3);
    expect(row['unexplained_count'], 0);
    expect(row['backfilled_count'], 3);
    expect(row['evidence_tombstones'], 3);
    expect(row['evidence_owners'], 2);

    final response = await sync('g');
    expect(response.status, 200);
    final data = response.json! as Map;
    expect((data['messages']! as List).map((m) => (m as Map)['seq']), [1, 3]);
    expect(data['deletedSeqs'], [2]);
    expect(await exportedSeqs(), [1, 3]);

    // 新消息继续单调；尾部已证明删除的空洞在下一次扫描中下发。
    expect(await append('g', 'admin', 'a6'), 6);
    final next = await sync('g', afterSeq: '3');
    expect(next.status, 200);
    expect((next.json! as Map)['deletedSeqs'], [4, 5]);

    // 幂等：重复跑不改变标记、不产生新效果。
    final stateBefore = await backfill.state();
    await backfill.runAndCutover();
    final stateAfter = await backfill.state();
    expect(await deletedMarkers('g'), {2, 4, 5});
    expect(stateAfter!.batchCount, stateBefore!.batchCount);
    expect(stateAfter.processed, stateBefore.processed);
    expect((await inventoryRow('g'))['backfilled_count'], 3);
  });

  test('无法证明的缺号：绝不补标，盘点 unresolved，差集/导出仍失败', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedGroup('g', ['admin', 'b']);
    await append('g', 'admin', 'a1');
    await append('g', 'b', 'b2');
    await append('g', 'admin', 'a3');
    await SqliteDepartureStore(
      database: database,
    ).purge('b', aiDisposition: AiDisposition.delete);
    // 旧版本 AI 处置/更早离场或真实损坏都不会留下墓碑：这里直接删掉一行，
    // 让空洞数大于墓碑数（1 < 2），守恒证明必须拒绝补标。
    await database.execute('DELETE FROM messages WHERE seq = 3');
    await reopenUpgraded();

    final report = await LegacySeqGapBackfill(
      database: database,
    ).runAndCutover();
    expect(await deletedMarkers('g'), isEmpty);
    final row = await inventoryRow('g');
    expect(row['status'], 'unresolved');
    expect(row['reason'], 'count_mismatch');
    expect(row['gap_count'], 2);
    expect(row['unexplained_count'], 2);
    expect(row['backfilled_count'], 0);
    expect(row['evidence_tombstones'], 1);
    expect(row['sample_unexplained_seqs'], '[2,3]');

    // 未证明的会话不阻止升级收尾，但读路径继续 fail-closed。
    expect(report['cutover'], isTrue, reason: '$report');
    expect((await sync('g')).status, 500);
    expect((await export()).isOk, isFalse);
    final reconciliation = await LegacySeqGapBackfill(
      database: database,
    ).reconcile();
    expect((reconciliation['unresolved']! as List).single['conversationId'], 'g');
  });

  test('墓碑 id 仍存在于消息表时证据自相矛盾，拒绝补标', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    await seedGroup('g', ['admin', 'b']);
    await append('g', 'admin', 'a1');
    final resurrected = (await store.append(
      conversationId: 'g',
      senderId: 'b',
      clientMsgId: 'cm-b2',
      kind: MessageKind.text,
      body: {'text': 'b2'},
    )).value.message;
    await append('g', 'admin', 'a3');
    await SqliteDepartureStore(
      database: database,
    ).purge('b', aiDisposition: AiDisposition.delete);
    await database.execute('DELETE FROM messages WHERE seq = 3');
    // 复活一个已被墓碑记录的 id：证据不再可信，即使数量看起来吻合。
    await database.execute(
      'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at) VALUES (?, 'g', 2, 'b', 'cm-b2', "
      "'text', 'sealed', ?)",
      [resurrected.messageId, resurrected.sentAt.toIso8601String()],
    );
    await reopenUpgraded();

    await LegacySeqGapBackfill(database: database).runAndCutover();
    final row = await inventoryRow('g');
    expect(row['status'], 'unresolved');
    expect(row['reason'], 'surviving_tombstone');
    expect(await deletedMarkers('g'), isEmpty);
  });

  test('有界批次可中断续跑，游标与效果都幂等', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('b');
    for (final conversation in ['g-a', 'g-b', 'g-c']) {
      await seedGroup(conversation, ['admin', 'b']);
      await append(conversation, 'admin', 'a1-$conversation');
      await append(conversation, 'b', 'b2-$conversation');
      await append(conversation, 'admin', 'a3-$conversation');
    }
    await SqliteDepartureStore(
      database: database,
    ).purge('b', aiDisposition: AiDisposition.delete);
    await reopenUpgraded();

    final backfill = LegacySeqGapBackfill(database: database, batchSize: 2);
    final first = await backfill.run(maxBatches: 1);
    expect(first.status, UpgradeStatus.running);
    expect(first.processed, 2);
    expect(first.cursor, 'g-b');
    expect(await deletedMarkers('g-a'), {2});
    expect(await deletedMarkers('g-b'), {2});
    expect(await deletedMarkers('g-c'), isEmpty);

    final second = await backfill.run(maxBatches: 1);
    expect(second.status, UpgradeStatus.backfilled);
    expect(second.processed, 3);
    expect(await deletedMarkers('g-c'), {2});

    final third = await backfill.run(maxBatches: 1);
    expect(third.batchCount, second.batchCount);
    expect(third.processed, second.processed);

    final verified = await backfill.verify();
    expect(verified.status, UpgradeStatus.verified);
    expect(verified.evidence!.passed, isTrue);
    final cut = await backfill.cutover();
    expect(cut.complete, isTrue);
  });

  test('回滚只回退升级状态，已证明的删除标记与盘点保留', () async {
    await seedLegacyDepartedGroup();
    await reopenUpgraded();
    final backfill = LegacySeqGapBackfill(database: database);
    await backfill.run();
    await backfill.verify();
    await backfill.cutover();
    final rolled = await backfill.rollback();
    expect(rolled.status, UpgradeStatus.rolledBack);
    expect(rolled.readVersion, 1);
    expect(rolled.writerEnabled, isFalse);

    // 已证明的标记是事实数据：回滚不复活消息、不删除证据、不影响读路径。
    expect(await deletedMarkers('g'), {2, 4, 5});
    expect((await inventoryRow('g'))['status'], 'proven');
    expect((await sync('g')).status, 200);
    expect(await exportedSeqs(), [1, 3]);
  });

  test('显式 repair 重盘点：新出现的无证据缺号仍不补标，旧证明保留', () async {
    await seedLegacyDepartedGroup();
    await reopenUpgraded();
    final backfill = LegacySeqGapBackfill(database: database);
    await backfill.runAndCutover();
    expect(await deletedMarkers('g'), {2, 4, 5});

    // 补标之后追加一条消息再物理删掉（无证据的新缺号）：repair 必须重新
    // 盘点并把它判为 unresolved，而不是沿用旧的 proven 结论。
    expect(await append('g', 'admin', 'a6'), 6);
    await database.execute('DELETE FROM messages WHERE seq = 6');
    final report = await backfill.repair();
    expect(report['cutover'], isTrue, reason: '$report');
    final row = await inventoryRow('g');
    expect(row['status'], 'unresolved');
    expect(row['reason'], 'count_mismatch');
    expect(row['gap_count'], 4);
    expect(row['marked_count'], 3);
    expect(row['unexplained_count'], 1);
    expect(row['sample_unexplained_seqs'], '[6]');
    expect(await deletedMarkers('g'), {2, 4, 5}, reason: '旧证明不回滚');
    expect((await sync('g')).status, 500, reason: '新缺号没有证据');
  });

  test('启动模块冷启动：自动盘点补标并写一次审计，重启幂等', () async {
    await seedLegacyDepartedGroup();
    await reopenUpgraded();
    final clock = FakeClock(DateTime.utc(2026, 12, 18));
    final audit = InMemoryAuditLog(clock: clock);
    final backfill = LegacySeqGapBackfill(database: database, clock: clock);
    final module = MessageSeqGapUpgradeModule(backfill: backfill, clock: clock);
    final services = HostServices();
    services.provide<AuditLog>(audit, owner: 'test');
    await module.configure(services);
    await module.start();

    expect(await deletedMarkers('g'), {2, 4, 5});
    expect((await inventoryRow('g'))['status'], 'proven');
    final entries = audit.entries
        .where((entry) => entry.action == 'message.seq_gap.backfill')
        .toList();
    expect(entries, hasLength(1));
    expect(entries.single.meta['backfilled'], 3);
    expect(entries.single.meta['unexplainedGaps'], 0);
    expect(entries.single.meta['cutover'], true);
    final state = await backfill.state();
    expect(state!.complete, isTrue);

    // 模拟进程重启：再次启动不重复补标、不重复审计。
    final restarted = MessageSeqGapUpgradeModule(
      backfill: LegacySeqGapBackfill(database: database, clock: clock),
      clock: clock,
    );
    await restarted.configure(services);
    await restarted.start();
    expect(await deletedMarkers('g'), {2, 4, 5});
    expect(
      audit.entries
          .where((entry) => entry.action == 'message.seq_gap.backfill')
          .toList(),
      hasLength(1),
    );
    expect((await backfill.state())!.batchCount, state.batchCount);
    expect((await backfill.state())!.processed, state.processed);
  });

  test('健康新库没有缺号：盘点 clean，不产生任何删除标记', () async {
    await reopenUpgraded();
    await append('g', 'admin', 'a1');
    await append('g', 'admin', 'a2');
    final report = await LegacySeqGapBackfill(
      database: database,
    ).runAndCutover();
    expect(report['verified'], isTrue, reason: '$report');
    expect(report['cutover'], isTrue, reason: '$report');
    expect(await deletedMarkers('g'), isEmpty);
    expect((await inventoryRow('g'))['status'], 'clean');
    expect((await sync('g')).status, 200);
    expect(await exportedSeqs(), [1, 2]);
  });
}
