/// R3/E2 隔离恢复验证的细项测试：D7–D10、D11/D12 篡改 fail-closed、D23 数据
/// 目录守卫、工作目录守卫、重放幂等。
///
/// 阻断故事 T0–T3 在 `e2_restore_blocker_story_test.dart`；证据日志/同步在
/// `e2_restore_evidence_log_test.dart`。
@Timeout(Duration(minutes: 8))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/restore_data_dir_guard.dart';
import 'package:jingyu_host/src/lifecycle/restore_job.dart';
import 'package:jingyu_host/src/lifecycle/restore_replay.dart';
import 'package:jingyu_host/src/lifecycle/restore_verify.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/key_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'e2_restore_support.dart';

String _steps(RestoreVerifyReport report) => report.steps
    .map((step) => '${step.step}:${step.ok}:${step.detail}')
    .join(' | ');

void main() {
  late E2RestoreHarness harness;

  setUp(() async {
    harness = await E2RestoreHarness.create();
  });

  tearDown(() async {
    await harness.dispose();
  });

  Future<E2SnapshotArtifact> snapshotT0({
    bool withSlot = false,
    bool withVrm = false,
    bool withSharedAttachment = true,
  }) async {
    await seedBlockerT0(
      harness,
      withSlot: withSlot,
      withVrm: withVrm,
      withSharedAttachment: withSharedAttachment,
    );
    return buildE2Snapshot(harness, snapshotId: 'snap-t0');
  }

  test('D7–D9：快照后删消息/记忆、撤销设备、停用账号、投递回执 → 重放且零复活/零重复', () async {
    final t0 = await snapshotT0(withSlot: true);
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
    expect(head, greaterThan(t0.evidenceSeq));

    final workDir = '${harness.fixture.root.path}/restore-d7';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));
    final dbPath = '$workDir/host.sqlite';

    // D7：被删的消息/记忆不复活，墓碑与合法序号删除证据存在。
    expect(rawCount(dbPath, 'messages', where: "message_id = 'm-a1'"), 0);
    expect(rawCount(dbPath, 'encrypted_memory', where: "id = 'mem-a1'"), 0);
    expect(
      rawRows(
        dbPath,
        "SELECT 1 FROM owner_delete_tombstones WHERE owner_id = ? AND kind = 'message' AND item_id = 'm-a1'",
        [blockerA],
      ),
      isNotEmpty,
    );
    expect(
      rawRows(
        dbPath,
        "SELECT 1 FROM owner_delete_tombstones WHERE owner_id = ? AND kind = 'memory' AND item_id = 'mem-a1'",
        [blockerA],
      ),
      isNotEmpty,
    );
    expect(
      rawRows(
        dbPath,
        'SELECT 1 FROM message_seq_deletions WHERE conversation_id = ? AND seq = 1',
        [blockerConversation],
      ),
      isNotEmpty,
    );
    expect(
      rawCount(dbPath, 'messages', where: "message_id = 'm-b1'"),
      1,
      reason: '未被删除的消息必须保留',
    );
    expect(
      rawRows(
        dbPath,
        "SELECT sequence FROM owner_delete_watermarks WHERE owner_id = ? AND kind = 'message' AND scope_key = ?",
        [blockerA, blockerConversation],
      ).single['sequence'],
      1,
    );

    // D8：设备/刷新令牌不复活，账号保持停用。
    expect(rawCount(dbPath, 'device', where: "id = 'dev-a'"), 0);
    expect(
      rawCount(dbPath, 'refresh_token', where: "device_id = 'dev-a'"),
      0,
    );
    expect(
      rawRows(dbPath, 'SELECT disabled FROM account WHERE id = ?', [blockerA])
          .single['disabled'],
      1,
    );

    // D9：回执重放；槽位不可认领；agent writeback 回执只一条。
    expect(
      rawRows(
        dbPath,
        'SELECT state FROM proactive_receipts WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'sent',
    );
    expect(
      rawRows(
        dbPath,
        'SELECT state FROM proactive_slots WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'committed',
    );
    expect(
      rawCount(
        dbPath,
        'agent_writeback_receipts',
        where: 'operation_key = ?',
        args: [blockerWritebackOperation],
      ),
      1,
    );
    final afterDue = harness.now.millisecondsSinceEpoch + 7200000 + 1000;
    expect(
      rawRows(
        dbPath,
        "SELECT slot_id FROM proactive_slots WHERE valid_until > ? AND due_at <= ? "
        "AND (state = 'scheduled' OR (state = 'claimed' AND lease_until <= ?))",
        [afterDue, afterDue, afterDue],
      ),
      isEmpty,
      reason: '恢复后调度器不得再认领该槽位',
    );
    // 同一计划点再写一条 sent 回执会被唯一索引拒绝（结构上防重复投递）。
    final raw = openEvidenceDb(dbPath);
    try {
      raw.execute(
        '''INSERT INTO proactive_slots (slot_id, owner_id, ai_profile_id,
             channel, plan_id, local_day, plan_slot, nominal_at, due_at,
             valid_until, plan_revision, state, created_at, updated_at)
           VALUES ('ps_other', ?, ?, 'rule_greeting', 'plan-x', '2026-12-04',
                   600, 1, 1, 1, 0, 'scheduled', 1, 1)''',
        [blockerB, blockerProfile],
      );
      expect(
        () => raw.execute(
          '''INSERT INTO proactive_receipts (slot_id, owner_id, ai_profile_id,
               channel, local_day, plan_slot, client_msg_id, message_id, state,
               created_at)
             VALUES ('ps_other', ?, ?, 'rule_greeting', '2026-12-04', 600,
                     'rg-other', 'm-x', 'sent', 1)''',
          [blockerB, blockerProfile],
        ),
        throwsA(isA<sqlite.SqliteException>()),
        reason: 'visible plan 唯一索引必须拒绝同一计划点的第二条 sent 回执',
      );
    } finally {
      raw.close();
    }
    // 恢复库证据链对齐独立日志。
    expect(
      rawRows(dbPath, 'SELECT MAX(seq) AS m FROM evidence_outbox').single['m'],
      head,
    );
    expect(
      rawRows(
        dbPath,
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      ).single['synced_seq'],
      head,
    );
    expect(RestoreDataDirGuard.inspect(workDir).writable, isTrue);
  });

  test('D9 槽位已不在快照：重建 committed 槽位 + 回执 + 墓碑，仍阻断重复投递', () async {
    final t0 = await snapshotT0(withSlot: false);
    final nowMs = harness.now.millisecondsSinceEpoch;
    // T1：计划槽位在快照之后才创建并成功投递。
    await seedProactiveSlot(
      harness.fixture,
      slotId: blockerSlot,
      ownerId: blockerB,
      aiProfileId: blockerProfile,
      channel: 'rule_greeting',
      localDay: '2026-12-04',
      planSlot: 600,
      nominalAt: nowMs,
      dueAt: nowMs + 3600000,
      validUntil: nowMs + 7200000,
      state: 'scheduled',
      createdAt: nowMs,
    );
    await deliverProactiveB(harness);
    final head = await syncEvidence(harness);
    expect(head, greaterThan(t0.evidenceSeq));

    final workDir = '${harness.fixture.root.path}/restore-noslot';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));
    final dbPath = '$workDir/host.sqlite';

    expect(
      rawRows(
        dbPath,
        'SELECT state FROM proactive_slots WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'committed',
      reason: '槽位缺失时须重建 committed 槽位',
    );
    expect(
      rawRows(
        dbPath,
        'SELECT state FROM proactive_receipts WHERE slot_id = ?',
        [blockerSlot],
      ).single['state'],
      'sent',
    );
    final tombstoneKeys = rawRows(
      dbPath,
      "SELECT key FROM delivery_tombstones WHERE kind = 'proactive_slot' ORDER BY key",
    ).map((row) => row['key']).toList();
    expect(
      tombstoneKeys,
      containsAll([
        'slot:$blockerSlot',
        'occurrence:$blockerB|$blockerProfile|2026-12-04|600',
      ]),
    );
    final afterDue = harness.now.millisecondsSinceEpoch + 7200000 + 1000;
    expect(
      rawRows(
        dbPath,
        "SELECT slot_id FROM proactive_slots WHERE valid_until > ? AND due_at <= ? "
        "AND (state = 'scheduled' OR (state = 'claimed' AND lease_until <= ?))",
        [afterDue, afterDue, afterDue],
      ),
      isEmpty,
    );
    expect(
      rawRows(
        dbPath,
        "SELECT COUNT(*) AS c FROM proactive_receipts WHERE owner_id = ? AND "
        "ai_profile_id = ? AND local_day = '2026-12-04' AND plan_slot = 600 AND state = 'sent'",
        [blockerB, blockerProfile],
      ).single['c'],
      1,
    );
  });

  test('D10：模型缺失 → 记录 missing + 默认形象；strict 演练失败、运维模式继续', () async {
    await seedBlockerT0(harness);
    // T0 时模型字节就不在（缺失 → 清单 missing[]，不进 tar）。
    final vrmFile = File('${harness.vrmDir}/$blockerA/vrm-a.glb');
    expect(await vrmFile.exists(), isTrue);
    await vrmFile.delete();
    final t0 = await buildE2Snapshot(harness, snapshotId: 'snap-d10');
    expect(
      t0.manifest.missing.map((gap) => '${gap.kind}:${gap.id}'),
      contains('vrm:acct-a/vrm-a'),
    );
    expect(
      t0.manifest.entries.map((entry) => entry.id),
      isNot(contains('acct-a/vrm-a')),
    );
    await departBlockerA(harness);
    await deliverProactiveB(harness);
    await syncEvidence(harness);

    // strict 演练：任何媒体缺失 → 失败，无 verified.json、目录只读。
    final strictDir = '${harness.fixture.root.path}/restore-d10-strict';
    final strict = await restoreSnapshot(
      harness,
      t0,
      workDir: strictDir,
      strictMedia: true,
    );
    expect(strict.outcome, RestoreOutcome.failed);
    expect(strict.failureReason, 'media_missing');
    expect(await File('$strictDir/verified.json').exists(), isFalse);
    final strictGuard = RestoreDataDirGuard.inspect(strictDir);
    expect(strictGuard.writable, isFalse);
    final strictJob = await RestoreJobStore.read(strictDir);
    expect(strictJob!.state, RestoreJobState.failed);
    expect(strictJob.currentStep, restoreStepMedia);
    // 失败前不得重放：旧快照仍保留 A 的账号（隔离只读）。
    expect(rawCount('$strictDir/host.sqlite', 'account', where: 'id = ?', args: [blockerA]), 1);

    // 运维模式：记录缺失并继续；离开重放后 A 的模型索引/字节均不存在 → 默认形象。
    final operatorDir = '${harness.fixture.root.path}/restore-d10-operator';
    final report = await restoreSnapshot(harness, t0, workDir: operatorDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));
    expect(report.mediaMissing, contains('vrm:acct-a/vrm-a'));
    final dbPath = '$operatorDir/host.sqlite';
    expect(
      rawCount(dbPath, 'vrm_assets', where: 'owner_id = ?', args: [blockerA]),
      0,
    );
    expect(
      await File('$operatorDir/vrm/$blockerA/vrm-a.glb').exists(),
      isFalse,
    );
    expect(RestoreDataDirGuard.inspect(operatorDir).writable, isTrue);

    // 运维确认可接受缺失后：用非 strict 服务 resume 失败的 strict 作业 → 通过。
    final service = RestoreVerifyService(
      evidenceDir: harness.evidenceDir,
      decryptor: const MarkerRestoreDecryptor(),
      liveDataDir: harness.dataDir.path,
      strictMedia: false,
      now: () => harness.now,
    );
    final resumed = await service.resume(strictDir);
    expect(resumed.outcome, RestoreOutcome.verified, reason: _steps(resumed));
    expect(resumed.mediaMissing, contains('vrm:acct-a/vrm-a'));
    expect(RestoreDataDirGuard.inspect(strictDir).writable, isTrue);
  });

  test('D10 附件缺失：缺失 blob 记录 missing[]，不阻断合法媒体与离开重放', () async {
    await seedBlockerT0(harness, withSlot: false);
    // B 的附件字节在 T0 时缺失（索引仍在）。
    await File('${harness.mediaDir}/$blockerB/att-b').delete();
    final t0 = await buildE2Snapshot(harness, snapshotId: 'snap-d10-att');
    expect(
      t0.manifest.missing.map((gap) => '${gap.kind}:${gap.id}'),
      contains('attachment:att-b'),
    );
    await departBlockerA(harness);
    await syncEvidence(harness);
    final workDir = '${harness.fixture.root.path}/restore-d10-att';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));
    expect(report.mediaMissing, contains('attachment:att-b'));
    final dbPath = '$workDir/host.sqlite';
    // 缺失附件仍保留索引行（由使用方走默认/占位），A 的独占 blob 不存在。
    expect(
      rawCount(dbPath, 'attachments', where: 'id = ?', args: ['att-b']),
      1,
    );
    expect(
      await File('$workDir/media/$blockerB/att-b').exists(),
      isFalse,
    );
    expect(
      await File('$workDir/media/$blockerA/att-a-excl').exists(),
      isFalse,
    );
    expect(
      await File('$workDir/media/$blockerA/att-shared').exists(),
      isTrue,
      reason: '共享附件仍须可打开',
    );
  });

  test('D11/D12：摘要不符、篡改、掉成员、多余成员、清单/KEK/库损坏 → fail closed', () async {
    final t0 = await snapshotT0(withSlot: false);
    final root = harness.fixture.root.path;

    Future<void> expectFail(
      String name, {
      required String archivePath,
      required String sha256,
      required String reason,
      String? step,
    }) async {
      final workDir = '$root/variant-$name';
      final report = await restoreArchive(
        harness,
        archivePath: archivePath,
        expectedSha256: sha256,
        snapshotId: t0.snapshotId,
        evidenceSeq: t0.evidenceSeq,
        workDir: workDir,
      );
      expect(
        report.outcome,
        RestoreOutcome.failed,
        reason: '$name: ${_steps(report)}',
      );
      expect(report.failureReason, reason, reason: '$name: ${_steps(report)}');
      if (step != null) {
        expect(
          report.steps.last.step,
          step,
          reason: '$name 应在 $step 步失败',
        );
      }
      expect(
        await File('$workDir/verified.json').exists(),
        isFalse,
        reason: '$name：失败后不得有 verified.json',
      );
      final guard = RestoreDataDirGuard.inspect(workDir);
      expect(guard.writable, isFalse, reason: '$name：失败后目录必须只读');
      final job = await RestoreJobStore.read(workDir);
      expect(job!.state, RestoreJobState.failed);
      // 活数据目录未被触碰。
      expect(
        rawCount(harness.dbPath, 'account', where: 'id = ?', args: [blockerA]),
        1,
      );
      expect(
        rawCount(harness.dbPath, 'messages', where: "message_id = 'm-a1'"),
        1,
      );
    }

    // 1) 密文摘要与台账不符（步骤 2a）。
    await expectFail(
      'digest',
      archivePath: t0.archivePath,
      sha256: '0' * 64,
      reason: 'digest_mismatch',
      step: restoreStepDigest,
    );

    // 2) 归档缺失。
    await expectFail(
      'missing-archive',
      archivePath: '$root/no-such.tar.age',
      sha256: t0.cipherSha256,
      reason: 'archive_missing',
      step: restoreStepDigest,
    );

    // 3) 截断归档（明文 tar 被截断）。
    final truncated = await buildVariantArchive(
      t0,
      'truncated',
      truncateTar: true,
    );
    await expectFail(
      'truncated',
      archivePath: truncated.archivePath,
      sha256: truncated.sha256,
      reason: 'archive_invalid',
      step: restoreStepDecrypt,
    );

    // 4) 掉必需成员（host.sqlite.kek）。
    final noKek = await buildVariantArchive(
      t0,
      'no-kek',
      mutate: (extracted) {
        File('${extracted.path}/host.sqlite.kek').deleteSync();
      },
    );
    await expectFail(
      'no-kek',
      archivePath: noKek.archivePath,
      sha256: noKek.sha256,
      reason: 'archive_invalid',
      step: restoreStepDecrypt,
    );

    // 5) 媒体成员被篡改（大小/摘要不符）。
    final tamperedMedia = await buildVariantArchive(
      t0,
      'tampered-media',
      mutate: (extracted) {
        File('${extracted.path}/media/att-b').writeAsBytesSync([1, 2, 3]);
      },
    );
    await expectFail(
      'tampered-media',
      archivePath: tamperedMedia.archivePath,
      sha256: tamperedMedia.sha256,
      reason: 'media_digest_mismatch',
      step: restoreStepMedia,
    );

    // 6) 掉一个媒体成员（清单有、归档没有）。
    final droppedMedia = await buildVariantArchive(
      t0,
      'dropped-media',
      mutate: (extracted) {
        File('${extracted.path}/media/att-b').deleteSync();
      },
    );
    await expectFail(
      'dropped-media',
      archivePath: droppedMedia.archivePath,
      sha256: droppedMedia.sha256,
      reason: 'media_member_missing',
      step: restoreStepMedia,
    );

    // 7) 归档夹带清单外的媒体成员。
    final extraMedia = await buildVariantArchive(
      t0,
      'extra-media',
      mutate: (extracted) {
        File('${extracted.path}/media/ghost').writeAsBytesSync([9, 9, 9]);
      },
    );
    await expectFail(
      'extra-media',
      archivePath: extraMedia.archivePath,
      sha256: extraMedia.sha256,
      reason: 'archive_unexpected_member',
      step: restoreStepMedia,
    );

    // 8) 清单被改（摘要不再匹配）。
    final tamperedManifest = await buildVariantArchive(
      t0,
      'tampered-manifest',
      mutate: (extracted) {
        final file = File('${extracted.path}/manifest.json');
        final map =
            (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();
        final entries = (map['entries']! as List).cast<Map<String, Object?>>();
        entries.first['sha256'] = 'deadbeef';
        file.writeAsStringSync(jsonEncode(map));
      },
    );
    await expectFail(
      'tampered-manifest',
      archivePath: tamperedManifest.archivePath,
      sha256: tamperedManifest.sha256,
      reason: 'manifest_invalid',
      step: restoreStepMedia,
    );

    // 9) 错误 KEK（与 wrapped_dek 不匹配）：先用 writeKekFile 生成另一个
    //    平台保护的 KEK 文件，再替换归档里的 host.sqlite.kek。
    final otherKekPath = '$root/other.kek';
    await writeKekFile(
      otherKekPath,
      Uint8List.fromList(List<int>.generate(32, (i) => (i * 7 + 11) % 251)),
    );
    final otherKekBytes = await File(otherKekPath).readAsBytes();
    final wrongKek = await buildVariantArchive(
      t0,
      'wrong-kek',
      mutate: (extracted) {
        File(
          '${extracted.path}/host.sqlite.kek',
        ).writeAsBytesSync(otherKekBytes);
      },
    );
    await expectFail(
      'wrong-kek',
      archivePath: wrongKek.archivePath,
      sha256: wrongKek.sha256,
      reason: 'kek_unwrap_failed',
      step: restoreStepIntegrity,
    );

    // 10) host.sqlite 被破坏（非 SQLite 字节）。
    final corruptDb = await buildVariantArchive(
      t0,
      'corrupt-db',
      mutate: (extracted) {
        File(
          '${extracted.path}/host.sqlite',
        ).writeAsBytesSync(List<int>.filled(4096, 0x41));
      },
    );
    final corruptReport = await restoreArchive(
      harness,
      archivePath: corruptDb.archivePath,
      expectedSha256: corruptDb.sha256,
      snapshotId: t0.snapshotId,
      evidenceSeq: t0.evidenceSeq,
      workDir: '$root/variant-corrupt-db',
    );
    expect(corruptReport.outcome, RestoreOutcome.failed);
    expect(
      corruptReport.failureReason,
      anyOf('integrity_failed', 'foreign_key_violation'),
      reason: _steps(corruptReport),
    );
    expect(
      await File('$root/variant-corrupt-db/verified.json').exists(),
      isFalse,
    );
    expect(
      RestoreDataDirGuard.inspect('$root/variant-corrupt-db').writable,
      isFalse,
    );
  });

  test('D23 数据目录守卫：未验证/标记不一致/缺库 → 只读 pending_verification', () async {
    final t0 = await snapshotT0();
    final workDir = '${harness.fixture.root.path}/restore-d23';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));

    // 全新/空目录与普通活目录（无恢复标记）→ 可写。
    final emptyDir = Directory('${harness.fixture.root.path}/empty');
    await emptyDir.create(recursive: true);
    expect(RestoreDataDirGuard.inspect(emptyDir.path).writable, isTrue);
    expect(RestoreDataDirGuard.inspect(emptyDir.path).restored, isFalse);
    final live = RestoreDataDirGuard.inspect(harness.dataDir.path);
    expect(live.writable, isTrue);
    expect(live.restored, isFalse);

    // 已验证的恢复目录 → 可写，db 摘要一致。
    final verifiedState = RestoreDataDirGuard.inspect(workDir);
    expect(verifiedState.writable, isTrue, reason: '${verifiedState.reason}');
    expect(verifiedState.verified, isTrue);
    expect(verifiedState.restored, isTrue);
    expect(await RestoreDataDirGuard.verifyDatabaseDigest(workDir), isTrue);

    final verifiedFile = File('$workDir/verified.json');
    final stateFile = File('$workDir/restore_state.json');
    final jobFile = File('$workDir/restore_job.json');
    final verifiedBytes = await verifiedFile.readAsBytes();
    final stateBytes = await stateFile.readAsBytes();
    final jobBytes = await jobFile.readAsBytes();

    Future<void> reset() async {
      await verifiedFile.writeAsBytes(verifiedBytes, flush: true);
      await stateFile.writeAsBytes(stateBytes, flush: true);
      await jobFile.writeAsBytes(jobBytes, flush: true);
    }

    // 缺 verified.json。
    await verifiedFile.delete();
    var state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'verified_marker_missing');
    expect(
      () => RestoreDataDirGuard.requireWritable(workDir),
      throwsA(isA<RestoreDataDirBlocked>()),
    );
    await reset();

    // verified.json 损坏。
    await verifiedFile.writeAsString('{not-json');
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'verified_marker_invalid');
    await reset();

    // verified.json 被改为非 verified 结论。
    await verifiedFile.writeAsString(
      jsonEncode({
        ...jsonDecode(utf8.decode(verifiedBytes)) as Map<String, Object?>,
        'outcome': 'pending_verification',
      }),
    );
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'verified_marker_invalid');
    await reset();

    // 状态标记仍为未验证，但 verified.json 存在 → 不一致 → 只读。
    final stateMap =
        (jsonDecode(utf8.decode(stateBytes)) as Map).cast<String, Object?>();
    await stateFile.writeAsString(
      jsonEncode({...stateMap, 'verified': false}),
    );
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'marker_mismatch');
    await reset();

    // 状态标记损坏。
    await stateFile.writeAsString('{bad');
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'state_marker_invalid');
    await reset();

    // 作业日志仍为 running / 与 verified.json 不一致 → 只读。
    final jobMap =
        (jsonDecode(utf8.decode(jobBytes)) as Map).cast<String, Object?>();
    await jobFile.writeAsString(
      jsonEncode({...jobMap, 'state': 'running'}),
    );
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'job_marker_mismatch');
    await reset();
    await jobFile.writeAsString('{bad');
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'job_marker_invalid');
    await reset();

    // 只读结论不应触碰文件；reset 后可写。
    expect(RestoreDataDirGuard.inspect(workDir).writable, isTrue);

    // host.sqlite 缺失 → 只读。
    final dbFile = File('$workDir/host.sqlite');
    final dbBytes = await dbFile.readAsBytes();
    await dbFile.delete();
    state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.reason, 'host_database_missing');
    await dbFile.writeAsBytes(dbBytes, flush: true);
    expect(RestoreDataDirGuard.inspect(workDir).writable, isTrue);

    // 数据库字节被改 → 完整摘要复核为 false（轻量守卫不重算，由显式调用核对）。
    final tampered = List<int>.from(dbBytes)..[0] = dbBytes[0] ^ 0xff;
    await dbFile.writeAsBytes(tampered, flush: true);
    expect(await RestoreDataDirGuard.verifyDatabaseDigest(workDir), isFalse);
    await dbFile.writeAsBytes(dbBytes, flush: true);
    expect(await RestoreDataDirGuard.verifyDatabaseDigest(workDir), isTrue);
  });

  test('工作目录守卫与请求校验：非空目录/文件/活目录内/日志不匹配', () async {
    final t0 = await snapshotT0();
    final root = harness.fixture.root.path;

    // 非空目录：拒绝，且不写入任何东西。
    final nonEmpty = Directory('$root/non-empty');
    await nonEmpty.create(recursive: true);
    final keep = File('${nonEmpty.path}/keep.txt');
    await keep.writeAsString('keep');
    final nonEmptyReport = await restoreSnapshot(
      harness,
      t0,
      workDir: nonEmpty.path,
    );
    expect(nonEmptyReport.outcome, RestoreOutcome.failed);
    expect(nonEmptyReport.failureReason, 'work_dir_not_empty');
    expect(await keep.readAsString(), 'keep');
    expect(await File('${nonEmpty.path}/restore_job.json').exists(), isFalse);
    expect(await File('${nonEmpty.path}/verified.json').exists(), isFalse);
    expect(
      (await nonEmpty.list().toList()).length,
      1,
      reason: '拒绝时不得在非空目录里新增文件',
    );

    // 路径是文件。
    final filePath = File('$root/not-a-dir');
    await filePath.writeAsString('x');
    final fileReport = await restoreSnapshot(
      harness,
      t0,
      workDir: filePath.path,
    );
    expect(fileReport.failureReason, 'work_dir_is_file');
    expect(await filePath.readAsString(), 'x');

    // 活数据目录内（不存在子目录）→ 拒绝，不创建。
    final inside = '${harness.dataDir.path}/restore-inside';
    final insideReport = await restoreSnapshot(harness, t0, workDir: inside);
    expect(insideReport.failureReason, 'work_dir_is_live_data_dir');
    expect(await Directory(inside).exists(), isFalse);

    // 活数据目录本身（非空）→ 拒绝。
    final liveReport = await restoreSnapshot(
      harness,
      t0,
      workDir: harness.dataDir.path,
    );
    expect(liveReport.failureReason, 'work_dir_not_empty');
    expect(await File('${harness.dataDir.path}/verified.json').exists(), isFalse);

    if (!Platform.isWindows) {
      final target = Directory('$root/symlink-target');
      await target.create(recursive: true);
      final link = Link('$root/symlink-work');
      await link.create(target.path);
      final linkReport = await restoreSnapshot(
        harness,
        t0,
        workDir: link.path,
      );
      expect(linkReport.failureReason, 'work_dir_is_symlink');
    }

    // 已有作业但请求不一致（不同 snapshotId）→ 拒绝，不触碰目录。
    final workDir = '$root/restore-mismatch';
    final ok = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(ok.outcome, RestoreOutcome.verified, reason: _steps(ok));
    final journalBefore = await File(RestoreJobStore.path(workDir)).readAsString();
    final mismatch = await restoreArchive(
      harness,
      archivePath: t0.archivePath,
      expectedSha256: t0.cipherSha256,
      snapshotId: 'snap-other',
      evidenceSeq: t0.evidenceSeq,
      workDir: workDir,
    );
    expect(mismatch.outcome, RestoreOutcome.failed);
    expect(mismatch.failureReason, 'work_dir_job_mismatch');
    expect(await File(RestoreJobStore.path(workDir)).readAsString(), journalBefore);
    // 日志损坏 → 拒绝且不触碰目录数据。
    await File(RestoreJobStore.path(workDir)).writeAsString('{broken');
    final corruptJournal = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(corruptJournal.outcome, RestoreOutcome.failed);
    expect(corruptJournal.failureReason, 'journal_corrupt');
    // 损坏日志下 resume 抛 RestoreJobException（fail-closed）。
    final service = RestoreVerifyService(
      evidenceDir: harness.evidenceDir,
      decryptor: const MarkerRestoreDecryptor(),
      liveDataDir: harness.dataDir.path,
      now: () => harness.now,
    );
    await expectLater(
      service.resume(workDir),
      throwsA(isA<RestoreJobException>()),
    );
    await expectLater(
      service.resume('$root/no-such-workdir'),
      throwsA(isA<RestoreJobException>()),
    );
  });

  test('重放幂等：对已验证的恢复库再重放同一批证据不产生副作用', () async {
    await seedBlockerT0(harness);
    final t0 = await buildE2Snapshot(harness, snapshotId: 'snap-idem');
    await departBlockerA(harness);
    await deliverProactiveB(harness);
    final head = await syncEvidence(harness);
    final events = readEvidenceEvents(
      evidenceDir: harness.evidenceDir,
      afterSeq: t0.evidenceSeq,
    );
    final workDir = '${harness.fixture.root.path}/restore-idem';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.verified, reason: _steps(report));
    final dbPath = '$workDir/host.sqlite';
    final beforeCounts = <String, int>{
      for (final table in [
        'messages',
        'attachments',
        'proactive_receipts',
        'proactive_slots',
        'delivery_tombstones',
        'agent_writeback_receipts',
        'deletion_receipts',
        'departure_ledger',
        'owner_delete_tombstones',
        'evidence_outbox',
      ])
        table: rawCount(dbPath, table),
    };

    final replay = RestoreEvidenceReplay(now: () => harness.now);
    final second = await replay.replay(
      restoredDatabasePath: dbPath,
      mediaDir: '$workDir/media',
      vrmDir: '$workDir/vrm',
      snapshotEvidenceSeq: t0.evidenceSeq,
      evidenceHeadSeq: head,
      events: events,
    );
    // 第二次重放：删除行/回执/墓碑全部幂等（0 新增/0 删除）；事件计数仍反映
    // "处理过的证据条数"（tombstones 等按事件计数，不是按行变化）。
    expect(second.removedRows, 0);
    expect(second.receiptsInserted, 0);
    expect(second.deliveryTombstones, 0);
    expect(second.departedAccounts, 1, reason: '离开事件仍被识别（purge 对已删账号空操作）');
    expect(second.outboxMaterialized, events.length);
    expect(second.checkpointSeq, head);
    for (final entry in beforeCounts.entries) {
      expect(
        rawCount(dbPath, entry.key),
        entry.value,
        reason: '${entry.key} 行数不得因重放变化',
      );
    }
    expect(
      rawRows(dbPath, 'SELECT MAX(seq) AS m FROM evidence_outbox').single['m'],
      head,
    );
    expect(
      rawRows(
        dbPath,
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      ).single['synced_seq'],
      head,
    );
    await expectBlockerT2(
      workDir,
      clockMsAfterDue: harness.now.millisecondsSinceEpoch + 7200000 + 1000,
    );
  });
}
