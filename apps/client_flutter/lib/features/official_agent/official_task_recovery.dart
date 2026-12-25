/// R3/G5 task recovery: resume confirmation gate, N1 task-row planning and the
/// runtime coordinator that connects the on-device slot ledger / native task
/// rows to the N1 notification center.
///
/// Pure Dart (no Flutter/platform imports) so every rule is unit-testable.
/// Nothing here starts DSH: the gate only issues a single-use resume permit, a
/// task notification tap only recalls the same object and the coordinator never
/// calls `setEnabled`. The real execution port lives in native
/// `AgentLocalSlotDispatcher` and defaults to an honest refusal.
library;

import '../../app/notifications/notification_center.dart';
import '../../app/notifications/notification_intent.dart';
import '../../app/notifications/notification_tap.dart';
import 'official_runtime_models.dart';

/// The original session / local slot a resume offer is bound to.
///
/// A resume is never derived from a run generation alone: without a real
/// session or slot id there is nothing to resume and no offer is created.
class OfficialResumeReference {
  const OfficialResumeReference({
    this.sessionId,
    this.slotId,
    this.revision = 1,
    this.authorizationValid = true,
    this.generation,
  });

  final String? sessionId;
  final String? slotId;
  final int revision;

  /// Whether the authorization that allows this work is still valid. Invalid
  /// authorization is surfaced honestly; it can never be bypassed into a resume.
  final bool authorizationValid;

  /// Runtime generation the resumable work belongs to (null = current status
  /// generation), so a reopened generation can never revive an old reference.
  final int? generation;

  bool get hasTarget =>
      (sessionId != null && sessionId!.isNotEmpty) ||
      (slotId != null && slotId!.isNotEmpty);
}

/// One real approval reference reported by the DSH status/native port.
class AgentApprovalReference {
  const AgentApprovalReference({
    required this.runId,
    this.sessionId = '',
    this.revision = 0,
  });

  final String runId;
  final String sessionId;

  /// Maximum revision of this approval object (N1 max-revision semantics).
  final int revision;
}

/// One resume offer shown to the user.
class OfficialResumeOffer {
  const OfficialResumeOffer({
    required this.accountId,
    required this.generation,
    required this.reference,
  });

  final String accountId;

  /// Generation of the interrupted / closed run the offer refers to.
  final int generation;
  final OfficialResumeReference reference;

  String? get sessionId => reference.sessionId;
  String? get slotId => reference.slotId;

  /// True only when the original session/slot exists and authorization is valid.
  bool get resumable => reference.hasTarget && reference.authorizationValid;
}

/// Single-use token that allows resuming exactly one original session/slot of
/// one interrupted generation. It is not an execution: it is consumed by the
/// resume path and dies once a new generation starts.
class OfficialResumePermit {
  const OfficialResumePermit({
    required this.accountId,
    required this.fromGeneration,
    required this.sessionId,
    required this.slotId,
    required this.revision,
  });

  final String accountId;
  final int fromGeneration;
  final String sessionId;
  final String slotId;
  final int revision;
}

enum OfficialResumeRejection {
  noOffer,
  accountChanged,
  generationChanged,
  notPresented,
  authorizationInvalid,
  sessionUnavailable,
  declined,
}

class OfficialResumeResult {
  const OfficialResumeResult._(this.permit, this.rejection);

  const OfficialResumeResult.granted(OfficialResumePermit permit)
    : this._(permit, null);

  const OfficialResumeResult.rejected(OfficialResumeRejection rejection)
    : this._(null, rejection);

  final OfficialResumePermit? permit;
  final OfficialResumeRejection? rejection;

  bool get granted => permit != null;
}

/// G5 double confirmation for resuming an interrupted / closed Agent run.
///
/// 1. The offer is only created from an explicit interrupted/closed status plus
///    a real session/slot reference; it is presented only when the UI actually
///    shows the prompt ([present]) or the user taps a resume notification
///    ([noteNotificationTap]).
/// 2. Resuming needs a second, explicit confirmation ([confirmResume]) while
///    the offer is presented, the original session matches and the authorization
///    is still valid. A notification tap, opening the setting, service start or
///    an enabled switch alone never produces a permit.
///
/// Closing, account switch/logout and a new runtime generation retire the offer
/// and any confirmation state; a permit for an old generation is therefore
/// impossible to obtain.
class OfficialResumeGate {
  OfficialResumeOffer? _offer;
  bool _presented = false;
  bool _notificationOpened = false;
  final Set<String> _consumed = <String>{};

  OfficialResumeOffer? get offer => _offer;

  /// True after the prompt was shown (first confirmation) and before the user
  /// explicitly confirms or declines.
  bool get presented => _presented && _offer != null;

  /// True after a resume notification was tapped. Informational only: a tap is
  /// never treated as the second confirmation.
  bool get notificationOpened => _notificationOpened;

  String _key(String accountId, int generation, OfficialResumeReference ref) =>
      '$accountId|$generation|${ref.slotId ?? ''}|${ref.sessionId ?? ''}';

  /// Reconciles with the authoritative runtime status.
  ///
  /// A new offer is only created when the runtime is interrupted while still
  /// desired, or explicitly closed after saving progress, and a real reference
  /// (from the on-device slot ledger) belongs to the same account and
  /// generation. Closed/other phases clear any pending offer and confirmation.
  void sync({
    required String? signedInAccountId,
    required OfficialRuntimeStatus? status,
    OfficialResumeReference? reference,
  }) {
    final account = signedInAccountId;
    if (account == null || status == null || status.account != account) {
      _clear();
      return;
    }
    if (reference == null || !reference.hasTarget) {
      _clear();
      return;
    }
    final generation = reference.generation ?? status.generation;
    if (generation != status.generation) {
      // A different generation already exists: the old reference is stale.
      _clear();
      return;
    }
    final active = status.activeGeneration;
    if (active != null && active != generation) {
      _clear();
      return;
    }
    final interrupted =
        status.desiredEnabled && status.phase == OfficialRuntimePhase.interrupted;
    final closedAfterSave = !status.desiredEnabled &&
        status.phase == OfficialRuntimePhase.off;
    if (!interrupted && !closedAfterSave) {
      _clear();
      return;
    }
    final key = _key(account, generation, reference);
    if (_consumed.contains(key)) {
      _clear();
      return;
    }
    final existing = _offer;
    if (existing != null &&
        _key(existing.accountId, existing.generation, existing.reference) ==
            key) {
      return;
    }
    _offer = OfficialResumeOffer(
      accountId: account,
      generation: generation,
      reference: reference,
    );
    _presented = false;
    _notificationOpened = false;
  }

