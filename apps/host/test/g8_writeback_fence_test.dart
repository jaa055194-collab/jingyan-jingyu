/// R3/G8 — the shared execution-right fence used by OwnerDirectTurnsService and
/// DocumentDeliveryService still blocks a frozen/stale/mismatched lease before
/// any receipt, message or usage row is written.
library;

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
    directory = await Directory.systemTemp.createTemp('g8-writeback-fence-');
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

  test('active holder passes; frozen, wrong holder and revoked leases refuse', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'profile',
      holderKind: AgentExecutionHolderKind.remoteHost,
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    // The active holder is allowed (this is the pre-commit fence call used by
    // both writeback and D2 delivery).
    await database.transaction(
      (tx) => lease.assertWritebackAllowedInTx(tx, 'owner', 'profile', 'builtin-dsh'),
    );

    await lease.beginHandover(
      ownerId: 'owner',
      aiId: 'profile',
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    await expectLater(
      database.transaction(
        (tx) => lease.assertWritebackAllowedInTx(tx, 'owner', 'profile', 'builtin-dsh'),
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
    // A frozen lease writes nothing: no receipt/message/usage row is created by
    // the fence itself, and the caller is expected to roll back its transaction.
    expect(
      (await database.query('SELECT COUNT(*) AS n FROM agent_writeback_receipts')).single['n'],
      0,
    );

    await lease.reconcileHandover(
      ownerId: 'owner',
      aiId: 'profile',
      holderId: 'builtin-dsh',
      expectedGeneration: 1,
    );
    await lease.switchExecution(
      ownerId: 'owner',
      aiId: 'profile',
      fromHolderId: 'builtin-dsh',
      expectedGeneration: 1,
      toHolderKind: AgentExecutionHolderKind.device,
      toHolderId: 'new-device',
    );
    await expectLater(
      database.transaction(
        (tx) => lease.assertWritebackAllowedInTx(tx, 'owner', 'profile', 'builtin-dsh'),
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );

    await lease.revokeExecution(
      ownerId: 'owner',
      aiId: 'profile',
      expectedGeneration: 2,
    );
    await expectLater(
      database.transaction(
        (tx) => lease.assertWritebackAllowedInTx(tx, 'owner', 'profile', 'new-device'),
      ),
      throwsA(isA<AgentExecutionLeaseDenied>()),
    );
  });

  test('an unprovisioned lease keeps the pre-G7 behaviour', () async {
    await database.transaction(
      (tx) => lease.assertWritebackAllowedInTx(tx, 'owner', 'profile', 'builtin-dsh'),
    );
  });
}
