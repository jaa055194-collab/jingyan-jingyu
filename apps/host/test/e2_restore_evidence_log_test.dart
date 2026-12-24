/// R3/E2 独立证据日志 + 同步器（FR-64，§4.5）：D20/D21/D22 自动断言。
///
/// 覆盖：外发箱 → 独立 `evidence.sqlite` 的连续追加与检查点推进、幂等重跑、
/// 冲突 fail-closed、裁剪（前缀整段）与恢复门禁的 missing/gap/behind/pruned/
/// invalid 判定、载荷校验，以及"活库删除但证据日志完好仍可校验"的独立性。
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/evidence_outbox.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'e2_restore_support.dart';

Future<void> _disable(E2RestoreHarness harness, String id) async {
  await seedAccount(harness.fixture, id: id);
  await harness.fixture.database.execute(
    'UPDATE account SET disabled = 1 WHERE id = ?',
    [id],
  );
}

void main() {
  late E2RestoreHarness harness;

  setUp(() async {
    harness = await E2RestoreHarness.create();
  });

  tearDown(() async {
    await harness.dispose();
  });

  test('同步：连续追加、检查点 == outbox 最大 == 日志 head；幂等；冲突 fail-closed', () async {
    final evidenceFile = File(EvidenceStore.filePath(harness.evidenceDir));
    expect(await evidenceFile.exists(), isFalse);
    expect(EvidenceStore.tryOpen(harness.evidenceDir), isNull);
    expect(
      verifyEvidenceForRestore(
        evidenceDir: harness.evidenceDir,
        requiredSeq: 0,
      ).reason,
      'evidence_missing',
    );

    // 两个真实触发器事件（停用账号 → account_disabled）。
    await _disable(harness, 'u1');
    await _disable(harness, 'u2');
    expect(outboxState(harness).max, 2);
    expect(outboxState(harness).checkpoint, 0);
    // 未同步：快照门禁（synced == max）不成立；独立日志尚未覆盖。
    expect(outboxState(harness).checkpoint, lessThan(outboxState(harness).max));

    final first = await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(first.ok, isTrue);
    expect(first.appended, 2);
    expect(first.syncedSeq, 2);
    expect(first.maxSeq, 2);
    expect(evidenceHead(harness), 2);
    expect(outboxState(harness).checkpoint, 2);
    final ok = verifyEvidenceForRestore(
      evidenceDir: harness.evidenceDir,
      requiredSeq: 2,
    );
    expect(ok.ok, isTrue, reason: '$ok');
    expect(ok.baseSeq, 1);
    expect(ok.headSeq, 2);
    expect(ok.entryCount, 2);
    final behind = verifyEvidenceForRestore(
      evidenceDir: harness.evidenceDir,
      requiredSeq: 3,
    );
    expect(behind.reason, 'evidence_behind');
    expect(behind.detail, contains('behind=1'));

    // 幂等重跑：不再追加。
    final second = await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(second.ok, isTrue);
    expect(second.appended, 0);
    expect(second.syncedSeq, 2);
    expect(evidenceHead(harness), 2);

    // 新事件未同步前：日志 head 落后；同步端口把检查点推进到 outbox 最大。
    await _disable(harness, 'u3');
    expect(outboxState(harness).max, 3);
    expect(outboxState(harness).checkpoint, 2);
    expect(
      verifyEvidenceForRestore(
        evidenceDir: harness.evidenceDir,
        requiredSeq: 3,
      ).reason,
      'evidence_behind',
    );
    final service = EvidenceSyncService(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    );
    final status = await service.sync(timeout: const Duration(seconds: 5));
    expect(status.ok, isTrue);
    expect(status.syncedSeq, 3);
    expect(status.maxSeq, 3);
    expect(evidenceHead(harness), 3);
    expect(outboxState(harness).checkpoint, 3);
    expect(
      verifyEvidenceForRestore(
        evidenceDir: harness.evidenceDir,
        requiredSeq: 3,
      ).ok,
      isTrue,
    );

    // 冲突：日志条目与 outbox 同 seq 内容不同 → 绝不覆盖，fail-closed。
    // 用"结构合法但内容不同"的载荷，确保走到 append 的冲突检测而不是前置
    // 结构校验（结构损坏在下一个测试里覆盖）。
    final tamperedPayload = jsonEncode({'account_id': 'other-account'});
    final evidenceDb = openEvidenceDb(evidenceFile.path);
    try {
      evidenceDb.execute(
        'UPDATE evidence_entries SET payload_json = ? WHERE seq = 2',
        [tamperedPayload],
      );
    } finally {
      evidenceDb.close();
    }
    // 让检查点回退到 1，迫使同步器重新处理 seq 2（同 seq 不同内容）。
    final liveDb = openEvidenceDb(harness.dbPath);
    try {
      liveDb.execute(
        'UPDATE evidence_checkpoint SET synced_seq = 1 WHERE id = 1',
      );
    } finally {
      liveDb.close();
    }
    final conflict = await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(conflict.ok, isFalse);
    expect(conflict.reason, 'evidence_conflict');
    expect(conflict.appended, 0);
    expect(evidenceHead(harness), 3);
    final rows = rawRows(
      evidenceFile.path,
      'SELECT payload_json FROM evidence_entries WHERE seq = 2',
    );
    expect(
      rows.single['payload_json'],
      tamperedPayload,
      reason: '冲突时不得覆盖既有日志条目',
    );
    // 检查点不前进到未安全覆盖的 seq。
    expect(outboxState(harness).checkpoint, 1);
    expect(evidenceHead(harness), 3);
    // 说明：门禁的"valid"是结构与载荷契约校验（设计口径）；能保持结构合法的
    // 语义级篡改需要外部锚点（如 hash 链/远端镜像）才能识别，属未验证边界。
  });

  test('活库缺失/无 outbox：同步 fail-closed 且不创建活库；独立日志仍可单独校验（D20）', () async {
    await _disable(harness, 'u1');
    await _disable(harness, 'u2');
    await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(evidenceHead(harness), 2);

    // 关闭并删除活库（含 WAL/SHM）：同步器不得新建空活库。
    await harness.fixture.database.close();
    for (final suffix in ['', '-wal', '-shm']) {
      final file = File('${harness.dbPath}$suffix');
      if (await file.exists()) await file.delete();
    }
    expect(EvidenceOutbox.open(harness.dbPath), isNull);
    expect(await File(harness.dbPath).exists(), isFalse);
    final result = await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(result.ok, isFalse);
    expect(result.reason, 'live_outbox_unavailable');
    expect(await File(harness.dbPath).exists(), isFalse);
    // 独立日志完好：可单独通过门禁校验（恢复不依赖活库）。
    final independent = verifyEvidenceForRestore(
      evidenceDir: harness.evidenceDir,
      requiredSeq: 2,
    );
    expect(independent.ok, isTrue, reason: '$independent');
    expect(independent.headSeq, 2);
  });

  test('门禁校验：missing / gap / behind / pruned / invalid 逐项 fail-closed', () async {
    for (final id in ['u1', 'u2', 'u3', 'u4']) {
      await _disable(harness, id);
    }
    await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    final original = await File(
      EvidenceStore.filePath(harness.evidenceDir),
    ).readAsBytes();
    final scratch = Directory('${harness.fixture.root.path}/verify-copies');
    await scratch.create(recursive: true);

    Future<EvidenceVerification> verifyMutated(
      String name,
      void Function(sqlite.Database db) mutate, {
      int requiredSeq = 4,
    }) async {
      final dir = Directory('${scratch.path}/$name');
      await dir.create(recursive: true);
      final file = File(EvidenceStore.filePath(dir.path));
      await file.writeAsBytes(original, flush: true);
      final db = openEvidenceDb(file.path);
      try {
        mutate(db);
      } finally {
        db.close();
      }
      return verifyEvidenceForRestore(
        evidenceDir: dir.path,
        requiredSeq: requiredSeq,
      );
    }

    // 原始日志：覆盖 4 通过；覆盖更小 seq 也通过；覆盖 5 落后。
    final store = EvidenceStore.tryOpen(harness.evidenceDir)!;
    try {
      expect(store.verify(requiredSeq: 4).ok, isTrue);
      expect(store.verify(requiredSeq: 1).ok, isTrue);
      expect(store.verify(requiredSeq: 5).reason, 'evidence_behind');
      expect(store.readEvents(afterSeq: 2).map((e) => e.seq), [3, 4]);
      expect(store.readRange(2, 3).map((e) => e.seq), [2, 3]);
      expect(store.headSeq(), 4);
      expect(store.baseSeq(), 1);
    } finally {
      store.close();
    }

    // 缺文件。
    final missingDir = Directory('${scratch.path}/missing');
    await missingDir.create(recursive: true);
    final missing = verifyEvidenceForRestore(
      evidenceDir: missingDir.path,
      requiredSeq: 4,
    );
    expect(missing.present, isFalse);
    expect(missing.reason, 'evidence_missing');

    // 中间缺一条 → 连续性失败（gap），报告缺失计数。
    final gap = await verifyMutated('gap', (db) {
      db.execute('DELETE FROM evidence_entries WHERE seq = 2');
    });
    expect(gap.reason, 'evidence_gap');
    expect(gap.contiguous, isFalse);
    expect(gap.detail, contains('entries 3 of expected 4'));

    // 末尾被截断（head 与条目一起少 1）→ head < 快照所需 → behind。
    final truncated = await verifyMutated('truncated', (db) {
      final head =
          (db.select('SELECT head_seq FROM evidence_meta WHERE id = 1')
                  .single['head_seq']!
              as num)
              .toInt();
      db.execute('DELETE FROM evidence_entries WHERE seq = ?', [head]);
      db.execute('UPDATE evidence_meta SET head_seq = ? WHERE id = 1', [
        head - 1,
      ]);
    });
    expect(truncated.reason, 'evidence_behind');
    expect(truncated.detail, contains('head_seq=3 required=4'));
    // 同一个被截断日志对 evidence_seq=3 的快照仍可用。
    final truncatedForOlder = await verifyMutated(
      'truncated-older',
      (db) {
        db.execute('DELETE FROM evidence_entries WHERE seq = 4');
        db.execute('UPDATE evidence_meta SET head_seq = 3 WHERE id = 1');
      },
      requiredSeq: 3,
    );
    expect(truncatedForOlder.ok, isTrue, reason: '$truncatedForOlder');

    // meta 虚高（条目缺但 head 不变）→ count 不符 → gap。
    final inflated = await verifyMutated('inflated', (db) {
      db.execute('DELETE FROM evidence_entries WHERE seq = 4');
    });
    expect(inflated.reason, 'evidence_gap');

    // schema 版本不符 → invalid。
    final schema = await verifyMutated('schema', (db) {
      db.execute('UPDATE evidence_meta SET schema_version = 99 WHERE id = 1');
    });
    expect(schema.reason, 'evidence_invalid');
    expect(schema.detail, contains('schema_version=99'));

    // base_seq 与 head_seq 自相矛盾（schema CHECK 允许 >=1，但 base 远超 head）→
    // 连续区间为空却仍有条目 → gap。
    final badBase = await verifyMutated('bad-base', (db) {
      db.execute('UPDATE evidence_meta SET base_seq = 99 WHERE id = 1');
    });
    expect(badBase.reason, 'evidence_gap');

    // 载荷非法（缺必填字段 / 未知 kind / 非 JSON）→ invalid。
    final badPayload = await verifyMutated('bad-payload', (db) {
      db.execute('UPDATE evidence_entries SET payload_json = ? WHERE seq = 2', [
        '{}',
      ]);
    });
    expect(badPayload.reason, 'evidence_invalid');
    expect(badPayload.detail, contains('seq=2 account_disabled_fields'));
    final badKind = await verifyMutated('bad-kind', (db) {
      db.execute("UPDATE evidence_entries SET kind = 'weird' WHERE seq = 2");
    });
    expect(badKind.reason, 'evidence_invalid');
    expect(badKind.detail, contains('unknown_kind'));
    final badJson = await verifyMutated('bad-json', (db) {
      db.execute(
        "UPDATE evidence_entries SET payload_json = 'not-json' WHERE seq = 2",
      );
    });
    expect(badJson.reason, 'evidence_invalid');
    expect(badJson.detail, contains('payload_not_json'));

    // 裁剪：只从头部整段移除；覆盖所需之后缀的快照仍通过，较早的报 pruned。
    final pruneDir = Directory('${scratch.path}/pruned');
    await pruneDir.create(recursive: true);
    final pruneFile = File(EvidenceStore.filePath(pruneDir.path));
    await pruneFile.writeAsBytes(original, flush: true);
    final pruneStore = EvidenceStore.open(pruneDir.path);
    try {
      // 存活快照最小 evidence_seq = 3 → 只移除 seq <= 3 的 3 条。
      expect(pruneStore.pruneBefore(3), 3, reason: '只移除 seq <= 3 的条目');
      expect(pruneStore.baseSeq(), 4);
      expect(pruneStore.headSeq(), 4);
      expect(pruneStore.verify(requiredSeq: 4).ok, isTrue);
      expect(pruneStore.verify(requiredSeq: 3).ok, isTrue, reason: 'base=4 <= 3+1');
      final tooOld = pruneStore.verify(requiredSeq: 2);
      expect(tooOld.reason, 'evidence_pruned');
      expect(tooOld.detail, contains('missing=1'));
      expect(pruneStore.pruneBefore(3), 0, reason: '重复裁剪幂等');
      expect(pruneStore.pruneBefore(1), 0, reason: '不回退');
      // 阈值超过 head：剩余条目全部移除，base=head+1，仍自洽。
      expect(pruneStore.pruneBefore(99), 1);
      expect(pruneStore.baseSeq(), 5);
      expect(pruneStore.headSeq(), 4);
      expect(pruneStore.verify(requiredSeq: 4).ok, isTrue);
      expect(pruneStore.verify(requiredSeq: 3).reason, 'evidence_pruned');
      expect(pruneStore.verify(requiredSeq: 3).detail, contains('missing=1'));
      expect(pruneStore.pruneBefore(-1), 0, reason: '已空');
    } finally {
      pruneStore.close();
    }
    // 无存活快照（seq < 0）：全部条目移除，head 保持以便审计。
    final pruneAllDir = Directory('${scratch.path}/pruned-all');
    await pruneAllDir.create(recursive: true);
    await File(
      EvidenceStore.filePath(pruneAllDir.path),
    ).writeAsBytes(original, flush: true);
    final pruneAll = EvidenceStore.open(pruneAllDir.path);
    try {
      expect(pruneAll.pruneBefore(-1), 4);
      expect(pruneAll.baseSeq(), 5);
      expect(pruneAll.headSeq(), 4);
      expect(pruneAll.readEvents(), isEmpty);
      expect(pruneAll.verify(requiredSeq: 4).ok, isTrue);
      expect(pruneAll.verify(requiredSeq: 3).reason, 'evidence_pruned');
      expect(pruneAll.pruneBefore(-1), 0);
    } finally {
      pruneAll.close();
    }
    // 裁剪端口（EvidencePruneService）：缺失目录返回 0 且不创建文件。
    final pruneService = EvidencePruneService(
      evidenceDir: '${scratch.path}/no-such-dir',
    );
    expect(await pruneService.pruneBefore(99), 0);
    expect(
      await File(EvidenceStore.filePath('${scratch.path}/no-such-dir')).exists(),
      isFalse,
    );
  });

  test('payload 契约校验与显式追加（无触发器路径）', () async {
    expect(validateEvidenceEvent(EvidenceKind.ownerWatermark,
        jsonEncode({'owner_id': 'a', 'scope_key': 's', 'kind': 'message', 'sequence': 3})), isNull);
    expect(validateEvidenceEvent(EvidenceKind.messageTombstone,
        jsonEncode({'owner_id': 'a', 'kind': 'message', 'item_id': 'm'})), isNull);
    expect(validateEvidenceEvent(EvidenceKind.messageTombstone,
        jsonEncode({'owner_id': 'a'})), isNotNull);
    expect(validateEvidenceEvent(EvidenceKind.deliveryReceipt,
        jsonEncode({'kind': 'proactive', 'slot_id': 'ps_x', 'owner_id': 'o', 'ai_profile_id': 'p', 'local_day': '2026-12-04', 'plan_slot': 1})), isNull);
    expect(validateEvidenceEvent(EvidenceKind.deliveryReceipt,
        jsonEncode({'kind': 'agent_writeback', 'owner_id': 'o'})), isNotNull);
    expect(validateEvidenceEvent(EvidenceKind.accountDeparted,
        jsonEncode({'account_id': 'a', 'departed_at': '2026-12-04T00:00:00Z'})), isNull);
    expect(validateEvidenceEvent(EvidenceKind.deviceRevoked,
        jsonEncode({'device_id': 'd', 'account_id': 'a'})), isNull);
    expect(validateEvidenceEvent('unknown', '{}')!.reason, 'unknown_kind');
    expect(validateEvidenceEvent(EvidenceKind.seqDeletion, 'nope')!.reason,
        'payload_not_json');
    expect(validateEvidenceEvent(EvidenceKind.seqDeletion, '[]')!.reason,
        'payload_not_object');

    // 显式追加（无触发器路径/运维补录）：写进 outbox → 同步进独立日志。
    final outbox = EvidenceOutbox.open(harness.dbPath)!;
    try {
      outbox.ensureCheckpointRow();
      final seq = outbox.append(EvidenceKind.ownerWatermark, {
        'owner_id': 'legacy-owner',
        'scope_key': 'chat-1',
        'kind': 'message',
        'sequence': 7,
      }, occurredAt: harness.now.millisecondsSinceEpoch);
      expect(seq, 1);
      expect(outbox.maxSeq(), 1);
    } finally {
      outbox.close();
    }
    final result = await EvidenceSyncer(
      liveDatabasePath: harness.dbPath,
      evidenceDir: harness.evidenceDir,
    ).sync();
    expect(result.ok, isTrue);
    expect(result.appended, 1);
    final events = readEvidenceEvents(
      evidenceDir: harness.evidenceDir,
      afterSeq: 0,
    );
    expect(events.single.kind, EvidenceKind.ownerWatermark);
    expect(events.single.payload['owner_id'], 'legacy-owner');
    expect(
      verifyEvidenceForRestore(evidenceDir: harness.evidenceDir, requiredSeq: 1)
          .ok,
      isTrue,
    );
    // 摘要辅助（不含 payload）。
    final summary = evidenceStoreSummary(harness.evidenceDir);
    expect(summary['ok'], isTrue);
    expect(summary['headSeq'], 1);
  });
}