  /// First confirmation: the resume prompt is actually shown to the user.
  bool present() {
    if (_offer == null) return false;
    _presented = true;
    return true;
  }

  /// Records a task-notification tap. It does not confirm a resume: the user
  /// still has to open the entry and confirm explicitly.
  bool noteNotificationTap() {
    if (_offer == null) return false;
    _notificationOpened = true;
    return true;
  }

  /// Second, explicit confirmation. Returns a single-use permit bound to the
  /// original session/slot and generation, or a stable rejection.
  OfficialResumeResult confirmResume({
    required String? signedInAccountId,
    required OfficialRuntimeStatus? status,
    String? sessionId,
  }) {
    final offer = _offer;
    if (offer == null) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.noOffer,
      );
    }
    if (signedInAccountId == null || signedInAccountId != offer.accountId) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.accountChanged,
      );
    }
    if (status == null ||
        status.account != offer.accountId ||
        status.generation != offer.generation) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.generationChanged,
      );
    }
    final runningNewGeneration = status.phase == OfficialRuntimePhase.running &&
        status.activeGeneration != null &&
        status.activeGeneration != offer.generation;
    if (runningNewGeneration) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.generationChanged,
      );
    }
    if (!_presented) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.notPresented,
      );
    }
    if (!offer.resumable) {
      return OfficialResumeResult.rejected(
        !offer.reference.authorizationValid
            ? OfficialResumeRejection.authorizationInvalid
            : OfficialResumeRejection.sessionUnavailable,
      );
    }
    // The confirmation must name the original session explicitly: a request
    // that cannot prove which session it resumes is refused.
    final originalSession = offer.reference.sessionId;
    if (originalSession == null ||
        originalSession.isEmpty ||
        sessionId != originalSession) {
      return const OfficialResumeResult.rejected(
        OfficialResumeRejection.sessionUnavailable,
      );
    }
    final key = _key(offer.accountId, offer.generation, offer.reference);
    _consumed.add(key);
    _offer = null;
    _presented = false;
    return OfficialResumeResult.granted(
      OfficialResumePermit(
        accountId: offer.accountId,
        fromGeneration: offer.generation,
        sessionId: originalSession,
        slotId: offer.reference.slotId ?? '',
        revision: offer.reference.revision,
      ),
    );
  }

  /// The user chose to start a new generation without resuming. The same
  /// interrupted generation is never offered again.
  bool decline() {
    final offer = _offer;
    if (offer == null) return false;
    _consumed.add(_key(offer.accountId, offer.generation, offer.reference));
    _clear();
    return true;
  }

  /// Immediately invalidates the current offer and any confirmation state on
  /// logout / revoke / delete. The same generation can never be offered again;
  /// a late confirmation is refused because the offer is gone and its key is
  /// consumed. A normal close does NOT call this (progress stays resumable).
  void invalidate() {
    final offer = _offer;
    if (offer != null) {
      _consumed.add(_key(offer.accountId, offer.generation, offer.reference));
    }
    _clear();
  }

  void _clear() {
    _offer = null;
    _presented = false;
    _notificationOpened = false;
  }
}

enum AgentTaskNoticeKind { approval, resume, pendingSlots }

/// One task-channel notice returned by the native planner.
class AgentTaskNotice {
  const AgentTaskNotice({
    required this.kind,
    required this.rowKey,
    required this.intentKey,
    required this.accountId,
    required this.revision,
    required this.title,
    required this.body,
    this.runId,
    this.scheduleId,
    this.sessionId,
    this.slotId,
  });

  final AgentTaskNoticeKind kind;
  final String rowKey;
  final String intentKey;
  final String accountId;
  final int revision;
  final String title;
  final String body;
  final String? runId;
  final String? scheduleId;
  final String? sessionId;
  final String? slotId;

  static AgentTaskNotice? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final kind = switch (raw['kind']) {
      'approval' => AgentTaskNoticeKind.approval,
      'resume' => AgentTaskNoticeKind.resume,
      'pending_slots' => AgentTaskNoticeKind.pendingSlots,
      _ => null,
    };
    final rowKey = raw['rowKey'];
    final intentKey = raw['intentKey'];
    final accountId = raw['accountId'];
    final revision = raw['revision'];
    final title = raw['title'];
    final body = raw['body'];
    if (kind == null ||
        rowKey is! String ||
        rowKey.isEmpty ||
        intentKey is! String ||
        intentKey.isEmpty ||
        accountId is! String ||
        accountId.isEmpty ||
        revision is! int ||
        revision < 0 ||
        title is! String ||
        title.isEmpty ||
        body is! String ||
        body.isEmpty) {
      return null;
    }
    final runId = raw['runId'];
    final scheduleId = raw['scheduleId'];
    final sessionId = raw['sessionId'];
    final slotId = raw['slotId'];
    return AgentTaskNotice(
      kind: kind,
      rowKey: rowKey,
      intentKey: intentKey,
      accountId: accountId,
      revision: revision,
      title: title,
      body: body,
      runId: runId is String && runId.isNotEmpty ? runId : null,
      scheduleId: scheduleId is String && scheduleId.isNotEmpty
          ? scheduleId
          : null,
      sessionId: sessionId is String && sessionId.isNotEmpty ? sessionId : null,
      slotId: slotId is String && slotId.isNotEmpty ? slotId : null,
    );
  }

  /// Converts to the N1 intent that recalls the same run / schedule.
  NotificationIntent toIntent() {
    final NotificationTarget target;
    if (runId != null) {
      target = NotificationTarget.taskRun(runId!);
    } else {
      target = NotificationTarget.taskSchedule(scheduleId!);
    }
    return NotificationIntent(
      channel: NotificationChannel.task,
      accountId: accountId,
      dedupeKey: intentKey,
      revision: revision,
      target: target,
      title: title,
      body: body,
      unread: 1,
      agentNotification: true,
    );
  }
}

