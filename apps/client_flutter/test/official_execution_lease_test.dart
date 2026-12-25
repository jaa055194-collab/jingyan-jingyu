// R3/G7 PR2: client-side execution-lease fence + G5 handover gate integration.
//
// Pure Dart rules: an unprovisioned lease keeps pre-PR2 behaviour; a frozen /
// read-only / foreign-held / different-generation lease refuses in both
// directions (handover moved on, or restore from an older snapshot). The
// handover gate re-checks the server lease generation and never resumes a
// read-only lease; migrated checkpoints carry the recorded lease generation.

import 'package:client_flutter/features/official_agent/official_execution_lease.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

const String _account = 'acc-1';

OfficialExecutionLeaseSnapshot _snapshot({
  String ownerId = _account,
  String aiId = 'ai-1',
  OfficialExecutionHolderKind holderKind = OfficialExecutionHolderKind.device,
  String? holderId = 'device-1',
  int generation = 2,
  String state = OfficialExecutionLeaseStates.active,
  int updatedAtMs = 100,
}) => OfficialExecutionLeaseSnapshot(
  ownerId: ownerId,
  aiId: aiId,
  holderKind: holderKind,
  holderId: holderId,
  generation: generation,
  state: state,
  updatedAtMs: updatedAtMs,
);

OfficialRuntimeStatus _status() => OfficialRuntimeStatus(
  phase: OfficialRuntimePhase.running,
  desiredEnabled: true,
  account: _account,
  generation: 9,
  activeGeneration: 9,
  installedVersion: '1.0.0',
  baseUrl: null,
  launchToken: null,
  pageOpen: false,
  pageTarget: null,
  error: null,
  exitEvidence: null,
  stopTimedOut: false,
  installProgress: null,
  runningTasks: 0,
  pendingApprovals: 0,
  queuedTasks: 0,
  updatedAtMs: 1,
);

OfficialTaskCheckpoint _checkpoint({int? leaseGeneration = 2}) =>
    OfficialTaskCheckpoint(
      slotId: 'slot-1',
      accountId: _account,
      aiProfileId: 'ai-1',
      sessionId: 'sess-1',
      dueAtMs: 100,
      validUntilMs: 1000,
      revision: 2,
      state: OfficialTaskCheckpointStates.pending,
      pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
      requiresResumeConfirmation: true,
      attemptCount: 1,
      generation: 7,
      updatedAtMs: 50,
      executionLeaseGeneration: leaseGeneration,
    );

OfficialResumePermit _permit() => const OfficialResumePermit(
  accountId: _account,
  fromGeneration: 7,
  sessionId: 'sess-1',
  slotId: 'slot-1',
  revision: 2,
);

