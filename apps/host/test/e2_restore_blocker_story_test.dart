/// R3/E2 阻断故事 T0–T3（FR-64，恢复侧自动化）。
///
/// 夹具：真实 SQLite（默认迁移计划 + 1333 触发器）+ 2 账号 A/B、A 的独占附件、
/// 被 B 引用的共享附件、A 的 VRM、B 的待投递计划槽位；T0 快照（真实清单 + tar
/// + 标记密文）→ T1 A 真实离开清理（`SqliteDepartureStore.purge` + 回执/台账）
/// 且 B 的计划消息真实投递 → T2 恢复 T0 快照：A 零复活、B 零重复投递、合法
/// 媒体可打开、模型缺失走默认；T3 在每一步边界注入崩溃 → 重启 resume → 复查。
///
/// 说明：加密用标记密文（与 e2-backup 的测试加密器成对）；真实 `age` 往返是
/// opt-in 项。B 的 T1 可见消息属于 T0 之后的状态，恢复 T0 后不会凭空重建，
/// 由重放的回执 + 槽位 committed 阻断再次投递。
@Timeout(Duration(minutes: 8))
library;

import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/restore_data_dir_guard.dart';
import 'package:jingyu_host/src/lifecycle/restore_job.dart';
import 'package:jingyu_host/src/lifecycle/restore_verify.dart';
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

  Future<E2SnapshotArtifact> takeT0({bool withSlot = true}) async {
    await seedBlockerT0(harness, withSlot: withSlot);
    // 一个 T0 之前的真实证据事件（停用一个无关账号），让快照 evidence_seq > 0。
    await seedAccount(harness.fixture, id: 'acct-old');
    await harness.fixture.database.execute(
      "UPDATE account SET disabled = 1 WHERE id = 'acct-old'",
    );
    final snapshot = await buildE2Snapshot(harness, snapshotId: 'snap-t0');
    expect(snapshot.evidenceSeq, greaterThanOrEqualTo(1));
    expect(snapshot.manifest.missing, isEmpty);
    expect(snapshot.manifest.mismatch, isEmpty);
    expect(
      snapshot.manifest.entries.map((entry) => entry.id),
      containsAll(['att-a-excl', 'att-shared', 'att-b', 'acct-a/vrm-a']),
    );
    // 快照门禁：同步完成（检查点 == outbox 最大 == 独立日志 head）。
    final state = outboxState(harness);
    expect(state.checkpoint, state.max);
    expect(evidenceHead(harness), state.max);
    return snapshot;
  }

  Future<void> runT1() async {
    await departBlockerA(harness);
    await deliverProactiveB(harness);
    final synced = await syncEvidence(harness);
    expect(synced, greaterThan(1));
    // T1 之后活库里 B 只有 1 条计划投递消息。
    expect(
      rawCount(
        harness.dbPath,
        'messages',
        where: 'sender_id = ?',
        args: [blockerAiAccount],
      ),
      1,
    );
  }

  test('T0–T2：恢复 T0 快照后 A 零复活、B 零重复投递、合法媒体可打开', () async {
    final t0 = await takeT0();
    await runT1();
    final afterT1 = evidenceHead(harness);

    // 证据日志包含 A 的删除/离开与 B 的成功投递。
    final events = readEvidenceEvents(
      evidenceDir: harness.evidenceDir,
      afterSeq: 0,
    );
    final kinds = {for (final event in events) event.kind};
    expect(
      kinds,
      containsAll([
        'message_tombstone',
        'memory_tombstone',
        'owner_watermark',
        'seq_deletion',
        'account_departed',
        'device_revoked',
        'refresh_token_revoked',
        'delivery_receipt',
      ]),
    );

    final workDir = '${harness.fixture.root.path}/restore-t2';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(
      report.outcome,
      RestoreOutcome.verified,
      reason:
          'failureReason=${report.failureReason} steps='
          '${report.steps.map((step) => '${step.step}:${step.ok}:${step.detail}').join(' | ')}',
    );
    expect(report.failureReason, isNull);
    expect(report.evidenceSeq, t0.evidenceSeq);
    expect(report.evidenceHeadSeq, afterT1);
    // 模型缺失 → 默认形象（报告如实列出）。
    expect(report.mediaMissing, contains('vrm:acct-a/vrm-a'));
    // 所有步骤按顺序通过。
    expect(
      report.steps.map((step) => step.step).toList(),
      restoreStepOrder,
    );
    expect(report.steps.every((step) => step.ok), isTrue);

    await expectBlockerT2(
      workDir,
      clockMsAfterDue: harness.now.millisecondsSinceEpoch + 7200000 + 1000,
    );

    // 已验证状态：verified.json + 状态标记 + 作业日志 + 数据目录守卫可写。
    final verifiedFile = File('$workDir/verified.json');
    expect(await verifiedFile.exists(), isTrue);
    final verified = RestoreDataDirGuard.readVerifiedMarker(workDir);
    expect(verified, isNotNull);
    expect(verified!.snapshotId, 'snap-t0');
    expect(verified.archiveSha256, t0.cipherSha256);
    expect(verified.evidenceHeadSeq, afterT1);
    expect(verified.mediaMissing, contains('vrm:acct-a/vrm-a'));
    final state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isTrue, reason: '${state.reason} ${state.detail}');
    expect(state.verified, isTrue);
    expect(state.restored, isTrue);
    final job = await RestoreJobStore.read(workDir);
    expect(job, isNotNull);
    expect(job!.state, RestoreJobState.verified);
    expect(job.currentStep, isNull);
    expect(job.completedSteps, restoreStepOrder);

    // 重复 resume 是无操作：不改写日志/标记。
    final service = RestoreVerifyService(
      evidenceDir: harness.evidenceDir,
      decryptor: const MarkerRestoreDecryptor(),
      liveDataDir: harness.dataDir.path,
      now: () => harness.now,
    );
    final journalBefore = await File(
      RestoreJobStore.path(workDir),
    ).readAsString();
    final verifiedBefore = await verifiedFile.readAsString();
    final again = await service.resume(workDir);
    expect(again.outcome, RestoreOutcome.verified);
    expect(await File(RestoreJobStore.path(workDir)).readAsString(), journalBefore);
    expect(await verifiedFile.readAsString(), verifiedBefore);
    // 同请求的 verify 重试同样幂等。
    final retry = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(retry.outcome, RestoreOutcome.verified);
    expect(await File(RestoreJobStore.path(workDir)).readAsString(), journalBefore);
  });

  test('D20：活库被删但独立证据日志完好，恢复仍验证通过并正确重放', () async {
    final t0 = await takeT0();
    await runT1();
    // 活库与活媒体都消失（模拟活数据全毁；只有归档 + 第二块盘上的证据日志）。
    await harness.fixture.database.close();
    for (final suffix in ['', '-wal', '-shm']) {
      final file = File('${harness.dbPath}$suffix');
      if (await file.exists()) await file.delete();
    }
    if (await harness.dataDir.exists()) {
      await harness.dataDir.delete(recursive: true);
    }
    expect(await File(harness.dbPath).exists(), isFalse);

    final workDir = '${harness.fixture.root.path}/restore-d20';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(
      report.outcome,
      RestoreOutcome.verified,
      reason:
          'failureReason=${report.failureReason} steps='
          '${report.steps.map((step) => '${step.step}:${step.ok}:${step.detail}').join(' | ')}',
    );
    await expectBlockerT2(
      workDir,
      clockMsAfterDue: harness.now.millisecondsSinceEpoch + 7200000 + 1000,
    );
    expect(RestoreDataDirGuard.inspect(workDir).writable, isTrue);
  });

  test('D21/F14：独立证据日志缺失 → 只读 pending_verification，补齐后 resume 通过', () async {
    final t0 = await takeT0();
    await runT1();
    final evidenceFile = File(EvidenceStore.filePath(harness.evidenceDir));
    expect(await evidenceFile.exists(), isTrue);
    final backup = File('${harness.fixture.root.path}/evidence.bak');
    await evidenceFile.rename(backup.path);
    expect(await evidenceFile.exists(), isFalse);

    final workDir = '${harness.fixture.root.path}/restore-d21';
    final report = await restoreSnapshot(harness, t0, workDir: workDir);
    expect(report.outcome, RestoreOutcome.pendingVerification);
    expect(report.failureReason, 'evidence_missing');
    expect(report.evidenceHeadSeq, 0);
    // 证据门禁在重放之前：工作目录里的旧快照仍含 A 的行，但它是只读未验证态。
    final pendingDb = '$workDir/host.sqlite';
    expect(
      rawCount(pendingDb, 'account', where: 'id = ?', args: [blockerA]),
      1,
      reason: '证据缺失时不得重放/删除（旧快照原样隔离）',
    );
    expect(await File('$workDir/verified.json').exists(), isFalse);
    final state = RestoreDataDirGuard.inspect(workDir);
    expect(state.writable, isFalse);
    expect(state.pendingVerification, isTrue);
    expect(state.reason, 'pending_verification');
    final job = await RestoreJobStore.read(workDir);
    expect(job!.state, RestoreJobState.pendingVerification);
    expect(job.currentStep, restoreStepEvidence);
    expect(job.failureReason, 'evidence_missing');
    expect(job.completedSteps, isNot(contains(restoreStepReplay)));

    // 证据日志修复后 resume → 重放并验证通过。
    await backup.rename(evidenceFile.path);
    final service = RestoreVerifyService(
      evidenceDir: harness.evidenceDir,
      decryptor: const MarkerRestoreDecryptor(),
      liveDataDir: harness.dataDir.path,
      now: () => harness.now,
    );
    final resumed = await service.resume(workDir);
    expect(
      resumed.outcome,
      RestoreOutcome.verified,
      reason:
          'failureReason=${resumed.failureReason} steps='
          '${resumed.steps.map((step) => '${step.step}:${step.ok}:${step.detail}').join(' | ')}',
    );
    await expectBlockerT2(
      workDir,
      clockMsAfterDue: harness.now.millisecondsSinceEpoch + 7200000 + 1000,
    );
    expect(RestoreDataDirGuard.inspect(workDir).writable, isTrue);
    expect((await RestoreJobStore.read(workDir))!.state, RestoreJobState.verified);
  });

  test('D21：证据日志中间缺条（gap）或落后（behind）→ pending_verification 并报告缺口', () async {
    final t0 = await takeT0();
    await runT1();
    final evidenceFile = File(EvidenceStore.filePath(harness.evidenceDir));
    final original = await evidenceFile.readAsBytes();

    // 1) gap：删掉中间一条（meta head 不变）→ count 不符。
    Future<void> mutate(void Function(dynamic db) body) async {
      final db = openEvidenceDb(evidenceFile.path);
      try {
        body(db);
      } finally {
        db.close();
      }
    }

    await evidenceFile.writeAsBytes(original, flush: true);
    await mutate((db) {
      final rows = db.select(
        'SELECT seq FROM evidence_entries ORDER BY seq LIMIT 1 OFFSET 1',
      );
      db.execute('DELETE FROM evidence_entries WHERE seq = ?', [rows.single['seq']]);
    });
    final gapReport = await restoreSnapshot(
      harness,
      t0,
      workDir: '${harness.fixture.root.path}/restore-gap',
    );
    expect(gapReport.outcome, RestoreOutcome.pendingVerification);
    expect(gapReport.failureReason, 'evidence_gap');
    final gapStep = gapReport.steps.firstWhere((step) => step.step == 'evidence');
    expect(gapStep.ok, isFalse);
    expect(gapStep.detail, contains('evidence_gap'));
    expect(
      RestoreDataDirGuard.inspect('${harness.fixture.root.path}/restore-gap').writable,
      isFalse,
    );
    expect(
      await File('${harness.fixture.root.path}/restore-gap/verified.json').exists(),
      isFalse,
    );

    // 2) behind：截掉快照所需之后的全部条目（head = evidence_seq - 1）→
    //    head < snapshot.evidence_seq，日志不再覆盖快照。
    await evidenceFile.writeAsBytes(original, flush: true);
    await mutate((db) {
      db.execute('DELETE FROM evidence_entries WHERE seq >= ?', [
        t0.evidenceSeq,
      ]);
      db.execute('UPDATE evidence_meta SET head_seq = ? WHERE id = 1', [
        t0.evidenceSeq - 1,
      ]);
    });
    final behindReport = await restoreSnapshot(
      harness,
      t0,
      workDir: '${harness.fixture.root.path}/restore-behind',
    );
    expect(behindReport.outcome, RestoreOutcome.pendingVerification);
    expect(behindReport.failureReason, 'evidence_behind');
    final behindStep = behindReport.steps.firstWhere(
      (step) => step.step == 'evidence',
    );
    expect(behindStep.detail, contains('evidence_behind'));
    expect(behindStep.detail, contains('required=${t0.evidenceSeq}'));
    final job = await RestoreJobStore.read(
      '${harness.fixture.root.path}/restore-behind',
    );
    expect(job!.state, RestoreJobState.pendingVerification);
    expect(job.evidenceHeadSeq, t0.evidenceSeq - 1);
    expect(
      await File('${harness.fixture.root.path}/restore-behind/verified.json')
          .exists(),
      isFalse,
    );
    expect(
      RestoreDataDirGuard.inspect(
        '${harness.fixture.root.path}/restore-behind',
      ).writable,
      isFalse,
    );
  });

  test('T3：在每一步边界崩溃 → 重启 resume 恰好完成一次 → T2 断言全部复验', () async {
    final t0 = await takeT0();
    await runT1();
    final clockAfterDue = harness.now.millisecondsSinceEpoch + 7200000 + 1000;
    const boundaries = <(String, String)>[
      ('after', restoreStepDecrypt),
      ('after', restoreStepIntegrity),
      ('after', restoreStepForeignKeys),
      ('after', restoreStepMedia),
      ('before', restoreStepReplay),
      ('after', restoreStepReplay),
      ('before', restoreStepGate),
    ];
    for (final (phase, step) in boundaries) {
      final workDir =
          '${harness.fixture.root.path}/restore-t3-$phase-$step';
      // 崩溃：verify 抛出注入异常，日志停在边界，不写 verified.json。
      await expectLater(
        restoreSnapshot(
          harness,
          t0,
          workDir: workDir,
          faults: CrashAt(phase, step),
        ),
        throwsA(isA<RestoreFaultInjected>()),
        reason: '$phase $step 应模拟崩溃',
      );
      expect(
        await File('$workDir/verified.json').exists(),
        isFalse,
        reason: '$phase $step：崩溃后不得有 verified.json（无部分提升）',
      );
      final crashed = RestoreDataDirGuard.inspect(workDir);
      expect(
        crashed.writable,
        isFalse,
        reason: '$phase $step：崩溃后目录必须只读未验证',
      );
      final journal = await RestoreJobStore.read(workDir);
      expect(journal, isNotNull, reason: '$phase $step：作业日志必须持久化');
      expect(journal!.state, RestoreJobState.running);
      expect(journal.isVerified, isFalse);
      if (phase == 'before') {
        expect(
          journal.currentStep,
          step,
          reason: 'before $step：日志 currentStep 应为该步骤',
        );
        expect(journal.completedSteps, isNot(contains(step)));
      } else {
        expect(journal.currentStep, isNull);
        expect(journal.completedSteps, contains(step));
      }

      // 重启（新服务实例）→ resume 完成一次。
      final service = RestoreVerifyService(
        evidenceDir: harness.evidenceDir,
        decryptor: const MarkerRestoreDecryptor(),
        liveDataDir: harness.dataDir.path,
        now: () => harness.now,
      );
      final resumed = await service.resume(workDir);
      expect(
        resumed.outcome,
        RestoreOutcome.verified,
        reason:
            '$phase $step resume: ${resumed.failureReason} '
            '${resumed.steps.map((s) => '${s.step}:${s.ok}:${s.detail}').join(' | ')}',
      );
      expect(
        resumed.steps.map((s) => s.step).toList(),
        restoreStepOrder,
        reason: '$phase $step：最终报告应覆盖全部步骤',
      );
      await expectBlockerT2(workDir, clockMsAfterDue: clockAfterDue);
      final verifiedState = RestoreDataDirGuard.inspect(workDir);
      expect(verifiedState.writable, isTrue);
      final verified = await RestoreJobStore.read(workDir);
      expect(verified!.state, RestoreJobState.verified);
      expect(verified.currentStep, isNull);
      expect(verified.resumes, 1);

      // 第二次 resume 是无操作：日志/标记字节不变。
      final journalBefore = await File(
        RestoreJobStore.path(workDir),
      ).readAsString();
      final verifiedBefore = await File('$workDir/verified.json').readAsString();
      final second = await service.resume(workDir);
      expect(second.outcome, RestoreOutcome.verified);
      expect(await File(RestoreJobStore.path(workDir)).readAsString(), journalBefore);
      expect(await File('$workDir/verified.json').readAsString(), verifiedBefore);
    }
  });
}