/// Result of one native planning pass (`plan`).
class AgentRecoveryPlan {
  const AgentRecoveryPlan({
    this.notices = const <AgentTaskNotice>[],
    this.cancelRowKeys = const <String>[],
    this.unidentifiedApprovalCount = 0,
    this.pendingSlotCount = 0,
    this.dispatched = 0,
  });

  final List<AgentTaskNotice> notices;
  final List<String> cancelRowKeys;

  /// Approvals counted by the runtime without a real run reference: task-page
  /// only, never turned into a fabricated notification row.
  final int unidentifiedApprovalCount;
  final int pendingSlotCount;
  final int dispatched;

  static AgentRecoveryPlan fromMap(Object? raw) {
    if (raw is! Map) return const AgentRecoveryPlan();
    final notices = <AgentTaskNotice>[];
    final rawNotices = raw['notices'];
    if (rawNotices is List) {
      for (final entry in rawNotices) {
        final notice = AgentTaskNotice.fromMap(entry);
        if (notice != null) notices.add(notice);
      }
    }
    final cancels = <String>[];
    final rawCancels = raw['cancelRowKeys'];
    if (rawCancels is List) {
      for (final entry in rawCancels) {
        if (entry is String && entry.isNotEmpty) cancels.add(entry);
      }
    }
    final pending = raw['pendingSlots'];
    return AgentRecoveryPlan(
      notices: List<AgentTaskNotice>.unmodifiable(notices),
      cancelRowKeys: List<String>.unmodifiable(cancels),
      unidentifiedApprovalCount: raw['unidentifiedApprovalCount'] is int
          ? raw['unidentifiedApprovalCount']! as int
          : 0,
      pendingSlotCount: pending is List ? pending.length : 0,
      dispatched: raw['dispatched'] is int ? raw['dispatched']! as int : 0,
    );
  }
}

/// Platform boundary for the recovery coordinator. Implemented by the
/// `jingyu/agent_task_recovery` MethodChannel bridge; tests inject a fake.
abstract class OfficialTaskRecoveryBridge {
  Future<void> publishSnapshot({
    required Map<String, Object?> snapshot,
  });

  Future<AgentRecoveryPlan> plan({
    required String? phase,
    required bool authorizationValid,
  });

  Future<bool> showTaskNotification(AgentTaskNotice notice);

  Future<void> cancelTaskNotification(String rowKey);

  Future<OfficialResumeReference?> savedResumeReference();

  /// Persists the user's explicit resume confirmation for one pending slot into
  /// the native ledger, binding it to the NEW running runtime generation. Called
  /// only after the enable produced that generation; a stale revision, a
  /// mismatched session or an invalid authorization returns null.
  Future<Map<String, Object?>?> confirmSlotResume({
    required String slotId,
    required String sessionId,
    required String? phase,
    required bool authorizationValid,
    required int expectedRevision,
  });

  /// Declining resume: cancels the pending occurrence natively so the old slot
  /// never reminds the user again.
  Future<void> cancelSlotResume(String slotId);

  Future<void> openOfficialUi();

  Future<void> setCompensationEnabled(bool enabled);
}

/// Connects the native on-device slot ledger / task-row planner to the N1
/// notification center.
///
/// Per status it:
/// 1. asks native for the saved resume reference (only real pending slot
///    sessions; a generation number alone never creates an offer);
/// 2. reconciles the resume gate (closed / account switch / new generation
///    retire any offer and confirmation);
/// 3. publishes the last-known snapshot for the WorkManager compensation pass;
/// 4. asks native for the planned notices and offers them to the N1 center, so
///    foreground, permission, account, dedupe and Agent-notification policy are
///    applied exactly like message intents;
/// 5. cancels rows the runtime no longer wants.
///
/// A notification tap calls [handleTaskTap], which never enables the runtime
/// and never confirms a resume: with DSH closed it only records the tap; while
/// running it asks the existing entry to open the official page.
class OfficialTaskRecoveryCoordinator {
  OfficialTaskRecoveryCoordinator({
    required this.bridge,
    required this.center,
    required this.signedInAccountId,
    required this.appForeground,
    required this.notificationAllowed,
    required this.authorizationValid,
    this.approvals,
    this.onOfferChanged,
    this.openOfficialUi,
  });

  final OfficialTaskRecoveryBridge bridge;
  final NotificationIntentCenter center;
  final String? Function() signedInAccountId;
  final bool Function() appForeground;
  final bool Function() notificationAllowed;

  /// Real binding/session authorization check. It gates resume offers, the
  /// published compensation snapshot and the native `plan` hand-off proof; when
  /// false the execution port is never called (a revoked authorization between
  /// the user's confirmation and the next tick must never execute).
  final bool Function() authorizationValid;

  /// Real approval references for the current status. Null/empty means the
  /// runtime only reports a count: no system row is fabricated.
  final List<AgentApprovalReference> Function(OfficialRuntimeStatus status)?
  approvals;
  final void Function(OfficialResumeOffer? offer)? onOfferChanged;

  /// Opens the existing official page (same API as the settings entry); never
  /// starts the runtime.
  final Future<void> Function()? openOfficialUi;

  final OfficialResumeGate gate = OfficialResumeGate();
  OfficialRuntimeStatus? _lastStatus;
  int _epoch = 0;
  bool _disposed = false;
  OfficialResumePermit? _pendingResumePermit;

  /// The single-use permit granted by the user's explicit second confirmation.
  /// It is consumed only once a NEW generation is proven running for the same
  /// account and authorization is still valid, and dropped on account switch,
  /// revocation or a session mismatch — never silently reused.
  OfficialResumePermit? get pendingResumePermit => _pendingResumePermit;

  /// Records a granted permit from the settings dialog. It does not dispatch:
  /// the native confirmation happens only when the new generation is running.
  void recordResumePermit(OfficialResumePermit? permit) {
    _pendingResumePermit = permit;
  }

