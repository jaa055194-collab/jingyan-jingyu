// R3/G7 PR2 — execution-right lease: atomic handover, claim fencing and the
// E2 evidence mirror, on a real SQLite file database.
//
// 口径（GPT大人批准）：
// * 双端同时抢占只有一个成功（CAS：holder + generation 条件更新）；
// * freeze → reconcile → switch 顺序强制；旧租约失效与新租约生效同一事务；
// * release / revoke 推进代次，旧端 (holder, generation) 全部失效；
// * 未配置租约的 (owner, ai) 与 PR2 之前行为一致（选择加入）；
// * 跨账号 / 跨 AI 隔离：一个键上的交接不影响另一个键；
// * 撤销/交接写进 evidence_outbox（1333 表存在时），供恢复核对。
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
    directory = await Directory.systemTemp.createTemp('agent-exec-lease-');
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

  /// A second independent connection to the same file (the "other end").
  SqliteDatabase? otherEndDatabase;

  Future<AgentExecutionLease> otherEnd() async {
    final db = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: const [],
    );
    otherEndDatabase = db;
    return AgentExecutionLease(database: db, clock: () => nowMs);
  }

  test('unprovisioned lease keeps the pre-PR2 behaviour', () async {
    await lease.assertExecutable('owner', 'agent-ai', 'builtin-dsh');
    final row = await lease.read('owner', 'agent-ai');
    expect(row, isNull);
  });

  test('claim creates the lease at generation 1 and is idempotent', () async {
    final first = await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    expect(first.generation, 1);
    expect(first.state, AgentExecutionLeaseState.active);
    expect(first.holderId, 'device-1');

    final again = await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    expect(again.generation, 1);
  });

  test('claim refuses a stale generation and a foreign holder', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    await expectLater(
      lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-2',
        expectedGeneration: 1,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    await expectLater(
      lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-1',
        expectedGeneration: 2,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    final row = await lease.read('owner', 'agent-ai');
    expect(row!.holderId, 'device-1');
    expect(row.generation, 1);
  });

  test('two ends racing one claim produce exactly one winner', () async {
    // No lease yet: two connections race the generation-1 claim. SQLite's
    // write lock serializes the two transactions; exactly one claim wins and
    // the other sees a conflict on the existing row.
    final a = await otherEnd();
    try {
      final results = await Future.wait([
        a
            .claimExecution(
              ownerId: 'owner',
              aiId: 'agent-ai',
              holderKind: AgentExecutionHolderKind.device,
              holderId: 'device-a',
              expectedGeneration: 1,
            )
            .then((_) => 'a', onError: (Object _) => 'a-lost'),
        lease
            .claimExecution(
              ownerId: 'owner',
              aiId: 'agent-ai',
              holderKind: AgentExecutionHolderKind.device,
              holderId: 'device-b',
              expectedGeneration: 1,
            )
            .then((_) => 'b', onError: (Object _) => 'b-lost'),
      ]);
      final winners = results.where((r) => r != 'a-lost' && r != 'b-lost');
      expect(winners.length, 1);
      final row = await lease.read('owner', 'agent-ai');
      expect(row!.generation, 1);
    } finally {
      await otherEndDatabase!.close();
    }
  });

  test('handover: freeze → reconcile → atomic switch; out-of-order refuses', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    // switch before freeze is refused.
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
    await lease.beginHandover(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    // After freeze, claims and renewals refuse.
    await expectLater(
      lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-2',
        expectedGeneration: 1,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    await expectLater(
      lease.renewExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    // Reconcile while frozen (no operations) then switch atomically.
    await lease.reconcileHandover(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    final switched = await lease.switchExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      fromHolderId: 'device-1',
      expectedGeneration: 1,
      toHolderKind: AgentExecutionHolderKind.remoteHost,
      toHolderId: 'builtin-dsh',
    );
    expect(switched.generation, 2);
    expect(switched.holderId, 'builtin-dsh');
    expect(switched.state, AgentExecutionLeaseState.active);

    // The old side's generation is stale everywhere now.
    await expectLater(
      lease.renewExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    await expectLater(
      lease.assertExecutable('owner', 'agent-ai', 'device-1'),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    await lease.assertExecutable('owner', 'agent-ai', 'builtin-dsh');
  });

  test('switch refuses while an unresolved side-effecting operation remains', () async {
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
      operationKey: 'owner|agent-ai|c1|turn1|answer',
      kind: 'writeback',
      holderGeneration: 1,
      sideEffect: true,
      state: 'executing',
    );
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
    await expectLater(
      lease.switchExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        fromHolderId: 'device-1',
        expectedGeneration: 1,
        toHolderKind: AgentExecutionHolderKind.remoteHost,
        toHolderId: 'builtin-dsh',
      ),
      throwsA(
        isA<AgentExecutionLeaseDenied>().having(
          (e) => e.code,
          'code',
          AgentExecutionLeaseDeniedCode.reconcileRequired,
        ),
      ),
    );
    // Nothing changed.
    final row = await lease.read('owner', 'agent-ai');
    expect(row!.state, AgentExecutionLeaseState.frozen);
    expect(row.generation, 1);
  });

  test('a receipt-backed operation reconciles to succeeded', () async {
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
      operationKey: 'owner|agent-ai|c1|turn1|answer',
      kind: 'writeback',
      holderGeneration: 1,
      sideEffect: true,
      state: 'executing',
    );
    // The authoritative receipt (G4b) exists → reconcile resolves succeeded.
    await database.execute(
      '''
INSERT INTO agent_writeback_receipts(
  operation_key, owner_id, ai_id, conversation_id, part, turn_key,
  stable_source_id, session_id, session_generation, auth_generation,
  digest, message_id, message_seq, created_at
) VALUES ('owner|agent-ai|c1|turn1|answer','owner','agent-ai','c1','answer',
  'turn1','src','s1',1,0,'digest','m1',1,'2026-12-25T00:00:00.000Z')
''',
    );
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
    expect(report.succeeded, 1);
    expect(report.unknown, 0);
  });

  test('release advances the generation and frees the right', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    final released = await lease.releaseExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    expect(released.generation, 2);
    expect(released.holderKind, AgentExecutionHolderKind.none);
    expect(released.holderId, isNull);
    // Old side can no longer renew; the free lease accepts a fresh claim at
    // the advanced generation.
    await expectLater(
      lease.renewExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderId: 'device-1',
        expectedGeneration: 1,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    final reclaimed = await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.remoteHost,
      holderId: 'builtin-dsh',
      expectedGeneration: 2,
    );
    expect(reclaimed.holderId, 'builtin-dsh');
  });

  test('revoke makes the lease read-only for everyone', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    final revoked = await lease.revokeExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      expectedGeneration: 1,
    );
    expect(revoked.state, AgentExecutionLeaseState.readOnly);
    expect(revoked.generation, 2);
    await expectLater(
      lease.assertExecutable('owner', 'agent-ai', 'device-1'),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    await expectLater(
      lease.claimExecution(
        ownerId: 'owner',
        aiId: 'agent-ai',
        holderKind: AgentExecutionHolderKind.device,
        holderId: 'device-1',
        expectedGeneration: 2,
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
  });

  test('cross-account and cross-AI isolation', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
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
    await lease.switchExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      fromHolderId: 'device-1',
      expectedGeneration: 1,
      toHolderKind: AgentExecutionHolderKind.remoteHost,
      toHolderId: 'builtin-dsh',
    );
    // A different AI on the same owner is untouched.
    await lease.assertExecutable('owner', 'other-ai', 'device-1');
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'other-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    // Another owner's same AI id is untouched.
    await lease.assertExecutable('owner-2', 'agent-ai', 'device-1');
    // The owner/AI scoping of the ledger follows the same rule.
    final ops = await lease.operations('owner', 'other-ai');
    expect(ops, isEmpty);
  });

  test('handover events record the full ordered sequence', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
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
    await lease.switchExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      fromHolderId: 'device-1',
      expectedGeneration: 1,
      toHolderKind: AgentExecutionHolderKind.remoteHost,
      toHolderId: 'builtin-dsh',
    );
    final events = await lease.events('owner', 'agent-ai');
    final steps = [for (final event in events) event['step']];
    expect(steps, ['claim', 'freeze', 'reconcile', 'switch']);
    final switchEvent = events.last;
    expect(switchEvent['fromGeneration'], 1);
    expect(switchEvent['toGeneration'], 2);
    expect((switchEvent['detail'] as Map)['toHolderId'], 'builtin-dsh');
  });

  test('evidence mirror records generation advances', () async {
    // defaultMigrationPlan() already creates the E2 evidence_outbox (1333);
    // the lease service mirrors generation advances into it in the same
    // transaction as the lease change.
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    await lease.revokeExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      expectedGeneration: 1,
    );
    final rows = await database.query(
      "SELECT kind, payload_json FROM evidence_outbox WHERE kind = "
      "'agent_execution_lease' ORDER BY seq",
    );
    expect(rows.length, 2);
    final revoked = rows.last;
    final payload = revoked['payload_json']! as String;
    expect(payload, contains('"generation":2'));
    expect(payload, contains('"state":"read_only"'));
    // No holder identity or credential ever reaches the evidence payload.
    expect(payload, isNot(contains('device-1')));
  });
}
