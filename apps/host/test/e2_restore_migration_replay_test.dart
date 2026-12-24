/// R3/E2：`migration/delete_watermark_replay.dart` 的来源无关证据重放核心
/// （`replayDeleteEvidence(EvidenceSource, restoredDb)`）——与恢复服务同语义的
/// 删除证据/撤销/投递回执重放 + 证据链对齐。供演练 CLI 复用（lifecycle 因架构
/// 门禁不能 import migration，故恢复服务使用同语义的 `restore_replay.dart`）。
@Timeout(Duration(minutes: 6))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/evidence_outbox.dart';
import 'package:jingyu_host/src/migration/delete_watermark_replay.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:test/test.dart';

import 'e2_restore_support.dart';

void main() {
  late E2RestoreHarness harness;

  setUp(() async {
    harness = await E2RestoreHarness.create();
  });

  tearDown(() async {
    await harness.dispose();
  });

  test('replayDeleteEvidence：删除证据/撤销/投递回执重放且幂等，证据链对齐 head', () async {
    await seedBlockerT0(harness, withSlot: true);
    await seedAccount(harness.fixture, id: 'acct-old');
    await harness.fixture.database.execute(
      "UPDATE account SET disabled = 1 WHERE id = 'acct-old'",
    );
    final t0 = await buildE2Snapshot(harness, snapshotId: 'snap-mig');

    // T1（无离开事件）：删除消息+记忆（水位/墓碑/序号删除）、撤销设备、停用账号、
    // B 计划消息成功投递（proactive 回执 + slot committed + agent writeback 回执）。
    final db = harness.fixture.database;
    final watermarks = DeleteWatermarkStore(database: db);
    await db.transaction((tx) async {
      await watermarks.recordDeletionsInTx(
        tx,
        ownerId: blockerA,
        scopeKey: blockerConversation,
        kind: DeleteWatermarkKind.message,
        items: {'m-a1': 1},
      );
      await watermarks.recordDeletionsInTx(
        tx,
        ownerId: blockerA,
        scopeKey: 'chat',
        kind: DeleteWatermarkKind.memory,
        items: {'mem-a1': 1700000000000},
      );
      await tx.execute('DELETE FROM messages WHERE message_id = ?', ['m-a1']);
      await tx.execute('DELETE FROM encrypted_memory WHERE id = ?', ['mem-a1']);
      await tx.execute(
        'INSERT INTO message_seq_deletions (conversation_id, seq, deleted_at) '
        'VALUES (?, 1, ?)',
        [blockerConversation, 1700000000000],
      );
    });
    await db.execute("DELETE FROM refresh_token WHERE device_id = 'dev-a'");
    await db.execute("DELETE FROM device WHERE id = 'dev-a'");
    await db.execute("UPDATE account SET disabled = 1 WHERE id = 'acct-a'");
    await deliverProactiveB(harness);
    final head = await syncEvidence(harness);
    final events = readEvidenceEvents(
      evidenceDir: harness.evidenceDir,
      afterSeq: t0.evidenceSeq,
    );
    expect(events, isNotEmpty);
    expect(
      events.map((event) => event.kind).toSet(),
      containsAll(['message_tombstone', 'memory_tombstone', 'seq_deletion', 'delivery_receipt']),
    );

    // 解出 T0 快照的 host.sqlite 作为"恢复库"。
    final work = Directory('${harness.fixture.root.path}/migration-replay');
    await work.create(recursive: true);
    final tar = '${work.path}/t0.tar';
    await const MarkerRestoreDecryptor().decrypt(
      archivePath: t0.archivePath,
      outputTar: tar,
    );
    final extracted = Directory('${work.path}/extracted');
    await extractBackupTar(File(tar), extracted);
    final restoredDb = '${work.path}/host.sqlite';
    await File('${extracted.path}/host.sqlite').copy(restoredDb);

    final source = ListEvidenceSource([
      for (final event in events)
        EvidenceReplayEvent(
          seq: event.seq,
          kind: event.kind,
          payloadJson: event.payloadJson,
          occurredAt: event.occurredAt,
        ),
    ]);
    final outcome = await replayDeleteEvidence(
      source: source,
      restoredDatabasePath: restoredDb,
      snapshotEvidenceSeq: t0.evidenceSeq,
      evidenceHeadSeq: head,
      nowMillis: harness.now.millisecondsSinceEpoch,
    );
    expect(outcome.watermarks, greaterThanOrEqualTo(2));
    expect(outcome.tombstones, 2);
    expect(outcome.seqDeletions, 1);
    expect(outcome.disabledAccounts, 1);
    expect(outcome.revokedDevices, 1);
    expect(outcome.revokedTokens, 1);
    expect(outcome.receiptsInserted, 2, reason: 'proactive + agent writeback');
    expect(outcome.deliveryTombstones, 0);
    expect(outcome.departedAccounts, 0);
    expect(outcome.outboxMaterialized, events.length);
    expect(outcome.checkpointSeq, head);

    // 断言恢复库状态：墓碑删除/撤销/回执重放/证据链对齐。
    expect(rawCount(restoredDb, 'messages', where: "message_id = 'm-a1'"), 0);
    expect(
      rawCount(restoredDb, 'encrypted_memory', where: "id = 'mem-a1'"),
      0,
    );
    expect(
      rawRows(
        restoredDb,
        "SELECT 1 FROM owner_delete_tombstones WHERE owner_id = ? AND kind = 'message' AND item_id = 'm-a1'",
        [blockerA],
      ),
      isNotEmpty,
    );
    expect(
      rawRows(
        restoredDb,
        'SELECT 1 FROM message_seq_deletions WHERE conversation_id = ? AND seq = 1',
        [blockerConversation],
      ),
      isNotEmpty,
    );
    expect(rawCount(restoredDb, 'device', where: "id = 'dev-a'"), 0);
    expect(
      rawRows(restoredDb, 'SELECT disabled FROM account WHERE id = ?', [blockerA])
          .single['disabled'],
      1,
    );
    expect(
      rawRows(
        restoredDb,
        'SELECT state FROM proactive_receipts WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'sent',
    );
    expect(
      rawRows(
        restoredDb,
        'SELECT state FROM proactive_slots WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'committed',
    );
    expect(
      rawCount(
        restoredDb,
        'agent_writeback_receipts',
        where: 'operation_key = ?',
        args: [blockerWritebackOperation],
      ),
      1,
    );
    expect(
      rawRows(restoredDb, 'SELECT MAX(seq) AS m FROM evidence_outbox')
          .single['m'],
      head,
    );
    expect(
      rawRows(
        restoredDb,
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      ).single['synced_seq'],
      head,
    );

    // 幂等重放（resume 安全）：不再删除/不再插入；tombstones 等按事件计数，
    // 因此只断言"行级副作用为 0"。
    final second = await replayDeleteEvidence(
      source: source,
      restoredDatabasePath: restoredDb,
      snapshotEvidenceSeq: t0.evidenceSeq,
      evidenceHeadSeq: head,
      nowMillis: harness.now.millisecondsSinceEpoch,
    );
    expect(second.removedRows, 0);
    expect(second.receiptsInserted, 0);
    expect(second.deliveryTombstones, 0);
    expect(second.disabledAccounts, 0);
    expect(second.revokedDevices, 0);
    expect(second.revokedTokens, 0);
    expect(second.outboxMaterialized, events.length);
    expect(
      rawRows(restoredDb, 'SELECT MAX(seq) AS m FROM evidence_outbox')
          .single['m'],
      head,
    );
  });

  test('replayDeleteEvidence：存在离开证据但缺 replayDeparture 回调 → fail-closed', () async {
    final workDir = Directory('${harness.fixture.root.path}/migration-departure');
    await workDir.create(recursive: true);
    final dbPath = '${workDir.path}/host.sqlite';
    // 最小可写 SQLite 文件即可（回调缺失在打开数据库之前就拒绝）。
    final db = openEvidenceDb(dbPath);
    try {
      db.execute('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    } finally {
      db.close();
    }
    final source = ListEvidenceSource([
      EvidenceReplayEvent(
        seq: 1,
        kind: EvidenceKind.accountDeparted,
        payloadJson: jsonEncode({
          'account_id': 'acct-x',
          'departed_at': '2026-12-04T03:30:00.000Z',
          'ai_disposition': 'delete',
          'source': 'receipt',
        }),
        occurredAt: 1,
      ),
    ]);
    await expectLater(
      replayDeleteEvidence(
        source: source,
        restoredDatabasePath: dbPath,
        snapshotEvidenceSeq: 0,
        evidenceHeadSeq: 1,
      ),
      throwsA(
        isA<EvidenceReplayException>().having(
          (error) => error.reason,
          'reason',
          'departure_replay_required',
        ),
      ),
    );
    // 序列不连续也 fail-closed。
    await expectLater(
      replayDeleteEvidence(
        source: ListEvidenceSource([
          EvidenceReplayEvent(
            seq: 3,
            kind: EvidenceKind.ownerWatermark,
            payloadJson: jsonEncode({
              'owner_id': 'a',
              'scope_key': 's',
              'kind': 'message',
              'sequence': 1,
            }),
            occurredAt: 1,
          ),
        ]),
        restoredDatabasePath: dbPath,
        snapshotEvidenceSeq: 0,
        evidenceHeadSeq: 3,
      ),
      throwsA(
        isA<EvidenceReplayException>().having(
          (error) => error.reason,
          'reason',
          'replay_sequence',
        ),
      ),
    );
  });
}