  /// Declining resume: forget the offer and cancel the native pending
  /// occurrence, so a later tick never reminds or executes the old slot.
  Future<void> declineResume() async {
    final offer = gate.offer;
    gate.decline();
    _pendingResumePermit = null;
    final slotId = offer?.slotId;
    if (slotId == null || slotId.isEmpty) return;
    try {
      await bridge.cancelSlotResume(slotId);
    } catch (_) {
      // Older native builds have no local slot ledger.
    }
  }

  /// R3/G7: logout / revoke / delete must invalidate resume immediately.
  ///
  /// Drops any permit granted but not yet consumed, consumes the current
  /// offer (so the same generation is never offered again), and withdraws
  /// every task row. It never starts or changes the runtime switch and never
  /// touches saved progress (normal close keeps progress; only identity
  /// invalidation calls this).
  Future<void> invalidateIdentity() async {
    _pendingResumePermit = null;
    gate.invalidate();
    onOfferChanged?.call(null);
    await _withdrawAllTaskRows();
  }

  OfficialRuntimeStatus? get lastStatus => _lastStatus;
  int get unidentifiedApprovalCount => _unidentified;
  int _unidentified = 0;

  Future<void> onStatus(OfficialRuntimeStatus status) async {
    if (_disposed) return;
    _lastStatus = status;
    final epoch = ++_epoch;
    final account = signedInAccountId();
    final authorized = authorizationValid();
    OfficialResumeReference? reference;
    try {
      reference = await bridge.savedResumeReference();
    } catch (_) {
      reference = null;
    }
    if (_disposed || epoch != _epoch) return;
    if (reference != null) {
      // The real authorization check always wins over the native reference:
      // revoked authorization can never produce a resumable offer.
      reference = OfficialResumeReference(
        sessionId: reference.sessionId,
        slotId: reference.slotId,
        revision: reference.revision,
        authorizationValid: authorized && reference.authorizationValid,
        generation: reference.generation,
      );
    }
    gate.sync(
      signedInAccountId: account,
      status: status,
      reference: reference,
    );
    onOfferChanged?.call(gate.offer);
    if (account == null) {
      // Logged out / account no longer published: withdraw every task row and
      // clear the compensation snapshot so the worker cannot remind the old
      // account after the switch. Never touches the runtime switch.
      await _withdrawAllTaskRows();
      await _publishAccountlessSnapshot(status);
      return;
    }
    await _consumeResumePermitIfRunning(
      status: status,
      authorized: authorized,
    );
    if (_disposed || epoch != _epoch) return;

    final snapshot = <String, Object?>{
      'accountId': status.account ?? '',
      'sessionAccountId': account,
      'phase': status.phase.name,
      'runningTasks': status.runningTasks,
      'pendingApprovals': status.pendingApprovals,
      'queuedTasks': status.queuedTasks,
      'agentNotificationsEnabled': center.agentNotificationsEnabled,
      'authorizationValid': authorized,
      'approvals': <Map<String, Object?>>[
        for (final approval in approvals?.call(status) ??
            const <AgentApprovalReference>[])
          if (approval.runId.isNotEmpty)
            <String, Object?>{
              'runId': approval.runId,
              'sessionId': approval.sessionId,
              'revision': approval.revision,
            },
      ],
      if (reference != null)
        'resume': <String, Object?>{
          'sessionId': reference.sessionId ?? '',
          'slotId': reference.slotId ?? '',
          'revision': reference.revision,
        },
    };
    try {
      await bridge.publishSnapshot(snapshot: snapshot);
    } catch (_) {
      // The compensation snapshot is best-effort; live policy still applies.
    }
    AgentRecoveryPlan plan;
    try {
      plan = await bridge.plan(
        phase: status.phase.name,
        authorizationValid: authorized,
      );
    } catch (_) {
      return;
    }
    if (_disposed || epoch != _epoch) return;
    _unidentified = plan.unidentifiedApprovalCount;

    for (final notice in plan.notices) {
      if (notice.accountId != account) continue;
      final decision = center.offer(
        notice.toIntent(),
        appForeground: appForeground(),
        systemAllowed: notificationAllowed(),
      );
      if (!decision.showsSystem) continue;
      bool shown = false;
      try {
        shown = await bridge.showTaskNotification(notice);
      } catch (_) {
        shown = false;
      }
      if (!shown) {
        // The native row could not be posted (permission/channel denied):
        // keep the N1 ledger consistent so a later status may retry.
        center.cancelTaskRows(<String>{notice.rowKey});
      }
    }

    if (plan.cancelRowKeys.isNotEmpty) {
      center.cancelTaskRows(plan.cancelRowKeys.toSet());
      for (final rowKey in plan.cancelRowKeys) {
        try {
          await bridge.cancelTaskNotification(rowKey);
        } catch (_) {
          // Clearing a vanished row is not an error.
        }
      }
    }
  }

  /// Re-evaluates after a device preference or account change. Never enables
  /// the runtime; without any observed status it only withdraws stale rows.
  Future<void> refresh() async {
    if (_disposed) return;
    final status = _lastStatus;
    if (status != null) {
      await onStatus(status);
      return;
    }
    final rows = <String>{
      for (final row in center.activeRows)
        if (row.channel == NotificationChannel.task) row.rowKey,
    };
    if (rows.isEmpty) return;
    center.cancelTaskRows(rows);
    for (final rowKey in rows) {
      try {
        await bridge.cancelTaskNotification(rowKey);
      } catch (_) {
        // Best effort.
      }
    }
  }

  Future<void> _withdrawAllTaskRows() async {
    final rows = <String>{
      for (final row in center.activeRows)
        if (row.channel == NotificationChannel.task) row.rowKey,
    };
    if (rows.isEmpty) return;
    center.cancelTaskRows(rows);
    for (final rowKey in rows) {
      try {
        await bridge.cancelTaskNotification(rowKey);
      } catch (_) {
        // Best effort.
      }
    }
  }

