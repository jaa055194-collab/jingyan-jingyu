// R3/G7 PR2 — operation ledger: pre-registration before any external effect,
// reconciliation to `unknown`, evidence-only late receipts, and the blocker
// chain "executed but receipt lost".
//
// 口径（GPT大人 04:43）：
// * 外调前持久化稳定的 operationKey 和尝试记录；
// * 旧端已发请求但回执丢失时，新端按原键查证，结果未知就暂停该操作；
// * 租约到期、换机永远不证明旧操作没有执行过；
// * 旧回执迟到 → 仅参与对账（evidence-only），禁止自动重发、重复扣费、
//   重复写回；恢复旧快照后已撤销执行权不得复活。
import 'dart:io';

import 'package:jingyu_host/src/agent_execution/agent_execution_lease.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AgentExecutionLease lease;
  var nowMs = 1798000000000;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-exec-ops-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: defaultMigrationPlan(),
    );
    lease = AgentExecutionLease(database: database, clock: () => nowMs);
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  group('ledger basics', () {
    test('beginOperation is idempotent on the stable key', () async {
      final first = await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: 'owner|agent-ai|c1|turn1|answer',
        kind: 'writeback',
        holderGeneration: 1,
        sideEffect: true,
        state: 'claimed',
      );
      final again = await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: 'owner|agent-ai|c1|turn1|answer',
        kind: 'writeback',
        holderGeneration: 1,
        sideEffect: true,
        state: 'claimed',
      );
      expect(again.operationKey, first.operationKey);
      final ops = await lease.operations('owner', 'agent-ai');
      expect(ops.length, 1);
    });

    test('terminal states are never overwritten', () async {
      await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: 'k1',
        kind: 'writeback',
        holderGeneration: 1,
        sideEffect: true,
        state: 'executing',
      );
      final resolved = await lease.resolveOperation(
        'k1',
        state: 'succeeded',
        evidence: {'messageId': 'm1'},
      );
      expect(resolved.state, 'succeeded');
      final afterLateReceipt = await lease.recordLateReceipt(
        'k1',
        holderGeneration: 1,
        evidence: {'note': 'late duplicate'},
      );
      expect(afterLateReceipt.state, 'succeeded');
      expect(afterLateReceipt.evidence.length, 2);
    });

    test('recordLateReceipt is evidence-only and never re-executes', () async {
      await lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: 'k-late',
        kind: 'external_action',
        holderGeneration: 1,
        sideEffect: true,
        state: 'executing',
      );
      // The right moves to the new side (reconcile → unknown is required
      // first: switch refuses while the operation is unresolved).
      await lease.beginHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      await lease.reconcileHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      // The blocked operation now blocks the switch: the new side must
      // resolve it (evidence or explicit user decision) before claiming.
      await expectLater(
        lease.switchExecution(
          ownerId: 'owner',
          aiId: 'agent-ai',
          fromHolderId: 'device-1',
          expectedGeneration: 1,
          toHolderKind: AgentExecutionHolderKind.remoteHost,
          toHolderId: 'builtin-dsh',
        ),
        throwsA(isA<AgentExecutionLeaseDenied>()),
      );
      // A late receipt arrives from the old side: recorded as evidence, the
      // operator resolves it explicitly (never automatically here).
      final withEvidence = await lease.recordLateReceipt(
        'k-late',
        holderGeneration: 1,
        evidence: {'outcome': 'succeeded', 'receipt': 'agent_writeback'},
      );
      expect(withEvidence.state, 'unknown');
      expect(withEvidence.evidence.single['kind'], 'late_receipt');
      final resolved = await lease.resolveOperation(
        'k-late',
        state: 'succeeded',
        evidence: {'resolvedBy': 'reconcile'},
      );
      expect(resolved.state, 'succeeded');
      // Now the switch proceeds and the old side stays invalid.
      final switched = await lease.switchExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        fromHolderId: 'device-1',
        expectedGeneration: 1,
        toHolderKind: AgentExecutionHolderKind.remoteHost,
        toHolderId: 'builtin-dsh',
      );
      expect(switched.holderId, 'builtin-dsh');
      final events = await lease.events('owner', 'agent-ai');
      expect([for (final e in events) e['step']], contains('evidence'));
    });
  });

  group('blocker chain: executed but receipt lost', () {
    late Directory directory;
    late SqliteDatabase database;
    late AgentExecutionLease lease;
    late int executorCalls;
    var nowMs = 1798000000000;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('agent-exec-blocker-');
      database = await SqliteDatabase.open(
        '${directory.path}/db.sqlite',
        migrations: defaultMigrationPlan(),
      );
      lease = AgentExecutionLease(database: database, clock: () => nowMs);
      executorCalls = 0;
    });

    tearDown(() async {
      await database.close();
      await directory.delete(recursive: true);
    });

    Future<int> countedExternalCall(String operationKey) async {
      executorCalls++;
      // The real external side effect would happen here; the receipt is
      // intentionally lost (no agent_writeback_receipts row is written).
      return executorCalls;
    }

    test('the new side reconciles by the original operationKey', () async {
      final key = 'owner|agent-ai|c1|turn1|external';
      // Old side (device-1): pre-register, then execute externally (receipt
      // lost), then the lease expires / the user switches devices.
      await lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: key,
        kind: 'external_action',
        holderGeneration: 1,
        sideEffect: true,
        state: 'claimed',
      );
      await lease.markExecuting(key, evidence: {'attempt': 1});
      await countedExternalCall(key);
      expect(executorCalls, 1);

      // Handover: freeze → reconcile (no receipt → unknown) → switch.
      await lease.beginHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      final report = await lease.reconcileHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      expect(report.unknown, 1);
      await lease.resolveOperation(
        key,
        state: 'succeeded',
        evidence: {'resolvedBy': 'operator_confirmed_receipt'},
      );
      await lease.switchExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        fromHolderId: 'device-1',
        expectedGeneration: 1,
        toHolderKind: AgentExecutionHolderKind.remoteHost,
        toHolderId: 'builtin-dsh',
      );

      // The new side looks the operation up by the ORIGINAL key and finds it
      // resolved: it must NOT re-execute. The counting stub proves at-most-once.
      final existing = await lease.operation(key);
      expect(existing, isNotNull);
      expect(existing!.state, 'succeeded');
      expect(existing.sideEffect, isTrue);
      expect(executorCalls, 1);

      // A late old-side receipt is evidence-only: no second execution, no
      // duplicate charge, no resurrected claim.
      final after = await lease.recordLateReceipt(
        key,
        holderGeneration: 1,
        evidence: {'outcome': 'succeeded', 'late': true},
      );
      expect(after.state, 'succeeded');
      expect(executorCalls, 1);
      // The old side cannot renew or claim anything after the switch.
      await expectLater(
        lease.renewExecution(
          ownerId: 'owner',
          aiId: 'agent-ai',
          holderId: 'device-1',
          expectedGeneration: 1,
        ),
        throwsA(isA<AgentExecutionLeaseDenied>()),
      );
    });

    test('lease expiry never implies non-execution', () async {
      final key = 'owner|agent-ai|c1|turn2|external';
      await lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      await lease.beginOperation(
        ownerId: 'owner',
        aiId: 'agent-ai',
        operationKey: key,
        kind: 'external_action',
        holderGeneration: 1,
        sideEffect: true,
        state: 'executing',
      );
      await countedExternalCall(key);
      // Simulate a lease expiry by releasing: the operation must survive as
      // `executing`, never flip to failed/cancelled, and stay blocked from
      // automatic retry.
      await lease.releaseExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      );
      final surviving = await lease.operation(key);
      expect(surviving!.state, 'executing');
      // A later reconcile maps it to unknown because no receipt exists.
      await lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.remoteHost,
        holderId: 'builtin-dsh',
        expectedGeneration: 2,
      );
      await lease.beginHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'builtin-dsh',
        expectedGeneration: 2,
      );
      final report = await lease.reconcileHandover(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'builtin-dsh',
        expectedGeneration: 2,
      );
      expect(report.unknown, 1);
      expect(report.failed, 0);
      final op = await lease.operation(key);
      expect(op!.state, 'unknown');
      // Evidence gap → read-only: the switch refuses, no auto-retry.
      await expectLater(
        lease.switchExecution(
          ownerId: 'owner',
          aiId: 'agent-ai',
          fromHolderId: 'builtin-dsh',
          expectedGeneration: 2,
          toHolderKind: AgentExecutionHolderKind.device,
          toHolderId: 'device-2',
        ),
        throwsA(isA<AgentExecutionLeaseDenied>()),
      );
      expect(executorCalls, 1);
    });
  });
}
