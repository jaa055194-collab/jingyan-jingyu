// R3/G5 resume gate, N1 task-row planning and tap handling.
//
// Pure Dart + real NotificationIntentCenter: the native planner and native
// notification poster are faked at the bridge boundary, so these tests pin the
// product rules (double confirmation, closed never wakes, approval recalls the
// same run/session, account switch, negative revisions) without Android.
import 'package:client_flutter/app/notifications/notification_center.dart';
import 'package:client_flutter/app/notifications/notification_intent.dart';
import 'package:client_flutter/app/notifications/notification_tap.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

OfficialRuntimeStatus _status({
  OfficialRuntimePhase phase = OfficialRuntimePhase.interrupted,
  bool desired = true,
  String? account = 'acc-1',
  int generation = 7,
  int? activeGeneration,
  int runningTasks = 0,
  int pendingApprovals = 0,
  int queuedTasks = 0,
  List<OfficialPendingApprovalRef> pendingApprovalRefs =
      const <OfficialPendingApprovalRef>[],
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
  runningTasks: runningTasks,
  pendingApprovals: pendingApprovals,
  queuedTasks: queuedTasks,
  updatedAtMs: 1,
  pendingApprovalRefs: pendingApprovalRefs,
);

AgentTaskNotice _approvalNotice({int revision = 3}) => AgentTaskNotice(
  kind: AgentTaskNoticeKind.approval,
  rowKey: 'task:run:run-42',
  intentKey: 'task:acc-1:run:run-42',
  accountId: 'acc-1',
  revision: revision,
  title: 'Agent 任务待审批',
  body: '有 Agent 任务等待你的真实确认；点击回到同一任务，不会自动同意。',
  runId: 'run-42',
  sessionId: 'sess-9',
);

class _FakeBridge implements OfficialTaskRecoveryBridge {
  AgentRecoveryPlan nextPlan = const AgentRecoveryPlan();
  OfficialResumeReference? saved;
  final List<Map<String, Object?>> published = <Map<String, Object?>>[];
  final List<AgentTaskNotice> shown = <AgentTaskNotice>[];
  final List<String> cancelled = <String>[];
  bool openCalled = false;
  int planCalls = 0;
  bool refuseShow = false;
  final List<bool> planAuthorization = <bool>[];
  final List<Map<String, Object?>> confirmCalls = <Map<String, Object?>>[];
  final List<String> cancelledSlots = <String>[];
  final List<String> callOrder = <String>[];

  @override
  Future<void> publishSnapshot({
    required Map<String, Object?> snapshot,
  }) async {
    published.add(snapshot);
  }

  @override
  Future<AgentRecoveryPlan> plan({
    required String? phase,
    required bool authorizationValid,
  }) async {
    planCalls++;
    planAuthorization.add(authorizationValid);
    callOrder.add('plan');
    return nextPlan;
  }

  @override
  Future<Map<String, Object?>?> confirmSlotResume({
    required String slotId,
    required String sessionId,
    required String? phase,
    required bool authorizationValid,
    required int expectedRevision,
  }) async {
    confirmCalls.add(<String, Object?>{
      'slotId': slotId,
      'sessionId': sessionId,
      'phase': phase,
      'authorizationValid': authorizationValid,
      'expectedRevision': expectedRevision,
    });
    callOrder.add('confirm');
    return <String, Object?>{
      'slotId': slotId,
      'revision': expectedRevision,
      'runtimeGeneration': 8,
    };
  }

  @override
  Future<void> cancelSlotResume(String slotId) async {
    cancelledSlots.add(slotId);
  }

  @override
  Future<bool> showTaskNotification(AgentTaskNotice notice) async {
    if (refuseShow) return false;
    shown.add(notice);
    return true;
  }

  @override
  Future<void> cancelTaskNotification(String rowKey) async {
    cancelled.add(rowKey);
  }

  @override
  Future<OfficialResumeReference?> savedResumeReference() async => saved;

  @override
  Future<void> openOfficialUi() async {
    openCalled = true;
  }

  @override
  Future<void> setCompensationEnabled(bool enabled) async {}
}

class _Harness {
  _Harness({
    bool agentNotifications = true,
    this.account = 'acc-1',
    this.foreground = false,
    this.authorizationValid = true,
    this.approvals,
  }) : center = NotificationIntentCenter(
         agentNotificationsEnabled: agentNotifications,
       );

  final NotificationIntentCenter center;
  final _FakeBridge bridge = _FakeBridge();
  String? account;
  bool foreground;
  bool allowed = true;
  bool authorizationValid;
  final List<AgentApprovalReference> Function(OfficialRuntimeStatus status)?
  approvals;
  final List<OfficialResumeOffer?> offers = <OfficialResumeOffer?>[];

  late final OfficialTaskRecoveryCoordinator coordinator =
      OfficialTaskRecoveryCoordinator(
        bridge: bridge,
        center: center,
        signedInAccountId: () => account,
        appForeground: () => foreground,
        notificationAllowed: () => allowed,
        authorizationValid: () => authorizationValid,
        approvals: approvals,
        onOfferChanged: offers.add,
      );
}

OfficialResumeReference _reference({
  String? sessionId = 'sess-9',
  String? slotId = 'slot-1',
  int revision = 2,
  bool authorizationValid = true,
  int? generation = 7,
}) => OfficialResumeReference(
  sessionId: sessionId,
  slotId: slotId,
  revision: revision,
  authorizationValid: authorizationValid,
  generation: generation,
);

NotificationTapTarget _taskTap({
  String accountId = 'acc-1',
  String runId = 'run-42',
  String sessionId = 'sess-9',
}) => NotificationTapTarget(
  conversationId: '',
  accountId: accountId,
  channel: NotificationChannel.task,
  targetKind: 'task_run',
  runId: runId,
  sessionId: sessionId,
  rowKey: 'task:run:$runId',
  intentKey: 'task:acc-1:run:$runId',
  revision: 3,
);

void main() {
  group('OfficialResumeGate (double confirmation)', () {
    late OfficialResumeGate gate;

    setUp(() => gate = OfficialResumeGate());

    test('an interrupted runtime with a real original session offers resume', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      final offer = gate.offer!;
      expect(offer.accountId, 'acc-1');
      expect(offer.generation, 7);
      expect(offer.sessionId, 'sess-9');
      expect(offer.slotId, 'slot-1');
      expect(offer.resumable, isTrue);
      expect(gate.presented, isFalse);
    });

    test('no offer is created without a real session or slot', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(sessionId: null, slotId: null),
      );
      expect(gate.offer, isNull);
      gate.sync(signedInAccountId: 'acc-1', status: _status(), reference: null);
      expect(gate.offer, isNull);
    });

    test('running, failed and stopping states never offer a resume', () {
      for (final status in <OfficialRuntimeStatus>[
        _status(phase: OfficialRuntimePhase.running, activeGeneration: 7),
        _status(phase: OfficialRuntimePhase.failed),
        _status(phase: OfficialRuntimePhase.stopping),
        _status(phase: OfficialRuntimePhase.starting),
      ]) {
        gate.sync(
          signedInAccountId: 'acc-1',
          status: status,
          reference: _reference(),
        );
        expect(gate.offer, isNull, reason: status.phase.name);
      }
    });

    test('closed with saved progress offers a resume bound to the saved reference', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(phase: OfficialRuntimePhase.off, desired: false),
        reference: _reference(),
      );
      expect(gate.offer, isNotNull);
      expect(gate.offer!.sessionId, 'sess-9');
    });

    test('a notification tap alone never grants a permit', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      expect(gate.noteNotificationTap(), isTrue);
      expect(gate.notificationOpened, isTrue);
      expect(gate.presented, isFalse);

      final result = gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(),
      );
      expect(result.granted, isFalse);
      expect(result.rejection, OfficialResumeRejection.notPresented);
    });

    test('showing the prompt is not enough: the second explicit confirmation is required', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      expect(gate.confirmResume(signedInAccountId: 'acc-1', status: _status()).granted, isFalse);
      expect(gate.present(), isTrue);
      expect(gate.confirmResume(signedInAccountId: 'acc-1', status: _status()).granted, isFalse);

      final result = gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(),
        sessionId: 'sess-9',
      );
      expect(result.granted, isTrue);
      final permit = result.permit!;
      expect(permit.accountId, 'acc-1');
      expect(permit.fromGeneration, 7);
      expect(permit.sessionId, 'sess-9');
      expect(permit.slotId, 'slot-1');
      expect(permit.revision, 2);
      // Single use: a second confirmation has nothing left to confirm.
      expect(gate.confirmResume(signedInAccountId: 'acc-1', status: _status()).granted, isFalse);
      expect(gate.confirmResume(signedInAccountId: 'acc-1', status: _status()).rejection, OfficialResumeRejection.noOffer);
    });

    test('a different session than the original one is refused', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      gate.present();
      final result = gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(),
        sessionId: 'another-session',
      );
      expect(result.rejection, OfficialResumeRejection.sessionUnavailable);
    });

    test('invalid authorization is refused instead of resuming', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(authorizationValid: false),
      );
      expect(gate.offer, isNotNull);
      expect(gate.offer!.resumable, isFalse);
      gate.present();
      final result = gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(),
        sessionId: 'sess-9',
      );
      expect(result.granted, isFalse);
      expect(result.rejection, OfficialResumeRejection.authorizationInvalid);
    });

    test('a new runtime generation retires the offer and the presented state', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      gate.present();
      // Reopened as generation 8: the old generation-7 reference is stale.
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(
          phase: OfficialRuntimePhase.running,
          generation: 8,
          activeGeneration: 8,
        ),
        reference: _reference(),
      );
      expect(gate.offer, isNull);
      expect(gate.presented, isFalse);
      final result = gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(),
      );
      expect(result.granted, isFalse);
    });

    test('an account switch retires the offer and confirmation', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      gate.present();
      gate.sync(
        signedInAccountId: 'acc-2',
        status: _status(),
        reference: _reference(),
      );
      expect(gate.offer, isNull);
      expect(gate.confirmResume(signedInAccountId: 'acc-2', status: _status()).granted, isFalse);
    });

    test('declining keeps the same interrupted generation quiet but a later generation may ask again', () {
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      expect(gate.decline(), isTrue);
      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(),
        reference: _reference(),
      );
      expect(gate.offer, isNull);

      gate.sync(
        signedInAccountId: 'acc-1',
        status: _status(generation: 8),
        reference: _reference(generation: 8),
      );
      expect(gate.offer, isNotNull);
    });
  });

  group('task-row tap payloads', () {
    test('a native task tap map is parsed as a task target without a conversation', () {
      final target = NotificationTapTarget.fromPlatformPayload(<String, Object?>{
        'conversationId': '',
        'channel': 'task',
        'accountId': 'acc-1',
        'targetKind': 'task_run',
        'runId': 'run-42',
        'scheduleId': '',
        'sessionId': 'sess-9',
        'rowKey': 'task:run:run-42',
        'intentKey': 'task:acc-1:run:run-42',
        'revision': 3,
      });
      expect(target, isNotNull);
      expect(target!.isTask, isTrue);
      expect(target.conversationId, isEmpty);
      expect(target.runId, 'run-42');
      expect(target.sessionId, 'sess-9');
      expect(target.accountId, 'acc-1');
      expect(target.revision, 3);
    });

    test('a schedule tap targets the local slot schedule', () {
      final target = NotificationTapTarget.fromPlatformPayload(<String, Object?>{
        'conversationId': '',
        'channel': 'task',
        'targetKind': 'task_schedule',
        'scheduleId': 's1',
        'sessionId': 'sess-9',
        'accountId': 'acc-1',
      });
      expect(target!.isTask, isTrue);
      expect(target.scheduleId, 's1');
      expect(target.rowKey, isEmpty);
    });

    test('legacy conversation payloads and empty payloads are unchanged', () {
      final legacy = NotificationTapTarget.fromPlatformPayload('conv-1');
      expect(legacy!.conversationId, 'conv-1');
      expect(legacy.isTask, isFalse);
      final map = NotificationTapTarget.fromPlatformPayload(<String, Object?>{
        'conversationId': 'conv-1',
        'messageId': 'm-1',
        'seq': 4,
      });
      expect(map!.hasLocate, isTrue);
      expect(map.isTask, isFalse);
      expect(NotificationTapTarget.fromPlatformPayload(''), isNull);
      expect(NotificationTapTarget.fromPlatformPayload(<String, Object?>{}), isNull);
    });
  });

  group('OfficialTaskRecoveryCoordinator', () {
    test('a pending approval recalls the same run and posts one task-row intent', () async {
      final h = _Harness();
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7, pendingApprovals: 1));

      expect(h.bridge.shown, hasLength(1));
      final notice = h.bridge.shown.single;
      expect(notice.rowKey, 'task:run:run-42');
      expect(notice.runId, 'run-42');
      expect(notice.sessionId, 'sess-9');
      final rows = h.center.activeRows;
      expect(rows, hasLength(1));
      expect(rows.single.intent.target.kind, NotificationTargetKind.taskRun);
      expect(rows.single.intent.target.runId, 'run-42');
      expect(rows.single.intent.intentKeyOrDedupe, 'task:acc-1:run:run-42');
      expect(rows.single.intent.revision, 3);
    });

    test('foreground suppresses the row without posting or losing it', () async {
      final h = _Harness(foreground: true);
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      expect(h.bridge.shown, isEmpty);
      expect(h.center.activeRows, isEmpty);
    });

    test('Agent notifications off routes the approval to the task page only', () async {
      final h = _Harness(agentNotifications: false);
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      expect(h.bridge.shown, isEmpty);
      expect(h.center.taskPageIntents, hasLength(1));
      expect(h.center.taskPageIntents.single.target.runId, 'run-42');
    });

    test('a native posting refusal does not leave a phantom active row', () async {
      final h = _Harness();
      h.bridge.refuseShow = true;
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      expect(h.bridge.shown, isEmpty);
      expect(h.center.activeRows, isEmpty);
    });

    test('cancelling a handled approval clears the N1 row and the native row', () async {
      final h = _Harness();
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));
      expect(h.center.activeRows, hasLength(1));

      h.bridge.nextPlan = const AgentRecoveryPlan(
        cancelRowKeys: <String>['task:run:run-42'],
      );
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      expect(h.center.activeRows, isEmpty);
      expect(h.bridge.cancelled, contains('task:run:run-42'));
    });

    test('a closed runtime cancels stale rows and posts nothing', () async {
      final h = _Harness();
      h.bridge.nextPlan = const AgentRecoveryPlan(
        cancelRowKeys: <String>['task:run:run-42', 'task:run:resume-slot-1'],
      );

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.off, desired: false));

      expect(h.bridge.shown, isEmpty);
      expect(h.bridge.cancelled, unorderedEquals(<String>['task:run:run-42', 'task:run:resume-slot-1']));
    });

    test('a task tap with DSH closed neither opens the page nor confirms a resume', () async {
      final h = _Harness();
      h.bridge.saved = _reference();
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.off, desired: false));
      expect(h.coordinator.gate.offer, isNotNull);

      await h.coordinator.handleTaskTap(_taskTap());

      expect(h.bridge.openCalled, isFalse);
      expect(h.bridge.planCalls, 1);
      expect(h.coordinator.gate.notificationOpened, isTrue);
      expect(h.coordinator.gate.presented, isFalse);
      // The tap is not a confirmation: no permit can be obtained from it.
      final result = h.coordinator.gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(phase: OfficialRuntimePhase.off, desired: false),
      );
      expect(result.granted, isFalse);
    });

    test('a task tap while the runtime runs only opens the same official page', () async {
      final h = _Harness();
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      await h.coordinator.handleTaskTap(_taskTap());

      expect(h.bridge.openCalled, isTrue);
      expect(h.coordinator.gate.offer, isNull);
    });

    test('logout withdraws every task row and clears the worker snapshot', () async {
      final h = _Harness();
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));
      expect(h.center.activeRows, hasLength(1));

      h.account = null;
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7));

      expect(h.center.activeRows, isEmpty);
      expect(h.bridge.cancelled, contains('task:run:run-42'));
      expect(h.bridge.published.last['accountId'], '');
      expect(h.bridge.published.last['sessionAccountId'], '');
      expect(h.bridge.published.last['authorizationValid'], isFalse);
      expect(h.bridge.shown, hasLength(1));
    });

    test('turning Agent notifications off with no observed status clears the worker snapshot', () async {
      final h = _Harness(agentNotifications: false);

      await h.coordinator.onNotificationsPreferenceChanged();

      expect(h.bridge.published, isNotEmpty);
      final snapshot = h.bridge.published.last;
      expect(snapshot['agentNotificationsEnabled'], isFalse);
      expect(snapshot['accountId'], '');
      // Accountless on purpose: the planner cancels tracked rows and posts
      // nothing until a real status for the signed-in account is observed.
      expect(snapshot['sessionAccountId'], '');
      expect(h.bridge.shown, isEmpty);
    });

    test('real approval references from the status reach the snapshot, the task row and the tap', () async {
      final h = _Harness(
        approvals: (status) => <AgentApprovalReference>[
          for (final ref in status.pendingApprovalRefs)
            AgentApprovalReference(
              runId: ref.runId,
              sessionId: ref.sessionId,
              revision: ref.revision,
            ),
        ],
      );
      h.bridge.nextPlan = AgentRecoveryPlan(notices: <AgentTaskNotice>[_approvalNotice()]);
      final status = _status(
        phase: OfficialRuntimePhase.running,
        activeGeneration: 7,
        pendingApprovals: 1,
        pendingApprovalRefs: const <OfficialPendingApprovalRef>[
          OfficialPendingApprovalRef(
            runId: 'run-42',
            sessionId: 'sess-9',
            revision: 3,
          ),
        ],
      );

      await h.coordinator.onStatus(status);

      final published = h.bridge.published.last['approvals']! as List<Object?>;
      expect(published, hasLength(1));
      final ref = published.single! as Map<String, Object?>;
      expect(ref['runId'], 'run-42');
      expect(ref['sessionId'], 'sess-9');
      expect(ref['revision'], 3);
      expect(h.center.activeRows.single.intent.target.runId, 'run-42');

      // The tap recalls the same run/session and never enables anything.
      await h.coordinator.handleTaskTap(_taskTap(runId: 'run-42', sessionId: 'sess-9'));
      expect(h.bridge.openCalled, isTrue);

      // Approval handled: the row is cancelled.
      h.bridge.nextPlan = const AgentRecoveryPlan(
        cancelRowKeys: <String>['task:run:run-42'],
      );
      await h.coordinator.onStatus(status);
      expect(h.center.activeRows, isEmpty);
      expect(h.bridge.cancelled, contains('task:run:run-42'));
    });

    test('a count-only status publishes no approval reference', () async {
      final h = _Harness(
        approvals: (status) => <AgentApprovalReference>[
          for (final ref in status.pendingApprovalRefs)
            AgentApprovalReference(
              runId: ref.runId,
              sessionId: ref.sessionId,
              revision: ref.revision,
            ),
        ],
      );

      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, activeGeneration: 7, pendingApprovals: 2),
      );

      expect(h.bridge.published.last['approvals'], isEmpty);
      expect(h.bridge.shown, isEmpty);
    });

    test('a stale-account task tap is dropped', () async {
      final h = _Harness(account: 'acc-new');
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, account: 'acc-new', activeGeneration: 7));

      await h.coordinator.handleTaskTap(_taskTap(accountId: 'acc-old'));

      expect(h.bridge.openCalled, isFalse);
    });

    test('an interrupted run with a saved slot session offers resume and publishes the reference', () async {
      final h = _Harness();
      h.bridge.saved = _reference();

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted));

      expect(h.coordinator.gate.offer, isNotNull);
      expect(h.offers.last, isNotNull);
      final snapshot = h.bridge.published.last;
      expect(snapshot['accountId'], 'acc-1');
      expect(snapshot['sessionAccountId'], 'acc-1');
      expect(snapshot['phase'], 'interrupted');
      expect((snapshot['resume']! as Map<String, Object?>)['sessionId'], 'sess-9');
      expect((snapshot['resume']! as Map<String, Object?>)['slotId'], 'slot-1');
    });

    test('a saved reference of an older generation never creates an offer', () async {
      final h = _Harness();
      h.bridge.saved = _reference(generation: 6);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted, generation: 7));

      expect(h.coordinator.gate.offer, isNull);
    });

    test('unidentified approvals stay a neutral count and never post a row', () async {
      final h = _Harness();
      h.bridge.nextPlan = const AgentRecoveryPlan(unidentifiedApprovalCount: 2);

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.running, activeGeneration: 7, pendingApprovals: 2));

      expect(h.coordinator.unidentifiedApprovalCount, 2);
      expect(h.bridge.shown, isEmpty);
      expect(h.center.activeRows, isEmpty);
    });

    test('a revoked authorization never produces a resumable offer and is passed to the native proof', () async {
      final h = _Harness(authorizationValid: false);
      h.bridge.saved = _reference();

      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted));

      expect(h.coordinator.gate.offer, isNotNull);
      expect(h.coordinator.gate.offer!.resumable, isFalse);
      expect(h.bridge.planAuthorization.single, isFalse);
      expect(h.bridge.published.last['authorizationValid'], isFalse);
      h.coordinator.gate.present();
      final result = h.coordinator.gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(phase: OfficialRuntimePhase.interrupted),
        sessionId: 'sess-9',
      );
      expect(result.granted, isFalse);
      expect(result.rejection, OfficialResumeRejection.authorizationInvalid);
    });

    test('a granted permit is only confirmed natively after the new generation runs', () async {
      final h = _Harness();
      h.bridge.saved = _reference();
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted));
      expect(h.bridge.confirmCalls, isEmpty);

      h.coordinator.recordResumePermit(
        const OfficialResumePermit(
          accountId: 'acc-1',
          fromGeneration: 7,
          sessionId: 'sess-9',
          slotId: 'slot-1',
          revision: 2,
        ),
      );

      // Still the old generation: nothing is confirmed.
      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, generation: 7, activeGeneration: 7),
      );
      expect(h.bridge.confirmCalls, isEmpty);

      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, generation: 8, activeGeneration: 8),
      );

      expect(h.bridge.confirmCalls, hasLength(1));
      final call = h.bridge.confirmCalls.single;
      expect(call['slotId'], 'slot-1');
      expect(call['sessionId'], 'sess-9');
      expect(call['expectedRevision'], 2);
      expect(call['phase'], 'running');
      expect(call['authorizationValid'], isTrue);
      expect(h.bridge.callOrder, containsAllInOrder(<String>['confirm', 'plan']));
      expect(h.coordinator.pendingResumePermit, isNull);

      // Consumed exactly once: a later status does not confirm again.
      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, generation: 8, activeGeneration: 8),
      );
      expect(h.bridge.confirmCalls, hasLength(1));
    });

    test('revoked authorization drops the permit before any native confirmation', () async {
      final h = _Harness();
      h.coordinator.recordResumePermit(
        const OfficialResumePermit(
          accountId: 'acc-1',
          fromGeneration: 7,
          sessionId: 'sess-9',
          slotId: 'slot-1',
          revision: 2,
        ),
      );
      h.authorizationValid = false;

      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, generation: 8, activeGeneration: 8),
      );

      expect(h.bridge.confirmCalls, isEmpty);
      expect(h.coordinator.pendingResumePermit, isNull);
    });

    test('an account switch drops the permit before any native confirmation', () async {
      final h = _Harness();
      h.coordinator.recordResumePermit(
        const OfficialResumePermit(
          accountId: 'acc-1',
          fromGeneration: 7,
          sessionId: 'sess-9',
          slotId: 'slot-1',
          revision: 2,
        ),
      );
      h.account = 'acc-2';

      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, account: 'acc-2', generation: 8, activeGeneration: 8),
      );

      expect(h.bridge.confirmCalls, isEmpty);
      expect(h.coordinator.pendingResumePermit, isNull);
    });

    test('declining cancels the native pending slot so the old work never reminds again', () async {
      final h = _Harness();
      h.bridge.saved = _reference();
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted));
      h.coordinator.recordResumePermit(
        const OfficialResumePermit(
          accountId: 'acc-1',
          fromGeneration: 7,
          sessionId: 'sess-9',
          slotId: 'slot-1',
          revision: 2,
        ),
      );

      await h.coordinator.declineResume();

      expect(h.bridge.cancelledSlots, contains('slot-1'));
      expect(h.coordinator.gate.offer, isNull);
      expect(h.coordinator.pendingResumePermit, isNull);
      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, generation: 8, activeGeneration: 8),
      );
      expect(h.bridge.confirmCalls, isEmpty);
    });

    test('revoking authorization between confirmation and the next status never resumes', () async {
      final h = _Harness();
      h.bridge.saved = _reference();
      await h.coordinator.onStatus(_status(phase: OfficialRuntimePhase.interrupted));
      h.coordinator.gate.present();
      final granted = h.coordinator.gate.confirmResume(
        signedInAccountId: 'acc-1',
        status: _status(phase: OfficialRuntimePhase.interrupted),
        sessionId: 'sess-9',
      );
      expect(granted.granted, isTrue);

      h.authorizationValid = false;
      await h.coordinator.onStatus(
        _status(phase: OfficialRuntimePhase.running, activeGeneration: 7),
      );

      expect(h.bridge.planAuthorization.last, isFalse);
      expect(h.bridge.published.last['authorizationValid'], isFalse);
    });
  });

  group('status approval references', () {
    Map<String, Object?> statusMap({Object? refs}) => <String, Object?>{
      'phase': 'running',
      'desiredEnabled': true,
      'account': 'acc-1',
      'generation': 7,
      'activeGeneration': 7,
      'installedVersion': null,
      'baseUrl': null,
      'launchToken': null,
      'pageOpen': false,
      'pageTarget': null,
      'error': null,
      'exitEvidence': null,
      'stopTimedOut': false,
      'installProgress': null,
      'runningTasks': 0,
      'pendingApprovals': 1,
      'queuedTasks': 0,
      'updatedAtMs': 1,
      'pendingApprovalRefs': ?refs,
    };

    test('real references are parsed and malformed entries are skipped', () {
      final status = OfficialRuntimeStatus.fromMap(
        statusMap(
          refs: <Object?>[
            <String, Object?>{'runId': 'run-42', 'sessionId': 'sess-9', 'revision': 3},
            <String, Object?>{'runId': '', 'revision': 1},
            <String, Object?>{'runId': 'run-43'},
            'not-a-map',
          ],
        ),
      );
      expect(status.pendingApprovalRefs, hasLength(1));
      expect(status.pendingApprovalRefs.single.runId, 'run-42');
      expect(status.pendingApprovalRefs.single.sessionId, 'sess-9');
      expect(status.pendingApprovalRefs.single.revision, 3);
    });

    test('an older native build without the field stays empty and never guesses', () {
      final status = OfficialRuntimeStatus.fromMap(statusMap());
      expect(status.pendingApprovalRefs, isEmpty);
    });

    test('a non-list value fails closed instead of being coerced', () {
      expect(
        () => OfficialRuntimeStatus.fromMap(statusMap(refs: 'run-42')),
        throwsFormatException,
      );
    });
  });

  group('N1 task row recall', () {
    test('cancelTaskRows removes a live task row and reports it as recalled', () {
      final center = NotificationIntentCenter();
      final decision = center.offer(
        _approvalNotice().toIntent(),
        appForeground: false,
      );
      expect(decision.showsSystem, isTrue);
      expect(center.activeRows, hasLength(1));

      final cancels = center.cancelTaskRows(<String>{'task:run:run-42'});

      expect(cancels, hasLength(1));
      expect(cancels.single.rowKey, 'task:run:run-42');
      expect(cancels.single.cancelReason, NotificationCancelReason.recalled);
      expect(center.activeRows, isEmpty);
    });

    test('a same-revision notice after recall does not notify again, a higher revision may', () {
      final center = NotificationIntentCenter();
      expect(
        center.offer(_approvalNotice(revision: 3).toIntent(), appForeground: false).showsSystem,
        isTrue,
      );
      center.cancelTaskRows(<String>{'task:run:run-42'});
      expect(
        center.offer(_approvalNotice(revision: 3).toIntent(), appForeground: false).showsSystem,
        isFalse,
      );
      expect(
        center.offer(_approvalNotice(revision: 4).toIntent(), appForeground: false).showsSystem,
        isTrue,
      );
    });

    test('a task intent carries the stable N1 wire fields used by the native row', () {
      final intent = _approvalNotice().toIntent();
      final payload = intent.toPlatformPayload();
      expect(payload['channel'], 'task');
      expect(payload['targetKind'], 'task_run');
      expect(payload['runId'], 'run-42');
      expect(payload['intentKey'], 'task:acc-1:run:run-42');
      expect(payload['revision'], 3);
      expect(payload['accountId'], 'acc-1');
    });
  });
}

extension on NotificationIntent {
  /// N1 calls the stable dedupe key `dedupeKey`; this alias keeps the G5 test
  /// readable without changing the N1 model.
  String get intentKeyOrDedupe => dedupeKey;
}