  /// Snapshot without an owning account: the planner cancels every tracked row
  /// and posts nothing, so logout/account switch cannot leave old reminders.
  Future<void> _publishAccountlessSnapshot(OfficialRuntimeStatus status) async {
    try {
      await bridge.publishSnapshot(
        snapshot: <String, Object?>{
          'accountId': '',
          'sessionAccountId': '',
          'phase': status.phase.name,
          'runningTasks': 0,
          'pendingApprovals': 0,
          'queuedTasks': 0,
          'agentNotificationsEnabled': center.agentNotificationsEnabled,
          'authorizationValid': false,
          'approvals': const <Object?>[],
        },
      );
    } catch (_) {
      // Older native builds have no compensation snapshot.
    }
  }

  /// Consumes the user's explicit resume permit exactly once the enable
  /// produced a NEW running generation. Only then does the native ledger
  /// persist a resume confirmation for the original slot/session, so the
  /// following `plan` may hand the occurrence off. Anything unproven — no new
  /// generation, another account, revoked authorization or a stale revision —
  /// means no resume: the permit is dropped without calling the execution port.
  Future<void> _consumeResumePermitIfRunning({
    required OfficialRuntimeStatus status,
    required bool authorized,
  }) async {
    final permit = _pendingResumePermit;
    if (permit == null) return;
    // A session-only offer has no native slot to confirm against.
    if (permit.slotId.isEmpty) {
      _pendingResumePermit = null;
      return;
    }
    if (!authorized ||
        signedInAccountId() != permit.accountId ||
        status.account != permit.accountId) {
      // Revocation or account switch: never resume with someone else's permit.
      _pendingResumePermit = null;
      return;
    }
    final active = status.activeGeneration;
    if (active == null) {
      // Keep waiting for a running generation; a closed/interrupted/failed
      // status never consumes the permit.
      return;
    }
    if (active == permit.fromGeneration) {
      // The old instance is still the active one: the new enable has not
      // produced a generation yet, so nothing is confirmed.
      return;
    }
    if (status.phase != OfficialRuntimePhase.running ||
        !status.desiredEnabled) {
      return;
    }
    try {
      final confirmed = await bridge.confirmSlotResume(
        slotId: permit.slotId,
        sessionId: permit.sessionId,
        phase: 'running',
        authorizationValid: authorized,
        expectedRevision: permit.revision,
      );
      if (confirmed != null) {
        _pendingResumePermit = null;
      }
    } catch (_) {
      // The native channel may be unavailable; the next running status retries.
    }
  }

  /// Withdraws task rows the N1 center already removed (for example when the
  /// user turns Agent notifications off).
  Future<void> withdrawTaskRows(Iterable<String> rowKeys) async {
    for (final rowKey in rowKeys) {
      try {
        await bridge.cancelTaskNotification(rowKey);
      } catch (_) {
        // Clearing a vanished row is not an error.
      }
    }
  }

  /// Device preference changed: withdraw native task rows and stop the
  /// compensation worker when off; when on, re-publish the snapshot so the
  /// worker can resume. Never enables the runtime.
  Future<void> onNotificationsPreferenceChanged() async {
    if (_disposed) return;
    // Compensation keeps expiring/parking slots while notifications are off
    // (the planner then posts nothing); it only stops without an account.
    final enabled = signedInAccountId() != null;
    try {
      await bridge.setCompensationEnabled(enabled);
    } catch (_) {
      // Older native builds have no compensation worker.
    }
    final status = _lastStatus;
    if (status != null) {
      await onStatus(status);
      return;
    }
    // No runtime status observed yet: keep the stored worker snapshot honest
    // so a disabled preference cannot keep reminding from stale state.
    await _publishAccountlessSnapshot(
      const OfficialRuntimeStatus(
        phase: OfficialRuntimePhase.off,
        desiredEnabled: false,
        account: null,
        generation: 0,
        activeGeneration: null,
        installedVersion: null,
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
        updatedAtMs: 0,
      ),
    );
    await _withdrawAllTaskRows();
  }

  /// Handles one task-row tap. It never calls `setEnabled`, never confirms a
  /// resume and never starts the DSH service. While the runtime is proven
  /// running for the same account it recalls the same task by opening the
  /// existing official page; with DSH closed the tap only marks the offer as
  /// seen so the settings entry can ask for the explicit confirmation.
  Future<void> handleTaskTap(NotificationTapTarget tap) async {
    if (_disposed || !tap.isTask) return;
    final account = signedInAccountId();
    if (account == null) return;
    if (tap.accountId.isNotEmpty && tap.accountId != account) return;
    gate.noteNotificationTap();
    final status = _lastStatus;
    final running = status != null &&
        status.account == account &&
        status.desiredEnabled &&
        status.phase == OfficialRuntimePhase.running;
    if (!running) return;
    try {
      final open = openOfficialUi;
      if (open != null) {
        await open();
      } else {
        await bridge.openOfficialUi();
      }
    } catch (_) {
      // Opening the page is best effort; it never changes the switch.
    }
  }

  void dispose() {
    _disposed = true;
    _epoch++;
  }
}

/// Test/native-free helper: whether a tap payload is a task-row tap.
bool isTaskTapPayload(Object? payload) {
  if (payload is! Map) return false;
  final kind = payload['targetKind'];
  return kind == 'task_run' || kind == 'task_schedule';
}

// ---------------------------------------------------------------------------
// R3/G7 PR1: device-migration task checkpoints + G5 handover continuation.
//
// A checkpoint carries only what is needed to re-establish on-device progress
// on another device: slot id, account, optional AI profile, original session
// id, due/valid window, occurrence revision, outcome state, generation and
// attempt count. It deliberately EXCLUDES execution leases / claim ownership
// and any resume confirmation (claimedRevision, claimedRuntimeGeneration,
// leaseUntilMs, resumeConfirmed): those are execution rights and are never
// migrated. After import every non-terminal checkpoint is PENDING with
// `execution_unknown` and requires an explicit G5 confirmation; expired stays
// expired; nothing resumes automatically.
// ---------------------------------------------------------------------------

/// Wire states accepted for a migrated task checkpoint (mirrors
/// `AgentLocalSlotState` in `AgentLocalSlots.kt`).
abstract final class OfficialTaskCheckpointStates {
  static const scheduled = 'scheduled';
  static const claimed = 'claimed';
  static const pending = 'pending';
  static const expired = 'expired';
  static const cancelled = 'cancelled';
  static const dispatched = 'dispatched';

