// R3/G7 PR1: migrated task checkpoints + G5 handover continuation rules.
//
// Pure Dart: checkpoints become PENDING with execution_unknown (no auto
// resume), expired stays expired, and a confirmed permit is only honoured for
// a NEW runtime generation that is proven RUNNING with account/auth/slot/
// revision/session re-checked.

import 'package:client_flutter/app/notifications/notification_center.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

const String _account = 'acc-1';

OfficialRuntimeStatus _status({
  OfficialRuntimePhase phase = OfficialRuntimePhase.running,
  bool desired = true,
  String? account = _account,
  int generation = 9,
  int? activeGeneration = 9,
}) => OfficialRuntimeStatus(
  phase: phase,
  desiredEnabled: desired,
  account: account,
  generation: generation,
  activeGeneration: activeGeneration,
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

OfficialRuntimeStatus _interruptedStatus() => _status(
  phase: OfficialRuntimePhase.interrupted,
  generation: 7,
  activeGeneration: null,
);

OfficialRuntimeStatus _closedAfterSaveStatus() => _status(
  phase: OfficialRuntimePhase.off,
  desired: false,
  generation: 7,
  activeGeneration: null,
);

OfficialTaskCheckpoint _checkpoint({
  String slotId = 'slot-1',
  String accountId = _account,
  String? sessionId = 'sess-1',
  String state = OfficialTaskCheckpointStates.pending,
  String? pendingReason = OfficialTaskCheckpointPendingReasons.executionUnknown,
  bool requiresResume = true,
  int revision = 2,
  int dueAtMs = 100,
  int validUntilMs = 1000,
  int? generation = 7,
}) => OfficialTaskCheckpoint(
  slotId: slotId,
  accountId: accountId,
  aiProfileId: 'ai-1',
  sessionId: sessionId,
  dueAtMs: dueAtMs,
  validUntilMs: validUntilMs,
  revision: revision,
  state: state,
  pendingReason: pendingReason,
  requiresResumeConfirmation: requiresResume,
  attemptCount: 1,
  generation: generation,
  updatedAtMs: 50,
);

OfficialResumePermit _permit({
  String account = _account,
  int fromGeneration = 7,
  String slotId = 'slot-1',
  String sessionId = 'sess-1',
  int revision = 2,
}) => OfficialResumePermit(
  accountId: account,
  fromGeneration: fromGeneration,
  sessionId: sessionId,
  slotId: slotId,
  revision: revision,
);

OfficialResumeReference _reference({
  String? sessionId = 'sess-1',
  String? slotId = 'slot-1',
  int revision = 2,
  int? generation = 7,
}) => OfficialResumeReference(
  sessionId: sessionId,
  slotId: slotId,
  revision: revision,
  authorizationValid: true,
  generation: generation,
);

class _FakeBridge implements OfficialTaskRecoveryBridge {
  final List<Map<String, Object?>> published = <Map<String, Object?>>[];

  @override
  Future<void> publishSnapshot({required Map<String, Object?> snapshot}) async {
    published.add(snapshot);
  }

  @override
  Future<AgentRecoveryPlan> plan({
    required String? phase,
    required bool authorizationValid,
  }) async => const AgentRecoveryPlan();

  @override
  Future<bool> showTaskNotification(AgentTaskNotice notice) async => true;

  @override
  Future<void> cancelTaskNotification(String rowKey) async {}

  @override
  Future<OfficialResumeReference?> savedResumeReference() async => null;

  @override
  Future<Map<String, Object?>?> confirmSlotResume({
    required String slotId,
    required String sessionId,
    required String? phase,
    required bool authorizationValid,
    required int expectedRevision,
  }) async => null;

  @override
  Future<void> cancelSlotResume(String slotId) async {}

  @override
  Future<void> openOfficialUi() async {}

  @override
  Future<void> setCompensationEnabled(bool enabled) async {}
}

void main() {
  group('OfficialTaskCheckpoint', () {
    test('JSON round trip carries no execution lease or resume confirmation', () {
      final checkpoint = _checkpoint(
        state: OfficialTaskCheckpointStates.claimed,
        pendingReason: null,
        requiresResume: false,
      );
      final json = checkpoint.toJson();
      final keys = json.keys.toSet();
      expect(
        keys.intersection(<String>{
          'claimedRevision',
          'claimedRuntimeGeneration',
          'leaseUntilMs',
          'resumeConfirmed',
          'executionLease',
        }),
        isEmpty,
      );
      expect(keys, contains('slotId'));
      expect(keys, contains('sessionId'));
      expect(keys, contains('revision'));
      expect(keys, contains('generation'));

      final decoded = OfficialTaskCheckpoint.fromJson(json);
      expect(decoded.slotId, 'slot-1');
      expect(decoded.sessionId, 'sess-1');
      expect(decoded.revision, 2);
      expect(decoded.state, 'claimed');
      expect(decoded.generation, 7);
      expect(decoded.attemptCount, 1);
    });

    test('invalid state, pending reason or ranges are refused', () {
      expect(
        () => OfficialTaskCheckpoint.fromJson(<String, Object?>{
          'slotId': 's',
          'accountId': _account,
          'dueAtMs': 0,
          'validUntilMs': 1,
          'revision': 1,
          'state': 'running',
          'requiresResumeConfirmation': false,
          'attemptCount': 0,
          'updatedAtMs': 0,
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => OfficialTaskCheckpoint.fromJson(<String, Object?>{
          'slotId': 's',
          'accountId': _account,
          'dueAtMs': 0,
          'validUntilMs': 1,
          'revision': 1,
          'state': 'pending',
          'pendingReason': 'made_up',
          'requiresResumeConfirmation': true,
          'attemptCount': 0,
          'updatedAtMs': 0,
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => OfficialTaskCheckpoint.fromJson(<String, Object?>{
          'slotId': '',
          'accountId': _account,
          'dueAtMs': 0,
          'validUntilMs': 1,
          'revision': 1,
          'state': 'pending',
          'requiresResumeConfirmation': true,
          'attemptCount': 0,
          'updatedAtMs': 0,
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('officialPrepareTaskCheckpointsForImport', () {
    test('all non-terminal rows become PENDING execution_unknown, no auto-resume', () {
      final source = <OfficialTaskCheckpoint>[
        _checkpoint(slotId: 'scheduled', state: OfficialTaskCheckpointStates.scheduled, pendingReason: null, requiresResume: false),
        _checkpoint(slotId: 'claimed', state: OfficialTaskCheckpointStates.claimed, pendingReason: null, requiresResume: false),
        _checkpoint(slotId: 'dispatched', state: OfficialTaskCheckpointStates.dispatched, pendingReason: null, requiresResume: false),
        _checkpoint(slotId: 'pending', pendingReason: OfficialTaskCheckpointPendingReasons.dshClosed),
        _checkpoint(slotId: 'cancelled', state: OfficialTaskCheckpointStates.cancelled, pendingReason: null, requiresResume: false),
        _checkpoint(slotId: 'already-expired', state: OfficialTaskCheckpointStates.expired, pendingReason: null, requiresResume: false),
        _checkpoint(slotId: 'window-past', validUntilMs: 500),
      ];
      final prepared = officialPrepareTaskCheckpointsForImport(
        source: source,
        sourceAccountId: _account,
        targetAccountId: 'account-2',
        nowMs: 600,
      );
      expect(prepared.pending, 4);
      expect(prepared.cancelled, 1);
      expect(prepared.expired, 2);
      final bySlot = <String, OfficialTaskCheckpoint>{
        for (final checkpoint in prepared.checkpoints) checkpoint.slotId: checkpoint,
      };
      for (final slot in <String>['scheduled', 'claimed', 'dispatched', 'pending']) {
        final checkpoint = bySlot[slot]!;
        expect(checkpoint.state, OfficialTaskCheckpointStates.pending, reason: slot);
        expect(
          checkpoint.pendingReason,
          OfficialTaskCheckpointPendingReasons.executionUnknown,
          reason: slot,
        );
        expect(checkpoint.requiresResumeConfirmation, isTrue, reason: slot);
        expect(checkpoint.accountId, 'account-2');
        expect(checkpoint.revision, 2);
        expect(checkpoint.sessionId, 'sess-1');
      }
      // 已过期的窗口保持 expired，绝不重新变成可续跑 pending。
      expect(bySlot['window-past']!.state, OfficialTaskCheckpointStates.expired);
      expect(bySlot['window-past']!.requiresResumeConfirmation, isFalse);
      expect(bySlot['already-expired']!.state, OfficialTaskCheckpointStates.expired);
      expect(bySlot['already-expired']!.requiresResumeConfirmation, isFalse);
      expect(bySlot['cancelled']!.state, OfficialTaskCheckpointStates.cancelled);
      expect(bySlot['cancelled']!.requiresResumeConfirmation, isFalse);
    });

    test('expired windows stay expired, other accounts are dropped, existing slots are skipped', () {
      final prepared = officialPrepareTaskCheckpointsForImport(
        source: <OfficialTaskCheckpoint>[
          _checkpoint(slotId: 'old', validUntilMs: 600),
          _checkpoint(slotId: 'existing'),
          _checkpoint(slotId: 'other-account', accountId: 'acc-2'),
          _checkpoint(slotId: 'ok'),
        ],
        sourceAccountId: _account,
        targetAccountId: 'account-2',
        nowMs: 600,
        existingSlotIds: const <String>{'existing'},
      );
      expect(prepared.expired, 1);
      expect(prepared.skippedExisting, 1);
      expect(prepared.droppedOtherAccount, 1);
      expect(prepared.pending, 1);
      // 过期项保留为 expired，只有仍有效的 ok 变成 pending；其他账号与已存在槽位不进入结果。
      expect(prepared.checkpoints, hasLength(2));
      expect(
        prepared.checkpoints
            .where((c) => c.state == OfficialTaskCheckpointStates.pending)
            .single
            .slotId,
        'ok',
      );
      expect(prepared.checkpoints.any((c) => c.slotId == 'old'), isTrue);
      expect(
        prepared.checkpoints.firstWhere((c) => c.slotId == 'old').state,
        'expired',
      );
    });
  });

  group('OfficialHandoverGate.resumableReference', () {
    test('offers only a pending, not-expired checkpoint of the same account', () {
      final ref = OfficialHandoverGate.resumableReference(
        checkpoints: <OfficialTaskCheckpoint>[
          _checkpoint(slotId: 'expired', validUntilMs: 500),
          _checkpoint(slotId: 'other', accountId: 'acc-2'),
          _checkpoint(slotId: 'done', state: OfficialTaskCheckpointStates.cancelled, requiresResume: false, pendingReason: null),
          _checkpoint(slotId: 'slot-1', dueAtMs: 200),
          _checkpoint(slotId: 'slot-0', dueAtMs: 100),
        ],
        signedInAccountId: _account,
        nowMs: 600,
        authorizationValid: true,
      );
      expect(ref, isNotNull);
      expect(ref!.slotId, 'slot-0');
      expect(ref.sessionId, 'sess-1');
      expect(ref.revision, 2);
      expect(ref.generation, 7);
      expect(ref.authorizationValid, isTrue);
    });

    test('no offer without an account or when every checkpoint is expired', () {
      expect(
        OfficialHandoverGate.resumableReference(
          checkpoints: <OfficialTaskCheckpoint>[_checkpoint()],
          signedInAccountId: null,
          nowMs: 600,
          authorizationValid: true,
        ),
        isNull,
      );
      expect(
        OfficialHandoverGate.resumableReference(
          checkpoints: <OfficialTaskCheckpoint>[_checkpoint(validUntilMs: 600)],
          signedInAccountId: _account,
          nowMs: 600,
          authorizationValid: true,
        ),
        isNull,
      );
    });

    test('an invalid authorization is surfaced, never bypassed', () {
      final ref = OfficialHandoverGate.resumableReference(
        checkpoints: <OfficialTaskCheckpoint>[_checkpoint()],
        signedInAccountId: _account,
        nowMs: 600,
        authorizationValid: false,
      );
      expect(ref, isNotNull);
      expect(ref!.authorizationValid, isFalse);
      expect(
        OfficialHandoverGate.evaluatePermit(
          permit: _permit(),
          checkpoint: _checkpoint(),
          status: _status(),
          signedInAccountId: _account,
          authorizationValid: false,
          nowMs: 600,
          currentSlotRevision: 2,
        ).rejection,
        OfficialHandoverRejection.authorizationInvalid,
      );
    });
  });

  group('OfficialHandoverGate.evaluatePermit', () {
    OfficialHandoverRejection? reject({
      OfficialResumePermit? permit,
      OfficialTaskCheckpoint? checkpoint,
      OfficialRuntimeStatus? status,
      String? signedInAccountId = _account,
      bool authorizationValid = true,
      int nowMs = 600,
      int? currentSlotRevision = 2,
    }) => OfficialHandoverGate.evaluatePermit(
      permit: permit ?? _permit(),
      checkpoint: checkpoint ?? _checkpoint(),
      status: status ?? _status(),
      signedInAccountId: signedInAccountId,
      authorizationValid: authorizationValid,
      nowMs: nowMs,
      currentSlotRevision: currentSlotRevision,
    ).rejection;

    test('granted only when a NEW generation is RUNNING and everything matches', () {
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: _permit(),
        checkpoint: _checkpoint(),
        status: _status(activeGeneration: 9),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 600,
        currentSlotRevision: 2,
      );
      expect(decision.granted, isTrue);
      expect(decision.rejection, isNull);
    });

    test('no permit (no explicit user confirmation) is always rejected', () {
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: null,
        checkpoint: _checkpoint(),
        status: _status(),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 600,
        currentSlotRevision: 2,
      );
      expect(decision.rejection, OfficialHandoverRejection.noPermit);
      expect(decision.granted, isFalse);
    });

    test('a non-pending or confirmation-free checkpoint is rejected', () {
      OfficialHandoverRejection? rejectCheckpoint(
        OfficialTaskCheckpoint? checkpoint,
      ) => OfficialHandoverGate.evaluatePermit(
        permit: _permit(),
        checkpoint: checkpoint,
        status: _status(),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 600,
        currentSlotRevision: 2,
      ).rejection;
      expect(
        rejectCheckpoint(
          _checkpoint(state: OfficialTaskCheckpointStates.cancelled),
        ),
        OfficialHandoverRejection.notPending,
      );
      expect(
        rejectCheckpoint(_checkpoint(requiresResume: false)),
        OfficialHandoverRejection.notPending,
      );
      expect(rejectCheckpoint(null), OfficialHandoverRejection.notPending);
    });

    test('account switch/logout, revoked auth and expired window are rejected', () {
      expect(reject(signedInAccountId: null), OfficialHandoverRejection.accountChanged);
      expect(reject(signedInAccountId: 'acc-2'), OfficialHandoverRejection.accountChanged);
      expect(
        reject(checkpoint: _checkpoint(accountId: 'acc-2')),
        OfficialHandoverRejection.accountChanged,
      );
      expect(reject(authorizationValid: false), OfficialHandoverRejection.authorizationInvalid);
      expect(
        reject(checkpoint: _checkpoint(validUntilMs: 600), nowMs: 600),
        OfficialHandoverRejection.expired,
      );
    });

    test('slot/revision/session must still match the real slot; a missing slot never passes', () {
      expect(reject(currentSlotRevision: null), OfficialHandoverRejection.slotMismatch);
      expect(
        reject(checkpoint: _checkpoint(slotId: 'slot-2')),
        OfficialHandoverRejection.slotMismatch,
      );
      // Permit names another revision than the checkpoint.
      expect(reject(permit: _permit(revision: 3)), OfficialHandoverRejection.revisionChanged);
      // Real slot was rescheduled (revision changed).
      expect(reject(currentSlotRevision: 3), OfficialHandoverRejection.revisionChanged);
      // Session changed under the same slot.
      expect(reject(permit: _permit(sessionId: 'sess-2')), OfficialHandoverRejection.sessionMismatch);
    });

    test('closed, interrupted, not-desired or not-running status never resumes', () {
      expect(
        reject(status: _status(phase: OfficialRuntimePhase.off, desired: false, activeGeneration: null)),
        OfficialHandoverRejection.runtimeNotRunning,
      );
      expect(
        reject(status: _status(phase: OfficialRuntimePhase.interrupted)),
        OfficialHandoverRejection.runtimeNotRunning,
      );
      expect(
        reject(status: _status(phase: OfficialRuntimePhase.running, desired: false)),
        OfficialHandoverRejection.runtimeNotRunning,
      );
      expect(
        reject(status: _status(phase: OfficialRuntimePhase.running, activeGeneration: null)),
        OfficialHandoverRejection.runtimeNotRunning,
      );
      expect(
        reject(status: _status(account: 'acc-2')),
        OfficialHandoverRejection.runtimeNotRunning,
      );
    });

    test('waiting for a NEW generation: the same active generation is not enough', () {
      expect(
        reject(status: _status(activeGeneration: 7)),
        OfficialHandoverRejection.generationNotAdvanced,
      );
      expect(
        reject(status: _status(activeGeneration: 8)),
        isNull,
      );
    });
  });

  group('logout / revoke / delete invalidates resume permits', () {
    test('OfficialResumeGate.invalidate() consumes the offer so it can never come back', () {
      final gate = OfficialResumeGate();
      gate.sync(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        reference: _reference(),
      );
      expect(gate.offer, isNotNull);
      expect(gate.present(), isTrue);
      gate.invalidate();
      expect(gate.offer, isNull);
      expect(gate.presented, isFalse);
      // The same interrupted generation is not offered again.
      gate.sync(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        reference: _reference(),
      );
      expect(gate.offer, isNull);
      expect(
        gate.confirmResume(
          signedInAccountId: _account,
          status: _interruptedStatus(),
          sessionId: 'sess-1',
        ).rejection,
        OfficialResumeRejection.noOffer,
      );
    });

    test('double confirmation then a new running generation yields a grantable handover', () async {
      final gate = OfficialResumeGate();
      gate.sync(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        reference: _reference(),
      );
      expect(gate.offer, isNotNull);
      expect(gate.present(), isTrue);
      final result = gate.confirmResume(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        sessionId: 'sess-1',
      );
      expect(result.granted, isTrue);
      final permit = result.permit!;
      expect(permit.accountId, _account);
      expect(permit.slotId, 'slot-1');
      expect(permit.revision, 2);
      expect(permit.fromGeneration, 7);

      // Still the old generation / not running: refused.
      expect(
        OfficialHandoverGate.evaluatePermit(
          permit: permit,
          checkpoint: _checkpoint(),
          status: _closedAfterSaveStatus(),
          signedInAccountId: _account,
          authorizationValid: true,
          nowMs: 600,
          currentSlotRevision: 2,
        ).granted,
        isFalse,
      );
      // New running generation: granted exactly once.
      final decision = OfficialHandoverGate.evaluatePermit(
        permit: permit,
        checkpoint: _checkpoint(),
        status: _status(activeGeneration: 9),
        signedInAccountId: _account,
        authorizationValid: true,
        nowMs: 600,
        currentSlotRevision: 2,
      );
      expect(decision.granted, isTrue);
    });

    test('a normal close keeps the offer (only invalidate consumes it)', () {
      final gate = OfficialResumeGate();
      gate.sync(
        signedInAccountId: _account,
        status: _closedAfterSaveStatus(),
        reference: _reference(),
      );
      expect(gate.offer, isNotNull);
      expect(gate.present(), isTrue);
      // Re-open after a normal close still offers the same resume.
      gate.sync(
        signedInAccountId: _account,
        status: _closedAfterSaveStatus(),
        reference: _reference(),
      );
      expect(gate.offer, isNotNull);
      expect(gate.presented, isTrue);
    });

    test('coordinator.invalidateIdentity drops a granted permit and withdraws rows', () async {
      final bridge = _FakeBridge();
      final center = NotificationIntentCenter(agentNotificationsEnabled: true);
      final coordinator = OfficialTaskRecoveryCoordinator(
        bridge: bridge,
        center: center,
        signedInAccountId: () => _account,
        appForeground: () => false,
        notificationAllowed: () => true,
        authorizationValid: () => true,
      );
      final gate = coordinator.gate;
      gate.sync(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        reference: _reference(),
      );
      gate.present();
      final permit = gate
          .confirmResume(
            signedInAccountId: _account,
            status: _interruptedStatus(),
            sessionId: 'sess-1',
          )
          .permit!;
      coordinator.recordResumePermit(permit);
      expect(coordinator.pendingResumePermit, isNotNull);

      await coordinator.invalidateIdentity();

      expect(coordinator.pendingResumePermit, isNull);
      expect(coordinator.gate.offer, isNull);
      // The same interrupted generation is not offered again after invalidation.
      coordinator.gate.sync(
        signedInAccountId: _account,
        status: _interruptedStatus(),
        reference: _reference(),
      );
      expect(coordinator.gate.offer, isNull);
    });
  });
}