void main() {
  group('snapshot json', () {
    test('round-trips an active lease', () {
      final snapshot = _snapshot();
      final parsed = OfficialExecutionLeaseSnapshot.fromJson(
        snapshot.toJson(),
      );
      expect(parsed.ownerId, _account);
      expect(parsed.aiId, 'ai-1');
      expect(parsed.holderKind, OfficialExecutionHolderKind.device);
      expect(parsed.holderId, 'device-1');
      expect(parsed.generation, 2);
      expect(parsed.state, OfficialExecutionLeaseStates.active);
      expect(parsed.heldBy('device-1'), isTrue);
      expect(parsed.heldBy('device-2'), isFalse);
    });

    test('rejects malformed or unsafe snapshots', () {
      expect(
        () => OfficialExecutionLeaseSnapshot.fromJson('nope'),
        throwsFormatException,
      );
      expect(
        () => OfficialExecutionLeaseSnapshot.fromJson({
          ..._snapshot().toJson(),
          'generation': 0,
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialExecutionLeaseSnapshot.fromJson({
          ..._snapshot().toJson(),
          'state': 'unknown-state',
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialExecutionLeaseSnapshot.fromJson({
          ..._snapshot().toJson(),
          'holderKind': 'other',
        }),
        throwsFormatException,
      );
    });
  });

  group('execution lease gate', () {
    test('unprovisioned lease keeps the pre-PR2 behaviour', () {
      final decision = OfficialExecutionLeaseGate.evaluate(
        snapshot: null,
        holderId: 'device-1',
        recordedGeneration: 2,
      );
      expect(decision.allowed, isTrue);
    });

    test('active lease at the recorded generation is allowed', () {
      final decision = OfficialExecutionLeaseGate.evaluate(
        snapshot: _snapshot(),
        holderId: 'device-1',
        recordedGeneration: 2,
      );
      expect(decision.allowed, isTrue);
    });

    test('frozen and read-only leases refuse', () {
      for (final state in [
        OfficialExecutionLeaseStates.frozen,
        OfficialExecutionLeaseStates.handoverPending,
        OfficialExecutionLeaseStates.readOnly,
      ]) {
        final decision = OfficialExecutionLeaseGate.evaluate(
          snapshot: _snapshot(state: state),
          holderId: 'device-1',
          recordedGeneration: 2,
        );
        expect(
          decision.rejection,
          OfficialExecutionLeaseRejection.notActive,
          reason: state,
        );
      }
    });

    test('a foreign holder refuses', () {
      final decision = OfficialExecutionLeaseGate.evaluate(
        snapshot: _snapshot(
          holderKind: OfficialExecutionHolderKind.remoteHost,
          holderId: 'builtin-dsh',
        ),
        holderId: 'device-1',
        recordedGeneration: 2,
      );
      expect(
        decision.rejection,
        OfficialExecutionLeaseRejection.holderMismatch,
      );
    });

    test('a generation mismatch refuses in both directions', () {
      // After a handover the recorded claim (gen 2) is stale.
      final afterHandover = OfficialExecutionLeaseGate.evaluate(
        snapshot: _snapshot(generation: 3),
        holderId: 'device-1',
        recordedGeneration: 2,
      );
      expect(
        afterHandover.rejection,
        OfficialExecutionLeaseRejection.generationStale,
      );
      // Restored from an older snapshot: the recorded claim is not in that
      // history and must not resume.
      final afterRestore = OfficialExecutionLeaseGate.evaluate(
        snapshot: _snapshot(generation: 1),
        holderId: 'device-1',
        recordedGeneration: 2,
      );
      expect(
        afterRestore.rejection,
        OfficialExecutionLeaseRejection.generationStale,
      );
    });
  });

  group('handover gate execution-lease fence', () {
    test('grants when the server generation matches the recorded claim', () {
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: _permit(),
        checkpoint: _checkpoint(),
        status: _status(),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 500,
        currentSlotRevision: 2,
        serverExecutionLeaseGeneration: 2,
        serverExecutionLeaseState: OfficialExecutionLeaseStates.active,
      );
      expect(decision.granted, isTrue);
    });

    test('refuses a stale or restored generation', () {
      for (final serverGeneration in [1, 3]) {
        final decision = OfficialHandoverGate.evaluatePermit(
          permit: _permit(),
          checkpoint: _checkpoint(),
          status: _status(),
          signedInAccountId: _account,
          authorizationValid: true,
          nowMs: 500,
          currentSlotRevision: 2,
          serverExecutionLeaseGeneration: serverGeneration,
          serverExecutionLeaseState: OfficialExecutionLeaseStates.active,
        );
        expect(decision.granted, isFalse);
        expect(
          decision.rejection,
          OfficialHandoverRejection.executionLeaseStale,
          reason: 'server=$serverGeneration',
        );
      }
    });

    test('refuses a read-only lease even when generations match', () {
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: _permit(),
        checkpoint: _checkpoint(),
        status: _status(),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 500,
        currentSlotRevision: 2,
        serverExecutionLeaseGeneration: 2,
        serverExecutionLeaseState: OfficialExecutionLeaseStates.readOnly,
      );
      expect(
        decision.rejection,
        OfficialHandoverRejection.executionLeaseStale,
      );
    });

    test('an unprovisioned lease (null) keeps the pre-PR2 grant', () {
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: _permit(),
        checkpoint: _checkpoint(leaseGeneration: null),
        status: _status(),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 500,
        currentSlotRevision: 2,
      );
      expect(decision.granted, isTrue);
    });
  });

  group('checkpoint carrying the recorded lease generation', () {
    test('json round-trips executionLeaseGeneration', () {
      final checkpoint = _checkpoint();
      final parsed = OfficialTaskCheckpoint.fromJson(checkpoint.toJson());
      expect(parsed.executionLeaseGeneration, 2);
    });

    test('import keeps the recorded lease generation', () {
      final report = officialPrepareTaskCheckpointsForImport(
        source: [_checkpoint()],
        sourceAccountId: _account,
        targetAccountId: 'acc-2',
        nowMs: 500,
      );
      expect(report.pending, 1);
      final imported = report.checkpoints.single;
      expect(imported.accountId, 'acc-2');
      expect(imported.requiresResumeConfirmation, isTrue);
      expect(imported.pendingReason, OfficialTaskCheckpointPendingReasons.executionUnknown);
      // The lease generation travels with the checkpoint so the handover gate
      // can fence a restore from an older snapshot after import.
      expect(imported.executionLeaseGeneration, 2);
      // Legacy bundles without the field stay valid and unprovisioned.
      expect(_checkpoint(leaseGeneration: null).toJson().containsKey('executionLeaseGeneration'), isFalse);
    });
  });
}