  static const all = <String>{
    scheduled,
    claimed,
    pending,
    expired,
    cancelled,
    dispatched,
  };
}

/// Pending reasons accepted on a migrated checkpoint (mirrors
/// `AgentLocalSlotPendingReason`), plus the migration marker. Imported
/// checkpoints always use [executionUnknown] so no runtime trusts an old
/// outcome.
abstract final class OfficialTaskCheckpointPendingReasons {
  static const dshClosed = 'dsh_closed';
  static const awaitingUserConfirmation = 'awaiting_user_confirmation';
  static const runtimeNotReady = 'runtime_not_ready';
  static const executionUnknown = 'execution_unknown';
  static const pendingVerification = 'pending_verification';
  static const accountMismatch = 'account_mismatch';
  static const runtimeUnavailable = 'runtime_unavailable';

  static const all = <String>{
    dshClosed,
    awaitingUserConfirmation,
    runtimeNotReady,
    executionUnknown,
    pendingVerification,
    accountMismatch,
    runtimeUnavailable,
  };
}

/// One migratable on-device task checkpoint (no execution lease, no resume
/// confirmation). Pure Dart, strict JSON.
final class OfficialTaskCheckpoint {
  const OfficialTaskCheckpoint({
    required this.slotId,
    required this.accountId,
    this.aiProfileId,
    this.sessionId,
    required this.dueAtMs,
    required this.validUntilMs,
    this.revision = 1,
    this.state = OfficialTaskCheckpointStates.scheduled,
    this.pendingReason,
    this.requiresResumeConfirmation = false,
    this.attemptCount = 0,
    this.generation,
    this.updatedAtMs = 0,
    this.executionLeaseGeneration,
  });

  final String slotId;
  final String accountId;
  final String? aiProfileId;
  final String? sessionId;
  final int dueAtMs;
  final int validUntilMs;
  final int revision;
  final String state;
  final String? pendingReason;
  final bool requiresResumeConfirmation;
  final int attemptCount;

  /// Runtime generation the checkpoint was observed under (offered as the
  /// resume reference generation; a NEW generation must run before any resume).
  final int? generation;
  final int updatedAtMs;

  /// R3/G7 PR2: server execution-lease generation this checkpoint was claimed
  /// under. Null when the lease was not provisioned for this (owner, ai) — the
  /// pre-PR2 behaviour. The handover gate refuses a resume when the server's
  /// current generation differs: after a handover or a restore barrier the old
  /// claim can never resume, whatever the runtime generation says.
  final int? executionLeaseGeneration;

  bool isExpiredAt(int nowMs) => nowMs >= validUntilMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'slotId': slotId,
    'accountId': accountId,
    if (aiProfileId != null) 'aiProfileId': aiProfileId,
    if (sessionId != null) 'sessionId': sessionId,
    'dueAtMs': dueAtMs,
    'validUntilMs': validUntilMs,
    'revision': revision,
    'state': state,
    if (pendingReason != null) 'pendingReason': pendingReason,
    'requiresResumeConfirmation': requiresResumeConfirmation,
    'attemptCount': attemptCount,
    if (generation != null) 'generation': generation,
    'updatedAtMs': updatedAtMs,
    if (executionLeaseGeneration != null)
      'executionLeaseGeneration': executionLeaseGeneration,
  };

  factory OfficialTaskCheckpoint.fromJson(Object? raw) {
    final json = _taskJson(raw, 'checkpoint');
    final state = json['state'];
    if (state is! String || !OfficialTaskCheckpointStates.all.contains(state)) {
      throw const FormatException('invalid_field: checkpoint.state');
    }
    final pending = json['pendingReason'];
    if (pending != null &&
        (pending is! String ||
            !OfficialTaskCheckpointPendingReasons.all.contains(pending))) {
      throw const FormatException('invalid_field: checkpoint.pendingReason');
    }
    final slotId = json['slotId'];
    final accountId = json['accountId'];
    if (slotId is! String || slotId.trim().isEmpty || slotId.length > 256) {
      throw const FormatException('invalid_field: checkpoint.slotId');
    }
    if (accountId is! String ||
        accountId.trim().isEmpty ||
        accountId.length > 256) {
      throw const FormatException('invalid_field: checkpoint.accountId');
    }
    final aiProfileId = json['aiProfileId'];
    if (aiProfileId != null &&
        (aiProfileId is! String ||
            aiProfileId.trim().isEmpty ||
            aiProfileId.length > 256)) {
      throw const FormatException('invalid_field: checkpoint.aiProfileId');
    }
    final sessionId = json['sessionId'];
    if (sessionId != null &&
        (sessionId is! String ||
            sessionId.trim().isEmpty ||
            sessionId.length > 256)) {
      throw const FormatException('invalid_field: checkpoint.sessionId');
    }
    final dueAt = json['dueAtMs'];
    final validUntil = json['validUntilMs'];
    final revision = json['revision'];
    final attemptCount = json['attemptCount'];
    final generation = json['generation'];
    final updatedAt = json['updatedAtMs'] ?? 0;
    final executionLeaseGeneration = json['executionLeaseGeneration'];
    if (dueAt is! int || dueAt < 0 ||
        validUntil is! int || validUntil < 0 ||
        revision is! int || revision < 1 ||
        attemptCount is! int || attemptCount < 0 ||
        (generation != null && (generation is! int || generation < 0)) ||
        (executionLeaseGeneration != null &&
            (executionLeaseGeneration is! int || executionLeaseGeneration < 1)) ||
        (updatedAt is! int || updatedAt < 0)) {
      throw const FormatException('invalid_field: checkpoint.range');
    }
    final requires = json['requiresResumeConfirmation'];
    if (requires is! bool) {
      throw const FormatException(
        'invalid_field: checkpoint.requiresResumeConfirmation',
      );
    }
    return OfficialTaskCheckpoint(
      slotId: slotId,
      accountId: accountId,
      aiProfileId: aiProfileId as String?,
      sessionId: sessionId as String?,
      dueAtMs: dueAt,
      validUntilMs: validUntil,
      revision: revision,
      state: state,
      pendingReason: pending as String?,
      requiresResumeConfirmation: requires,
      attemptCount: attemptCount,
      generation: generation as int?,
      updatedAtMs: updatedAt,
      executionLeaseGeneration: executionLeaseGeneration as int?,
    );
  }
}

/// Result of preparing migrated checkpoints for the target device.
final class OfficialTaskCheckpointImport {
  const OfficialTaskCheckpointImport({
    required this.checkpoints,
    required this.pending,
    required this.expired,
    required this.cancelled,
    required this.droppedOtherAccount,
    required this.skippedExisting,
  });

  /// Checkpoints to persist on the target: pending (execution_unknown) or
  /// terminal expired/cancelled markers. Never carries an execution lease or a
  /// resume confirmation.
  final List<OfficialTaskCheckpoint> checkpoints;
  final int pending;
  final int expired;
  final int cancelled;
  final int droppedOtherAccount;
  final int skippedExisting;
}

/// G5 continuation for migrated checkpoints.
///
/// Every non-terminal checkpoint becomes `pending` +
/// [OfficialTaskCheckpointPendingReasons.executionUnknown] and requires an
/// explicit user confirmation. A window that already expired stays expired
/// (never resumed). Checkpoints of another account and slots that already
/// exist on the target are not imported (an existing target slot is never
/// overwritten or merged).
OfficialTaskCheckpointImport officialPrepareTaskCheckpointsForImport({
  required List<OfficialTaskCheckpoint> source,
  required String sourceAccountId,
  required String targetAccountId,
  required int nowMs,
  Set<String> existingSlotIds = const <String>{},
}) {
  if (sourceAccountId.trim().isEmpty || targetAccountId.trim().isEmpty) {
    throw const FormatException('invalid_field: checkpoint.account');
  }
  final out = <OfficialTaskCheckpoint>[];
  var pending = 0;
  var expired = 0;
  var cancelled = 0;
  var dropped = 0;
  var skipped = 0;
  for (final checkpoint in source) {
    if (checkpoint.accountId != sourceAccountId) {
      dropped++;
      continue;
    }
    if (existingSlotIds.contains(checkpoint.slotId)) {
      skipped++;
      continue;
    }
    final expiredNow =
        checkpoint.state == OfficialTaskCheckpointStates.expired ||
        checkpoint.isExpiredAt(nowMs);
    if (checkpoint.state == OfficialTaskCheckpointStates.cancelled) {
      out.add(
        OfficialTaskCheckpoint(
          slotId: checkpoint.slotId,
          accountId: targetAccountId,
          aiProfileId: checkpoint.aiProfileId,
          sessionId: checkpoint.sessionId,
          dueAtMs: checkpoint.dueAtMs,
          validUntilMs: checkpoint.validUntilMs,
          revision: checkpoint.revision,
          state: OfficialTaskCheckpointStates.cancelled,
          requiresResumeConfirmation: false,
          attemptCount: checkpoint.attemptCount,
          generation: checkpoint.generation,
          updatedAtMs: nowMs,
          executionLeaseGeneration: checkpoint.executionLeaseGeneration,
        ),
      );
      cancelled++;
      continue;
    }
    if (expiredNow) {
      out.add(
        OfficialTaskCheckpoint(
          slotId: checkpoint.slotId,
          accountId: targetAccountId,
          aiProfileId: checkpoint.aiProfileId,
          sessionId: checkpoint.sessionId,
          dueAtMs: checkpoint.dueAtMs,
          validUntilMs: checkpoint.validUntilMs,
          revision: checkpoint.revision,
          state: OfficialTaskCheckpointStates.expired,
          requiresResumeConfirmation: false,
          attemptCount: checkpoint.attemptCount,
          generation: checkpoint.generation,
          updatedAtMs: nowMs,
          executionLeaseGeneration: checkpoint.executionLeaseGeneration,
        ),
      );
      expired++;
      continue;
    }
    out.add(
      OfficialTaskCheckpoint(
        slotId: checkpoint.slotId,
        accountId: targetAccountId,
        aiProfileId: checkpoint.aiProfileId,
        sessionId: checkpoint.sessionId,
        dueAtMs: checkpoint.dueAtMs,
        validUntilMs: checkpoint.validUntilMs,
        revision: checkpoint.revision,
        state: OfficialTaskCheckpointStates.pending,
        pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
        requiresResumeConfirmation: true,
        attemptCount: checkpoint.attemptCount,
        generation: checkpoint.generation,
        updatedAtMs: nowMs,
        executionLeaseGeneration: checkpoint.executionLeaseGeneration,
      ),
    );
    pending++;
  }
  return OfficialTaskCheckpointImport(
    checkpoints: List<OfficialTaskCheckpoint>.unmodifiable(out),
    pending: pending,
    expired: expired,
    cancelled: cancelled,
    droppedOtherAccount: dropped,
    skippedExisting: skipped,
  );
}

/// Why a G5 handover resume may not proceed (stable rejection reasons).
enum OfficialHandoverRejection {
  noPermit,
  notPending,
  accountChanged,
  authorizationInvalid,
  slotMismatch,
  revisionChanged,
  sessionMismatch,
  runtimeNotRunning,
  generationNotAdvanced,
  expired,

  /// R3/G7 PR2: the server execution lease moved on (handover, revoke or a
  /// restore barrier). The recorded claim can never resume, whatever the
  /// runtime generation says.
  executionLeaseStale,
}

/// Result of evaluating a G5 handover resume for one confirmed checkpoint.
final class OfficialHandoverDecision {
  const OfficialHandoverDecision.granted()
    : granted = true,
      rejection = null;

  const OfficialHandoverDecision.rejected(this.rejection) : granted = false;

  final bool granted;
  final OfficialHandoverRejection? rejection;

  Map<String, Object?> toJson() => <String, Object?>{
    'granted': granted,
    if (rejection != null) 'rejection': rejection!.name,
  };
}

/// G7 handover rules on top of the existing G5 double confirmation.
///
/// No auto-resume: without an explicit [OfficialResumePermit] produced by
/// [OfficialResumeGate.confirmResume] the decision is always rejected. A
/// permit may only be consumed once a NEW runtime generation is proven
/// `RUNNING`; the account, authorization, slot, revision, session and expiry
/// are re-checked at that moment. Expired windows stay expired.
abstract final class OfficialHandoverGate {
  /// The single resumable reference for the current account among migrated
  /// checkpoints: pending only, requires explicit confirmation, not expired,
  /// same account. Expired/cancelled/other-account rows are never offered.
  static OfficialResumeReference? resumableReference({
    required List<OfficialTaskCheckpoint> checkpoints,
    required String? signedInAccountId,
    required int nowMs,
    required bool authorizationValid,
  }) {
    final account = signedInAccountId;
    if (account == null || account.isEmpty) return null;
    final candidates = <OfficialTaskCheckpoint>[
      for (final checkpoint in checkpoints)
        if (checkpoint.accountId == account &&
            checkpoint.state == OfficialTaskCheckpointStates.pending &&
            checkpoint.requiresResumeConfirmation &&
            !checkpoint.isExpiredAt(nowMs) &&
            (checkpoint.slotId.isNotEmpty ||
                (checkpoint.sessionId ?? '').isNotEmpty))
          checkpoint,
    ];
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) {
      final byDue = a.dueAtMs.compareTo(b.dueAtMs);
      return byDue != 0 ? byDue : a.slotId.compareTo(b.slotId);
    });
    final chosen = candidates.first;
    return OfficialResumeReference(
      sessionId: chosen.sessionId,
      slotId: chosen.slotId,
      revision: chosen.revision,
      authorizationValid: authorizationValid,
      generation: chosen.generation,
    );
  }

  /// Validates the second confirmation against the real runtime status right
  /// before native confirmation. Returns granted only when:
  ///  * a permit exists (explicit user confirmation happened);
  ///  * the checkpoint is still pending and not expired;
  ///  * account, authorization, slot id, revision and session all still match
  ///    (the slot's real revision at hand-over time is [currentSlotRevision];
  ///    a missing slot is a mismatch, not a pass);
  ///  * the runtime is `RUNNING` for the same account and the active
  ///    generation is a NEW one (not the permit's offer generation).
  static OfficialHandoverDecision evaluatePermit({
    required OfficialResumePermit? permit,
    required OfficialTaskCheckpoint? checkpoint,
    required OfficialRuntimeStatus? status,
    required String? signedInAccountId,
    required bool authorizationValid,
    required int nowMs,
    required int? currentSlotRevision,
    int? serverExecutionLeaseGeneration,
    String? serverExecutionLeaseState,
  }) {
    if (permit == null) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.noPermit,
      );
    }
    if (checkpoint == null ||
        checkpoint.state != OfficialTaskCheckpointStates.pending ||
        !checkpoint.requiresResumeConfirmation) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.notPending,
      );
    }
    if (signedInAccountId == null ||
        signedInAccountId != permit.accountId ||
        checkpoint.accountId != permit.accountId) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.accountChanged,
      );
    }
    if (!authorizationValid) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.authorizationInvalid,
      );
    }
    if (checkpoint.isExpiredAt(nowMs)) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.expired,
      );
    }
    if (permit.slotId != checkpoint.slotId ||
        checkpoint.slotId.isEmpty ||
        currentSlotRevision == null) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.slotMismatch,
      );
    }
    if (permit.revision != checkpoint.revision ||
        currentSlotRevision != checkpoint.revision) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.revisionChanged,
      );
    }
    if (permit.sessionId != (checkpoint.sessionId ?? '')) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.sessionMismatch,
      );
    }
    if (status == null ||
        status.account != permit.accountId ||
        !status.desiredEnabled ||
        status.phase != OfficialRuntimePhase.running ||
        status.activeGeneration == null) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.runtimeNotRunning,
      );
    }
    if (status.activeGeneration == permit.fromGeneration) {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.generationNotAdvanced,
      );
    }
    // R3/G7 PR2 execution-lease fence. The rule is fail-closed in *both*
    // directions whenever both sides are known: a lower server generation is a
    // restore from an older snapshot (the recorded claim is not in that
    // history), a higher one is a handover to another side. A read-only lease
    // never resumes. Unknown (null) keeps the pre-PR2 behaviour.
    final leaseGeneration = checkpoint.executionLeaseGeneration;
    if (serverExecutionLeaseGeneration != null && leaseGeneration != null) {
      if (serverExecutionLeaseGeneration != leaseGeneration) {
        return const OfficialHandoverDecision.rejected(
          OfficialHandoverRejection.executionLeaseStale,
        );
      }
    }
    if (serverExecutionLeaseState != null &&
        serverExecutionLeaseState == 'read_only') {
      return const OfficialHandoverDecision.rejected(
        OfficialHandoverRejection.executionLeaseStale,
      );
    }
    return const OfficialHandoverDecision.granted();
  }
}

/// Platform port for migrating on-device task checkpoints. Separate from
/// [OfficialTaskRecoveryBridge] so existing bridge fakes stay source
/// compatible; the method-channel bridge implements both.
abstract interface class OfficialTaskCheckpointPort {
  Future<List<OfficialTaskCheckpoint>> exportTaskCheckpoints({
    required String ownerAccountId,
  });

  /// Idempotent by [batchId]: importing the same batch again must not duplicate
  /// or overwrite existing slots. Returns the number of slots written.
  Future<int> importTaskCheckpoints({
    required String ownerAccountId,
    required String batchId,
    required List<OfficialTaskCheckpoint> checkpoints,
  });

  /// Logout / revoke / delete: drop checkpoints (optionally per AI profile).
  Future<void> purgeTaskCheckpoints({
    required String ownerAccountId,
    String? aiProfileId,
  });
}

Map<String, Object?> _taskJson(Object? raw, String what) {
  if (raw is! Map) throw FormatException('invalid_field: $what');
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    if (entry.key is! String) throw FormatException('invalid_field: $what');
    out[entry.key as String] = entry.value;
  }
  return out;
}
