import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../ai/context/request_time_snapshot.dart';
import '../ai/context/request_time_sources.dart';
import '../audit/audit_log.dart';
import '../../message_event_publisher.dart';
import '../messages/message_store.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/cipher.dart';
import '../storage/message_append_port.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'agent_approval_tier.dart';
import 'agent_execution_lease.dart';
import 'agent_policy_store.dart';
import 'agent_schedules.dart';
import 'agent_scheduled_delivery.dart';

enum AgentRunStatus {
  queued('queued'),
  running('running'),
  awaitingApproval('awaiting_approval'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const AgentRunStatus(this.wire);
  final String wire;
}

/// The global synchronous run slot. Capacity is one: a run occupies the slot
/// for its whole lifetime (running AND awaiting_approval).
const int agentRunCapacity = 1;

/// Maximum number of durably queued runs waiting behind the active run. This
/// is a capacity guard, not a time limit: a queued run waits as long as needed.
const int agentMaxQueuedRuns = 50;

/// Fixed neutral error code when the durable queue is full.
const String agentQueueFullErrorCode = 'queue_full';

/// Fixed reason for a run that had already started when the host died. Such a
/// run is failed closed and never silently re-executed.
const String agentHostRestartErrorCode = 'host_restart';

enum AgentApprovalDecision { once, always, deny }

enum AgentApprovalResponse { once, always, deny }

final class AgentApprovalPrompt {
  const AgentApprovalPrompt({
    required this.callId,
    required this.toolName,
    required this.tier,
    required this.argumentsSummary,
    this.preview,
    this.previewTruncated = false,
  });

  final String callId;
  final String toolName;
  final String tier;
  final String argumentsSummary;

  /// Owner-facing preview of the write payload, or null when the tool has no
  /// body to show. It reaches ONLY the approval_requested run event: the
  /// approval row, the tool events and every audit row stay body-free.
  final String? preview;
  final bool previewTruncated;
}

final class AgentRunHooks {
  const AgentRunHooks({
    required this.emit,
    required this.requestApproval,
    required this.readPolicy,
    required this.isSessionAllowed,
    required this.isCancellationRequested,
  });

  final Future<void> Function(String type, Map<String, Object?> payload) emit;
  final Future<AgentApprovalDecision> Function(AgentApprovalPrompt prompt)
  requestApproval;
  final Future<AgentPolicy?> Function() readPolicy;
  final bool Function(String toolName) isSessionAllowed;
  final bool Function() isCancellationRequested;
}

final class AgentRunLaunch {
  const AgentRunLaunch({
    required this.id,
    required this.ownerId,
    required this.ai,
    required this.aiAccountId,
    required this.conversationId,
    required this.sourceMessageId,
    required this.text,
    required this.policy,
    required this.startedAt,
    required this.hooks,
    this.scheduled,
    this.timeSnapshot,
  });

  final String id;
  final String ownerId;
  final AiId ai;
  final String aiAccountId;
  final String conversationId;
  final String sourceMessageId;
  final String text;
  final AgentPolicy policy;
  final DateTime startedAt;
  final AgentRunHooks hooks;

  /// Non-null only for an unattended scheduled run. It is the structural
  /// constraint the supervisor registers tools against; null means an ordinary
  /// owner-AI chat run with the full policy surface.
  final AgentScheduledRun? scheduled;

  /// R3/T1 immutable request-time/authorization evidence fixed at run start.
  /// Null keeps the legacy prompt unchanged (directly constructed launches and
  /// pre-T1 callers); the broker always captures one for real runs.
  final RequestTimeSnapshot? timeSnapshot;

  bool get isScheduled => scheduled != null;
}

final class AgentRunOutcome {
  const AgentRunOutcome._(this.status, this.answer, this.errorCode);

  factory AgentRunOutcome.completed(String answer) =>
      AgentRunOutcome._(AgentRunStatus.completed, answer, null);
  factory AgentRunOutcome.failed(String errorCode) =>
      AgentRunOutcome._(AgentRunStatus.failed, null, errorCode);
  factory AgentRunOutcome.cancelled() =>
      const AgentRunOutcome._(AgentRunStatus.cancelled, null, null);

  final AgentRunStatus status;
  final String? answer;
  final String? errorCode;
}

abstract interface class AgentRunSession {
  Future<AgentRunOutcome> run();
  void cancel();
}

typedef AgentRunSessionFactory =
    FutureOr<AgentRunSession> Function(AgentRunLaunch launch);
typedef AgentPlainReplyFallback =
    Future<void> Function(StoredMessage message, String notice);

final class AgentRunView {
  const AgentRunView({
    required this.id,
    required this.ownerId,
    required this.aiId,
    required this.aiAccountId,
    required this.conversationId,
    required this.sourceMessageId,
    required this.status,
    required this.policyRevision,
    required this.toolsExecuted,
    required this.createdAt,
    required this.updatedAt,
    this.errorCode,
    this.finalMessageId,
    this.completedAt,
    this.queuePosition,
    this.deliveryStatus,
    this.deliveryErrorCode,
  });

  final String id;
  final String ownerId;
  final String aiId;
  final String aiAccountId;
  final String conversationId;
  final String sourceMessageId;
  final AgentRunStatus status;
  final int policyRevision;
  final int toolsExecuted;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? errorCode;
  final String? finalMessageId;
  final DateTime? completedAt;

  /// 1-based position among the durably queued runs; null when not queued.
  final int? queuePosition;

  /// Outcome of the scheduled-answer delivery (`delivered` / `failed`); null
  /// when delivery never applied: an interactive run, a schedule whose toggle
  /// is off, or a run that has not completed.
  final String? deliveryStatus;

  /// Fixed neutral code of a failed delivery; null unless delivery failed.
  final String? deliveryErrorCode;

  Map<String, Object?> toJson() => {
    'runId': id,
    'aiId': aiId,
    'conversationId': conversationId,
    'status': status.wire,
    'policyRevision': policyRevision,
    'toolsExecuted': toolsExecuted,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'errorCode': ?errorCode,
    'finalMessageId': ?finalMessageId,
    'completedAt': ?completedAt?.toUtc().toIso8601String(),
    'queuePosition': ?queuePosition,
    'deliveryStatus': ?deliveryStatus,
    'deliveryErrorCode': ?deliveryErrorCode,
  };
}

final class AgentEventView {
  const AgentEventView({
    required this.seq,
    required this.type,
    required this.runId,
    required this.at,
    required this.payload,
  });

  final int seq;
  final String type;
  final String runId;
  final DateTime at;
  final Map<String, Object?> payload;

  Map<String, Object?> toJson() => {
    'seq': seq,
    'type': type,
    'runId': runId,
    'at': at.toUtc().toIso8601String(),
    ...payload,
  };
}

abstract interface class AgentRunControl {
  Stream<String> get notifications;

  Future<Result<AgentRunView>> runState({
    required String id,
    required String ownerId,
  });

  /// P4 run history: the caller's own recent runs, newest first. Metadata only;
  /// no message body, tool arguments or event payloads are projected. [aiId]
  /// optionally narrows to one AI profile; [limit] is bounded to 1..50.
  Future<Result<List<AgentRunView>>> recentRuns({
    required String ownerId,
    String? aiId,
    int limit = 20,
  });

  Future<Result<List<AgentEventView>>> events({
    required String id,
    required String ownerId,
    int after = 0,
  });

  Future<Result<AgentRunView>> cancel({
    required String id,
    required String ownerId,
  });

  Future<Result<void>> answerApproval({
    required String id,
    required String approvalId,
    required String ownerId,
    required AgentApprovalResponse decision,
  });
}

/// Owns run state, durable sequence events, approvals and final message writes.
final class AgentBroker implements AgentRunControl {
  AgentBroker({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required AgentPolicyStore policyStore,
    required MessageStore messages,
    required AgentRunSessionFactory sessionFactory,
    required AgentPlainReplyFallback fallback,
    AgentScheduleStore? schedules,
    AgentScheduledAnswerDelivery? delivery,
    this.publisher,
    this.approvalTtl = const Duration(minutes: 2),
    RequestTimeClock? requestTimeClock,
    AgentExecutionLease? executionLease,
    this.executionHolderId = 'builtin-dsh',
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _requestClock = requestTimeClock ?? RequestTimeClock(clock: clock),
       _policyStore = policyStore,
       _messages = messages,
       _sessionFactory = sessionFactory,
       _fallback = fallback,
       _schedules = schedules,
       _delivery = delivery,
       _executionLease = executionLease {
    if (approvalTtl <= Duration.zero) {
      throw ArgumentError('Approval TTL must be positive');
    }
  }

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final RequestTimeClock _requestClock;
  final AgentPolicyStore _policyStore;
  final MessageStore _messages;
  final AgentRunSessionFactory _sessionFactory;
  final AgentPlainReplyFallback _fallback;

  /// Durable scheduled-run source. When null, a durable scheduled run that is
  /// resumed from the queue fails closed instead of re-running with stale
  /// constraints.
  final AgentScheduleStore? _schedules;

  /// Delivers a completed scheduled answer into the owner's own private chat
  /// with the same AI. The host composer injects the SQLite adapter; a harness
  /// that assembles no delivery port still fails an armed delivery visibly
  /// instead of dropping the answer.
  final AgentScheduledAnswerDelivery? _delivery;

  /// R3/G7 PR2 execution-right lease. Null keeps the pre-PR2 behaviour; when a
  /// lease is provisioned for an (owner, ai), every run claim re-checks the
  /// holder + generation and fails closed on a stale or frozen lease.
  final AgentExecutionLease? _executionLease;

  /// The holder id this broker claims under (the built-in DSH host side).
  final String executionHolderId;
  final MessageEventPublisher? publisher;
  final Duration approvalTtl;
  final Random _random = Random.secure();
  final Map<String, _ActiveRun> _active = {};
  final List<Completer<void>> _idleWaiters = [];

  /// Serializes slot admission, queue pumping and crash recovery so the single
  /// slot can never be double-claimed, even when accepted messages interleave.
  Future<void> _queueTail = Future.value();
  bool _recovered = false;
  bool _stopped = false;
  final StreamController<String> _notifications =
      StreamController<String>.broadcast(sync: true);

  @override
  Stream<String> get notifications => _notifications.stream;

  /// Rebuilds the durable queue after a host restart. Called once at startup
  /// (AgentModule.start) and idempotently before the first new run.
  ///
  /// Runs that had already started are failed closed with [agentHostRestartErrorCode]
  /// and are never re-executed; only runs that were still queued resume, in
  /// their durable arrival order.
  Future<void> recover() => _serialized(_recoverLocked);

  Future<void> _recoverLocked() async {
    if (_recovered || _stopped) return;
    _recovered = true;
    final now = _clock.now().toUtc();
    final started = await _database.query(
      "SELECT * FROM agent_runs WHERE status IN ('running','awaiting_approval') "
      'ORDER BY queue_seq, id',
    );
    for (final row in started) {
      final id = row['id'] as String;
      final ownerId = row['owner_id'] as String;
      final toolsExecuted = row['tools_executed'] as int;
      await _database.transaction((tx) async {
        final updated = await tx.execute(
          "UPDATE agent_runs SET status='failed',error_code=?,completed_at=?,"
          "updated_at=? WHERE id=? AND status IN ('running','awaiting_approval')",
          [
            agentHostRestartErrorCode,
            now.toIso8601String(),
            now.toIso8601String(),
            id,
          ],
        );
        if (updated != 1) return;
        await tx.execute(
          "UPDATE agent_approvals SET status='denied',decision='deny',"
          'resolved_at=? WHERE run_id=? AND status=?',
          [now.toIso8601String(), id, 'pending'],
        );
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
          [id],
        );
        await _insertEvent(
          tx,
          id,
          seqRows.single['next'] as int,
          'run_failed',
          {
            'errorCode': agentHostRestartErrorCode,
            'toolsExecuted': toolsExecuted,
            'fallback': false,
          },
          now,
        );
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: ownerId,
            action: 'agent.run.failed',
            targetKind: 'agent_run',
            targetId: id,
            meta: {
              'errorCode': agentHostRestartErrorCode,
              'toolsExecuted': toolsExecuted,
            },
          ),
        );
      });
      _notifications.add(id);
      final scheduleId = row['schedule_id'] as String?;
      if (scheduleId != null) {
        final occurrence = _scheduledOccurrence(
          row['source_message_id'] as String,
        );
        await _schedules?.markOutcome(
          id: scheduleId,
          runId: id,
          status: AgentRunStatus.failed.wire,
        );
        await _auditSchedule(ownerId, 'agent.schedule.failed', scheduleId, id, {
          'errorCode': agentHostRestartErrorCode,
          'toolsExecuted': toolsExecuted,
          if (occurrence != null)
            'occurrenceAt': occurrence.toUtc().toIso8601String(),
        });
      }
    }
    await _pumpQueueLocked();
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queueTail = _queueTail.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  String _id(String prefix) =>
      '${prefix}_${_clock.now().microsecondsSinceEpoch.toRadixString(16)}_'
      '${List<int>.generate(12, (_) => _random.nextInt(256)).map((value) => value.toRadixString(16).padLeft(2, '0')).join()}';

  Future<void> close() async {
    _stopped = true;
    for (final active in _active.values) {
      active.cancelRequested = true;
      active.session?.cancel();
    }
    await _notifications.close();
  }

  /// Completes once no run occupies the slot and the durable queue is empty.
  /// Used by the scheduler tests and by graceful shutdown; never on the hot
  /// path, so an idle broker returns immediately.
  Future<void> idle() async {
    while (!_stopped) {
      final queued = await _database.query(
        "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued'",
      );
      if (_active.isEmpty && (queued.single['n'] as int) == 0) return;
      final waiter = Completer<void>();
      _idleWaiters.add(waiter);
      await waiter.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {},
      );
    }
  }

  void _signalIdle() {
    if (_active.isNotEmpty || _idleWaiters.isEmpty) return;
    final waiters = List<Completer<void>>.of(_idleWaiters);
    _idleWaiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<bool> handleAccepted(StoredMessage incoming) async {
    if (_stopped) return false;
    // The durable queue is rebuilt before any new admission, even when the
    // host never called start(): a run that had already started is failed
    // closed first and only queued runs resume.
    await recover();
    final existing = await _database.query(
      'SELECT id FROM agent_runs WHERE source_message_id=?',
      [incoming.messageId],
    );
    if (existing.isNotEmpty) return true;
    final source = await _loadSource(incoming);
    if (source == null) return false;
    final policyResult = await _policyStore.read(
      ownerId: source.ownerAccountId,
      ai: AiId.parse(source.aiProfileId),
    );
    if (policyResult.isErr ||
        !policyResult.value.enabled ||
        policyResult.value.scenarios[AgentScenario.privateChat] != true) {
      return false;
    }
    final policy = policyResult.value;
    final id = _id('ar');
    final now = _clock.now().toUtc();
    final (owned, active) = await _serialized(
      () => _admitRun(id, incoming, source, policy, now),
    );
    if (!owned) return false;
    if (active == null) return true; // durably queued, or queue-full rejection
    await _runActive(active);
    return true;
  }

  /// Slot admission under the scheduling lock: either start immediately, queue
  /// durably in arrival order, or reject when the durable queue is full.
  Future<(bool, _ActiveRun?)> _admitRun(
    String id,
    StoredMessage incoming,
    _AgentSource source,
    AgentPolicy policy,
    DateTime now,
  ) async {
    if (_stopped) return (false, null);
    final queuedRows = await _database.query(
      "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued'",
    );
    final queuedCount = queuedRows.single['n'] as int;
    if (queuedCount >= agentMaxQueuedRuns) {
      await _rejectQueuedRun(id, incoming, source, policy, now);
      return (true, null);
    }
    final busy = _active.isNotEmpty || queuedCount > 0;
    final active = _ActiveRun(id, incoming, source, policy, now);
    var executionLeaseLost = false;
    try {
      await _database.transaction((tx) async {
        // R3/G7 PR2: the claim re-checks the execution right in the same
        // transaction that writes the run row. A frozen or stale lease (the
        // right moved to another side) refuses this claim with zero writes.
        final lease = _executionLease;
        if (lease != null) {
          try {
            await lease.assertExecutableInTx(
              tx,
              source.ownerAccountId,
              source.aiProfileId,
              executionHolderId,
            );
          } on AgentExecutionLeaseDenied {
            executionLeaseLost = true;
            return;
          }
        }
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(queue_seq),0)+1 AS next FROM agent_runs',
        );
        await tx.execute(
          '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at,queue_seq
) VALUES(?,?,?,?,?,?,?,?,0,?,?,?)
''',
          [
            id,
            source.ownerAccountId,
            source.aiProfileId,
            source.aiAccountId,
            source.conversationId,
            incoming.messageId,
            busy ? 'queued' : 'running',
            policy.revision,
            now.toIso8601String(),
            now.toIso8601String(),
            seqRows.single['next'] as int,
          ],
        );
        if (busy) {
          final positionRows = await tx.query(
            "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued'",
          );
          final position = positionRows.single['n'] as int;
          await _insertEvent(tx, id, 1, 'run_queued', {
            'position': position,
          }, now);
          await SqliteAuditLog.recordInTransaction(
            tx,
            AuditEntry(
              at: now,
              actorId: source.ownerAccountId,
              action: 'agent.run.queued',
              targetKind: 'agent_run',
              targetId: id,
              meta: {'position': position},
            ),
          );
        } else {
          await _insertEvent(tx, id, 1, 'run_started', {
            'aiId': source.aiProfileId,
            'conversationId': source.conversationId,
            'sourceMessageId': incoming.messageId,
            'policyRevision': policy.revision,
          }, now);
          await SqliteAuditLog.recordInTransaction(
            tx,
            AuditEntry(
              at: now,
              actorId: source.ownerAccountId,
              action: 'agent.run.started',
              targetKind: 'agent_run',
              targetId: id,
              meta: {'policyRevision': policy.revision},
            ),
          );
        }
      });
    } catch (_) {
      final duplicate = await _database.query(
        'SELECT id FROM agent_runs WHERE source_message_id=?',
        [incoming.messageId],
      );
      return (duplicate.isNotEmpty, null);
    }
    if (executionLeaseLost) {
      // The execution right moved away (frozen / stale generation / other
      // holder): this claim never happened, no run row was written and the
      // message stays unhandled by the agent (fail closed, no fallback run).
      return (false, null);
    }
    _notifications.add(id);
    if (busy) return (true, null);
    _active[id] = active;
    active.hooks = _hooks(active);
    return (true, active);
  }

  /// A full durable queue is a capacity rejection, never a silent drop: the run
  /// is recorded as failed with a fixed neutral code and the owner still gets a
  /// plain reply. No model call or workspace stack is created.
  Future<void> _rejectQueuedRun(
    String id,
    StoredMessage incoming,
    _AgentSource source,
    AgentPolicy policy,
    DateTime now,
  ) async {
    await _database.transaction((tx) async {
      final seqRows = await tx.query(
        'SELECT COALESCE(MAX(queue_seq),0)+1 AS next FROM agent_runs',
      );
      await tx.execute(
        '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,error_code,created_at,updated_at,completed_at,queue_seq
) VALUES(?,?,?,?,?,?,'failed',?,0,?,?,?,?,?)
''',
        [
          id,
          source.ownerAccountId,
          source.aiProfileId,
          source.aiAccountId,
          source.conversationId,
          incoming.messageId,
          policy.revision,
          agentQueueFullErrorCode,
          now.toIso8601String(),
          now.toIso8601String(),
          now.toIso8601String(),
          seqRows.single['next'] as int,
        ],
      );
      await _insertEvent(tx, id, 1, 'run_failed', {
        'errorCode': agentQueueFullErrorCode,
        'toolsExecuted': 0,
        'fallback': true,
      }, now);
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: source.ownerAccountId,
          action: 'agent.run.failed',
          targetKind: 'agent_run',
          targetId: id,
          meta: {'errorCode': agentQueueFullErrorCode, 'toolsExecuted': 0},
        ),
      );
    });
    _notifications.add(id);
    try {
      await _fallback(incoming, '当前排队任务已满，本条消息未进入 Agent 队列，请稍后重试；已改用普通回复。');
    } catch (_) {
      // The original accepted message remains durable; no unsafe retry.
    }
  }

  AgentRunHooks _hooks(_ActiveRun active) => AgentRunHooks(
    emit: (type, payload) => _emit(active, type, payload),
    requestApproval: (prompt) => _requestApproval(active, prompt),
    readPolicy: () => _freshPolicy(active),
    isSessionAllowed: (tool) => active.sessionAllowed.contains(tool),
    isCancellationRequested: () => active.cancelRequested,
  );

  /// Fires one due schedule occurrence through the same admission path as a
  /// chat run.
  ///
  /// The occurrence is identified by [AgentScheduledRun.occurrenceSourceId],
  /// which is written to the UNIQUE `agent_runs.source_message_id` column: one
  /// due time can therefore start at most one run, across restarts as well.
  /// [run] is also the structural constraint the supervisor registers tools
  /// against, so a scheduled run can only ever expose read-tier tools.
  Future<AgentScheduledAdmission> admitScheduled(
    AgentSchedule schedule,
    AgentScheduledRun run,
  ) async {
    if (_stopped) {
      return const AgentScheduledAdmission(
        AgentScheduledLaunchState.rejected,
        errorCode: 'host_stopped',
      );
    }
    await recover();
    final AiId ai;
    try {
      ai = AiId.parse(schedule.aiId);
    } on FormatException {
      return _rejectScheduled(schedule, run, 'schedule_invalid');
    }
    final policyResult = await _policyStore.read(
      ownerId: schedule.ownerId,
      ai: ai,
    );
    if (policyResult.isErr ||
        !policyResult.value.enabled ||
        policyResult.value.scenarios[AgentScenario.privateChat] != true) {
      return _rejectScheduled(schedule, run, 'policy_revoked');
    }
    final live = policyResult.value;
    final now = _clock.now().toUtc();
    final source = _AgentSource(
      ownerAccountId: schedule.ownerId,
      aiProfileId: schedule.aiId,
      aiAccountId: schedule.aiAccountId,
      conversationId: run.sentinelConversationId,
      sourceMessageId: run.occurrenceSourceId,
      text: schedule.prompt,
    );
    final id = _id('ar');
    final (state, active, rejectCode) = await _serialized(
      () => _admitScheduledLocked(id, run, source, live, now),
    );
    if (state == AgentScheduledLaunchState.skipped) {
      // The scanned occurrence was not claimed: nothing was written and no
      // model call may happen. The scheduler owns the visible audit trace.
      return AgentScheduledAdmission.skipped(rejectCode ?? 'schedule_skipped');
    }
    if (state == AgentScheduledLaunchState.duplicate) {
      return const AgentScheduledAdmission.duplicate();
    }
    if (state == AgentScheduledLaunchState.rejected) {
      return _rejectScheduled(schedule, run, rejectCode ?? 'admission_failed');
    }
    // The schedule's durable "this is my latest run" pointer is written BEFORE
    // the run executes, so the terminal status below always lands on it.
    await _schedules?.declareRun(
      id: schedule.id,
      runId: id,
      status: state == AgentScheduledLaunchState.queued
          ? AgentRunStatus.queued.wire
          : AgentRunStatus.running.wire,
    );
    await _auditSchedule(
      schedule.ownerId,
      'agent.schedule.fired',
      schedule.id,
      id,
      {
        'occurrenceAt': run.occurrenceAt.toUtc().toIso8601String(),
        'state': state.name,
        'allowedTools': run.allowedToolIds.length,
      },
    );
    if (active == null) {
      return AgentScheduledAdmission(
        AgentScheduledLaunchState.queued,
        runId: id,
      );
    }
    await _runActive(active);
    return AgentScheduledAdmission(
      AgentScheduledLaunchState.started,
      runId: id,
    );
  }

  /// Slot admission for a scheduled occurrence under the scheduling lock,
  /// mirroring [_admitRun]: start, queue durably, or report the duplicate.
  Future<(AgentScheduledLaunchState, _ActiveRun?, String?)>
  _admitScheduledLocked(
    String id,
    AgentScheduledRun run,
    _AgentSource source,
    AgentPolicy live,
    DateTime now,
  ) async {
    if (_stopped) {
      return (AgentScheduledLaunchState.rejected, null, 'host_stopped');
    }
    final policy = live.copyWith(budgets: run.caps.clampBudgets(live.budgets));
    // Structural read-tier gate: [run] already intersected the stored allowlist
    // with the read tier, so an empty set means this schedule may use no tool
    // at all. It fails visibly instead of paying for a model call that can only
    // refuse. (A schedule whose families are merely disarmed by the live policy
    // is caught by the supervisor, which knows the capability mapping.)
    if (run.allowedToolIds.isEmpty) {
      return (
        AgentScheduledLaunchState.rejected,
        null,
        'scheduled_no_read_tools',
      );
    }
    final queuedRows = await _database.query(
      "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued'",
    );
    final queuedCount = queuedRows.single['n'] as int;
    if (queuedCount >= agentMaxQueuedRuns) {
      return (
        AgentScheduledLaunchState.rejected,
        null,
        agentQueueFullErrorCode,
      );
    }
    final busy = _active.isNotEmpty || queuedCount > 0;
    final active = _ActiveRun(id, null, source, policy, now, scheduled: run);
    var duplicate = false;
    String? claimLost;
    try {
      await _database.transaction((tx) async {
        // P1-05: the occurrence is claimed against the LIVE schedule row in the
        // same transaction that writes the run row. The due scan snapshot is
        // not authority: the scheduler awaits a whole batch one run at a time,
        // so the owner can disable (or re-arm) this schedule while an earlier
        // occurrence of the same batch still occupies the slot.
        final existing = await tx.query(
          'SELECT id FROM agent_runs WHERE source_message_id=?',
          [source.sourceMessageId],
        );
        if (existing.isNotEmpty) {
          duplicate = true;
          return;
        }
        final occurrence = run.occurrenceAt.toUtc().toIso8601String();
        final armedRows = await tx.query(
          'SELECT enabled,due_at,consumed_occurrence_at,generation FROM agent_schedules '
          'WHERE id=?',
          [run.scheduleId],
        );
        if (armedRows.isEmpty) {
          claimLost = 'schedule_unavailable';
          return;
        }
        final armed = armedRows.single;
        final dueAt = armed['due_at'];
        if (dueAt != occurrence) {
          // Re-armed to another instant: this batch's occurrence is stale and
          // the schedule now owns a different slot.
          claimLost = 'schedule_rescheduled';
          return;
        }
        // `enabled = 0` is a manual stop, EXCEPT for an exhausted one-off: its
        // own consumption disables it (`consumed_occurrence_at`), and a queued
        // run of that occurrence must still start. Same distinction as the
        // queued path in [_startQueuedScheduled].
        if (armed['enabled'] != 1 &&
            armed['consumed_occurrence_at'] != occurrence) {
          claimLost = 'schedule_disabled';
          return;
        }
        // Generation fence (R3/G5): even when a frozen-clock re-arm leaves the
        // due instant and enabled flag unchanged, the scanned occurrence
        // belongs to the older owner intent and must not start. A plain
        // disable keeps `schedule_disabled` above; only a still-enabled or
        // re-armed row reaches this check.
        final generation = armed['generation'] as int? ?? 1;
        if (generation != run.scheduleGeneration) {
          claimLost = 'schedule_rescheduled';
          return;
        }
        // Execution-right fence (R3/G7 PR2): when a lease is provisioned for
        // this (owner, ai), the claim re-checks holder + generation in the
        // same transaction that writes the run row. A frozen or stale lease
        // refuses with zero writes, like every other claimLost above.
        final lease = _executionLease;
        if (lease != null) {
          try {
            await lease.assertExecutableInTx(
              tx,
              source.ownerAccountId,
              source.aiProfileId,
              executionHolderId,
            );
          } on AgentExecutionLeaseDenied {
            claimLost = 'execution_lease_stale';
            return;
          }
        }
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(queue_seq),0)+1 AS next FROM agent_runs',
        );
        await tx.execute(
          '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at,queue_seq,origin,schedule_id,
 schedule_generation
) VALUES(?,?,?,?,?,?,?,?,0,?,?,?,'scheduled',?,?)
''',
          [
            id,
            source.ownerAccountId,
            source.aiProfileId,
            source.aiAccountId,
            source.conversationId,
            source.sourceMessageId,
            busy ? 'queued' : 'running',
            policy.revision,
            now.toIso8601String(),
            now.toIso8601String(),
            seqRows.single['next'] as int,
            run.scheduleId,
            run.scheduleGeneration,
          ],
        );
        await _insertEvent(tx, id, 1, busy ? 'run_queued' : 'run_started', {
          'aiId': source.aiProfileId,
          'scheduleId': run.scheduleId,
          'origin': 'scheduled',
          'policyRevision': policy.revision,
          'tools': run.allowedToolIds.toList()..sort(),
        }, now);
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: source.ownerAccountId,
            action: busy ? 'agent.run.queued' : 'agent.run.started',
            targetKind: 'agent_run',
            targetId: id,
            meta: {
              'policyRevision': policy.revision,
              'scheduleId': run.scheduleId,
              'origin': 'scheduled',
            },
          ),
        );
      });
    } catch (_) {
      final existing = await _database.query(
        'SELECT id FROM agent_runs WHERE source_message_id=?',
        [source.sourceMessageId],
      );
      if (existing.isNotEmpty) {
        return (AgentScheduledLaunchState.duplicate, null, null);
      }
      return (AgentScheduledLaunchState.rejected, null, 'admission_failed');
    }
    if (duplicate) return (AgentScheduledLaunchState.duplicate, null, null);
    if (claimLost != null) {
      return (AgentScheduledLaunchState.skipped, null, claimLost);
    }
    _notifications.add(id);
    if (busy) return (AgentScheduledLaunchState.queued, null, null);
    _active[id] = active;
    active.hooks = _hooks(active);
    return (AgentScheduledLaunchState.started, active, null);
  }

  /// A refused occurrence is never a silent drop: a failed run row (which is
  /// also the idempotency claim), a `run_failed` event and two audit rows make
  /// it visible, and the schedule's `last_status` follows.
  Future<AgentScheduledAdmission> _rejectScheduled(
    AgentSchedule schedule,
    AgentScheduledRun run,
    String rawCode,
  ) async {
    final code = RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(rawCode)
        ? rawCode
        : 'admission_failed';
    final now = _clock.now().toUtc();
    final id = _id('ar');
    var claimed = false;
    try {
      await _database.transaction((tx) async {
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(queue_seq),0)+1 AS next FROM agent_runs',
        );
        await tx.execute(
          '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,error_code,created_at,updated_at,completed_at,
 queue_seq,origin,schedule_id
) VALUES(?,?,?,?,?,?,'failed',?,0,?,?,?,?,?,'scheduled',?)
''',
          [
            id,
            schedule.ownerId,
            schedule.aiId,
            schedule.aiAccountId,
            run.sentinelConversationId,
            run.occurrenceSourceId,
            0,
            code,
            now.toIso8601String(),
            now.toIso8601String(),
            now.toIso8601String(),
            seqRows.single['next'] as int,
            run.scheduleId,
          ],
        );
        await _insertEvent(tx, id, 1, 'run_failed', {
          'errorCode': code,
          'toolsExecuted': 0,
          'fallback': false,
          'scheduleId': run.scheduleId,
        }, now);
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: schedule.ownerId,
            action: 'agent.run.failed',
            targetKind: 'agent_run',
            targetId: id,
            meta: {
              'errorCode': code,
              'toolsExecuted': 0,
              'scheduleId': run.scheduleId,
            },
          ),
        );
      });
      claimed = true;
    } catch (_) {
      final existing = await _database.query(
        'SELECT id FROM agent_runs WHERE source_message_id=?',
        [run.occurrenceSourceId],
      );
      if (existing.isNotEmpty) {
        return const AgentScheduledAdmission.duplicate();
      }
    }
    if (!claimed) {
      return AgentScheduledAdmission(
        AgentScheduledLaunchState.rejected,
        errorCode: code,
      );
    }
    await _schedules?.declareRun(
      id: schedule.id,
      runId: id,
      status: AgentRunStatus.failed.wire,
    );
    await _auditSchedule(
      schedule.ownerId,
      'agent.schedule.failed',
      schedule.id,
      id,
      {
        'errorCode': code,
        'occurrenceAt': run.occurrenceAt.toUtc().toIso8601String(),
      },
    );
    _notifications.add(id);
    return AgentScheduledAdmission(
      AgentScheduledLaunchState.rejected,
      runId: id,
      errorCode: code,
    );
  }

  /// R3/T1: captures the run's immutable time/authorization evidence at the
  /// run's start instant. The triggering message gives the latest message time
  /// and exclusive history cutoff; the active policy revision is the
  /// authorization version; the explicit budget offset is the only local-time
  /// source. Any missing/legacy evidence stays unknown.
  Future<RequestTimeSnapshot> _timeSnapshotFor(_ActiveRun active) async {
    int? offset;
    try {
      offset = await readExplicitUtcOffset(
        _database,
        ownerId: active.source.ownerAccountId,
        ai: AiId.parse(active.source.aiProfileId),
      );
    } catch (_) {
      offset = null;
    }
    final incoming = active.incoming;
    return _requestClock.captureAt(
      active.startedAt,
      RequestTimeInputs(
        scope: active.source.conversationId,
        requestId: active.id,
        utcOffsetMinutes: offset,
        historyCutoffSeq: incoming?.seq,
        lastMessageAtUtc: incoming?.sentAt,
        authorizationVersion: active.policy.revision,
        authorizationSource: 'agent_policy',
      ),
    );
  }

  Future<AgentRunLaunch> _launchFor(_ActiveRun active) async => AgentRunLaunch(
    id: active.id,
    ownerId: active.source.ownerAccountId,
    ai: AiId.parse(active.source.aiProfileId),
    aiAccountId: active.source.aiAccountId,
    conversationId: active.source.conversationId,
    sourceMessageId: active.source.sourceMessageId,
    text: active.source.text,
    policy: active.policy,
    startedAt: active.startedAt,
    hooks: active.hooks,
    scheduled: active.scheduled,
    timeSnapshot: await _timeSnapshotFor(active),
  );

  /// Runs one admitted session to completion and ALWAYS releases the slot, so a
  /// later queued run can start on every terminal path (end, cancel, error).
  Future<void> _runActive(_ActiveRun active) async {
    try {
      final session = await _sessionFactory(await _launchFor(active));
      active.session = session;
      if (active.cancelRequested) session.cancel();
      await _execute(active, session);
    } catch (_) {
      await _fail(active, 'internal');
    } finally {
      for (final pending in active.approvals.values) {
        pending.timer?.cancel();
        if (!pending.completer.isCompleted) {
          pending.completer.complete(AgentApprovalDecision.deny);
        }
      }
      _active.remove(active.id);
      await _pumpQueue();
      _signalIdle();
    }
  }

  Future<void> _pumpQueue() => _serialized(_pumpQueueLocked);

  /// Starts the next durably queued run(s) up to the slot capacity. Must run
  /// under the scheduling lock; the session itself runs outside it.
  ///
  /// A queued row that cannot start — its source message is gone or recalled,
  /// its capability was switched off, or it was claimed/cancelled concurrently —
  /// is failed closed and leaves the queue. The pump therefore keeps taking the
  /// head until it fills the slot or drains the queue: stopping after one row
  /// would strand every run behind a head that fails before it starts, because
  /// nothing else pumps an empty slot. Each pass consumes exactly one row, and
  /// an unchanged head stops the loop defensively.
  Future<void> _pumpQueueLocked() async {
    String? lastHead;
    while (!_stopped && _active.isEmpty) {
      final rows = await _database.query(
        "SELECT * FROM agent_runs WHERE status='queued' ORDER BY queue_seq, id "
        'LIMIT ?',
        [agentRunCapacity],
      );
      if (rows.isEmpty) return;
      final head = rows.single['id'] as String;
      if (head == lastHead) return;
      lastHead = head;
      await _startQueued(rows.single);
    }
  }

  /// Claims and starts one queued run, keeping its original launch identity so
  /// model resolution still uses the submitting AI's binding.
  Future<void> _startQueued(Map<String, Object?> row) async {
    final id = row['id'] as String;
    final ownerId = row['owner_id'] as String;
    final aiId = row['ai_id'] as String;
    final aiAccountId = row['ai_account_id'] as String;
    final conversationId = row['conversation_id'] as String;
    final sourceMessageId = row['source_message_id'] as String;
    final now = _clock.now().toUtc();
    if (row['origin'] == 'scheduled') {
      await _startQueuedScheduled(
        id: id,
        ownerId: ownerId,
        aiId: aiId,
        aiAccountId: aiAccountId,
        conversationId: conversationId,
        sourceMessageId: sourceMessageId,
        scheduleId: row['schedule_id'] as String?,
        scheduleGeneration: row['schedule_generation'] as int?,
        now: now,
      );
      return;
    }
    final messageResult = await _messages.read(
      conversationId: conversationId,
      messageId: sourceMessageId,
    );
    if (messageResult.isErr) {
      await _failQueued(id, ownerId, 'source_unavailable', now);
      return;
    }

    final message = messageResult.value;
    final body = message.body;
    if (message.kind != MessageKind.text ||
        body['recalled'] == true ||
        body['text'] is! String ||
        (body['text'] as String).trim().isEmpty) {
      await _failQueued(id, ownerId, 'source_unavailable', now);
      return;
    }
    final policyResult = await _policyStore.read(
      ownerId: ownerId,
      ai: AiId.parse(aiId),
    );
    if (policyResult.isErr ||
        !policyResult.value.enabled ||
        policyResult.value.scenarios[AgentScenario.privateChat] != true) {
      await _failQueued(id, ownerId, 'policy_revoked', now);
      return;
    }
    final source = _AgentSource(
      ownerAccountId: ownerId,
      aiProfileId: aiId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      sourceMessageId: sourceMessageId,
      text: body['text'] as String,
    );
    final active = _ActiveRun(id, message, source, policyResult.value, now);
    try {
      await _database.transaction((tx) async {
        final updated = await tx.execute(
          "UPDATE agent_runs SET status='running',updated_at=?,error_code=NULL "
          "WHERE id=? AND status='queued'",
          [now.toIso8601String(), id],
        );
        if (updated != 1) throw StateError('Queued run already claimed');
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
          [id],
        );
        await _insertEvent(
          tx,
          id,
          seqRows.single['next'] as int,
          'run_started',
          {
            'aiId': aiId,
            'conversationId': conversationId,
            'sourceMessageId': sourceMessageId,
            'policyRevision': policyResult.value.revision,
          },
          now,
        );
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: ownerId,
            action: 'agent.run.started',
            targetKind: 'agent_run',
            targetId: id,
            meta: {'policyRevision': policyResult.value.revision},
          ),
        );
      });
    } catch (_) {
      // Claimed or cancelled concurrently: nothing to run.
      return;
    }
    _active[id] = active;
    active.hooks = _hooks(active);
    _notifications.add(id);
    unawaited(_runActive(active));
  }

  /// Resumes one durably queued scheduled occurrence. The prompt, the
  /// read-tier constraints and the delivery toggle are re-read from the
  /// schedule, so it runs with what the owner has armed now, never with stale
  /// permissions.
  ///
  /// An EXHAUSTED one-off is the one exception: it auto-disables itself when
  /// its occurrence is consumed ([AgentSchedule.consumed]), and its queued run
  /// must still start — otherwise queueing a one-off behind a busy slot would
  /// silently lose it. Only the owner switching an armed schedule off fails
  /// closed. Every failure path records the schedule outcome and one
  /// `agent.schedule.failed` audit row, never only a run-level failure.
  ///
  /// R3/G5: the run must still belong to the live schedule GENERATION it was
  /// claimed under. An owner disable/re-arm (改期) or explicit reschedule is a
  /// new generation, so a queued occurrence from the old slot fails closed as
  /// `schedule_rescheduled` (a plain disable keeps the existing
  /// `schedule_disabled` code). `markFired` advancing the slot does NOT bump
  /// the generation, so an untouched queued run still starts.
  Future<void> _startQueuedScheduled({
    required String id,
    required String ownerId,
    required String aiId,
    required String aiAccountId,
    required String conversationId,
    required String sourceMessageId,
    required String? scheduleId,
    required int? scheduleGeneration,
    required DateTime now,
  }) async {
    final store = _schedules;
    final occurrence = _scheduledOccurrence(sourceMessageId);
    if (store == null || scheduleId == null || occurrence == null) {
      await _failQueued(
        id,
        ownerId,
        'schedule_unavailable',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    final AgentSchedule schedule;
    try {
      final read = await store.read(ownerId: ownerId, id: scheduleId);
      if (read.isErr) {
        await _failQueued(
          id,
          ownerId,
          'schedule_unavailable',
          now,
          scheduleId: scheduleId,
        );
        return;
      }
      schedule = read.value;
    } catch (_) {
      await _failQueued(
        id,
        ownerId,
        'schedule_unavailable',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    if (!schedule.enabled && !schedule.consumed(occurrence)) {
      await _failQueued(
        id,
        ownerId,
        'schedule_disabled',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    if (scheduleGeneration == null ||
        scheduleGeneration != schedule.generation) {
      // The occurrence was claimed under an older owner intent: disable/re-arm
      // or explicit reschedule moved the schedule on, so this old slot never
      // starts. Re-arming a one-off keeps its consumed marker but is still a
      // different generation, so the queued old occurrence stays fenced.
      await _failQueued(
        id,
        ownerId,
        'schedule_rescheduled',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    // Execution-right fence (R3/G7 PR2): a queued run must still hold the
    // right when it actually starts. A frozen or stale lease fails closed
    // before any model call; the queued run is failed, never silently started.
    final lease = _executionLease;
    if (lease != null) {
      try {
        await lease.assertExecutable(ownerId, aiId, executionHolderId);
      } on AgentExecutionLeaseDenied {
        await _failQueued(
          id,
          ownerId,
          'execution_lease_stale',
          now,
          scheduleId: scheduleId,
        );
        return;
      }
    }
    final AiId ai;
    try {
      ai = AiId.parse(aiId);
    } on FormatException {
      await _failQueued(
        id,
        ownerId,
        'schedule_unavailable',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    final policyResult = await _policyStore.read(ownerId: ownerId, ai: ai);
    if (policyResult.isErr ||
        !policyResult.value.enabled ||
        policyResult.value.scenarios[AgentScenario.privateChat] != true) {
      await _failQueued(
        id,
        ownerId,
        'policy_revoked',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    final run = schedule.runFor(occurrence);
    if (run.allowedToolIds.isEmpty) {
      await _failQueued(
        id,
        ownerId,
        'scheduled_no_read_tools',
        now,
        scheduleId: scheduleId,
      );
      return;
    }
    final live = policyResult.value;
    final source = _AgentSource(
      ownerAccountId: ownerId,
      aiProfileId: aiId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      sourceMessageId: sourceMessageId,
      text: schedule.prompt,
    );
    final active = _ActiveRun(
      id,
      null,
      source,
      live.copyWith(budgets: run.caps.clampBudgets(live.budgets)),
      now,
      scheduled: run,
    );
    String? claimLost;
    try {
      await _database.transaction((tx) async {
        // R3/G5: recheck the live schedule inside the claim transaction. The
        // read above happens before the scheduling lock, so the owner could
        // have stopped, re-armed or rescheduled the schedule in between; the
        // locked occurrence must never start under a stale generation.
        final liveRows = await tx.query(
          'SELECT enabled,due_at,consumed_occurrence_at,generation '
          'FROM agent_schedules WHERE id=?',
          [schedule.id],
        );
        if (liveRows.isEmpty) {
          claimLost = 'schedule_unavailable';
          return;
        }
        final liveRow = liveRows.single;
        final liveGeneration = liveRow['generation'] as int? ?? 1;
        if (liveRow['enabled'] != 1 &&
            liveRow['consumed_occurrence_at'] !=
                occurrence.toUtc().toIso8601String()) {
          claimLost = 'schedule_disabled';
          return;
        }
        if (liveGeneration != scheduleGeneration) {
          claimLost = 'schedule_rescheduled';
          return;
        }
        final updated = await tx.execute(
          "UPDATE agent_runs SET status='running',updated_at=?,error_code=NULL "
          "WHERE id=? AND status='queued'",
          [now.toIso8601String(), id],
        );
        if (updated != 1) throw StateError('Queued run already claimed');
        final seqRows = await tx.query(
          'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
          [id],
        );
        await _insertEvent(
          tx,
          id,
          seqRows.single['next'] as int,
          'run_started',
          {
            'aiId': aiId,
            'scheduleId': schedule.id,
            'origin': 'scheduled',
            'policyRevision': active.policy.revision,
            'tools': run.allowedToolIds.toList()..sort(),
          },
          now,
        );
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: ownerId,
            action: 'agent.run.started',
            targetKind: 'agent_run',
            targetId: id,
            meta: {
              'policyRevision': active.policy.revision,
              'scheduleId': schedule.id,
              'origin': 'scheduled',
            },
          ),
        );
      });
    } catch (_) {
      // Claimed or cancelled concurrently: nothing to run.
      return;
    }
    if (claimLost != null) {
      await _failQueued(id, ownerId, claimLost!, now, scheduleId: scheduleId);
      return;
    }
    _active[id] = active;
    active.hooks = _hooks(active);
    _notifications.add(id);
    unawaited(_runActive(active));
  }

  /// Fails a queued run closed and leaves the queue.
  ///
  /// A scheduled queue failure is also a SCHEDULE failure, so it is recorded on
  /// both surfaces in the same transaction: the schedule's `last_status` stops
  /// being `queued` (it becomes `failed`, guarded on the run this schedule
  /// started) and one `agent.schedule.failed` audit row is written. A run-level
  /// failure alone would leave the owner looking at a schedule that appears to
  /// still be waiting.
  Future<void> _failQueued(
    String id,
    String ownerId,
    String code,
    DateTime now, {
    String? scheduleId,
  }) async {
    final at = now.toIso8601String();
    await _database.transaction((tx) async {
      final updated = await tx.execute(
        "UPDATE agent_runs SET status='failed',error_code=?,completed_at=?,"
        "updated_at=? WHERE id=? AND status='queued'",
        [code, at, at, id],
      );
      if (updated != 1) return;
      final seqRows = await tx.query(
        'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
        [id],
      );
      await _insertEvent(tx, id, seqRows.single['next'] as int, 'run_failed', {
        'errorCode': code,
        'toolsExecuted': 0,
        'fallback': false,
      }, now);
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: 'agent.run.failed',
          targetKind: 'agent_run',
          targetId: id,
          meta: {
            'errorCode': code,
            'toolsExecuted': 0,
            'scheduleId': ?scheduleId,
          },
        ),
      );
      if (scheduleId == null) return;
      // Guarded on `last_run_id`: a newer occurrence already owning the
      // schedule row must never be relabelled by this stale run. The audit row
      // is written either way, because this run's failure is a fact.
      await tx.execute(
        "UPDATE agent_schedules SET last_status='failed',updated_at=? "
        'WHERE id=? AND last_run_id=?',
        [at, scheduleId, id],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: 'agent.schedule.failed',
          targetKind: 'agent_schedule',
          targetId: scheduleId,
          // Body-free: a neutral code, an id and a status, nothing else.
          meta: {'runId': id, 'errorCode': code, 'status': 'failed'},
        ),
      );
    });
    _notifications.add(id);
  }

  Future<void> _execute(_ActiveRun active, AgentRunSession session) async {
    final AgentRunOutcome outcome;
    try {
      outcome = await session.run();
    } catch (_) {
      await _fail(active, 'internal');
      return;
    }
    if (active.cancelRequested || outcome.status == AgentRunStatus.cancelled) {
      await _terminal(active, AgentRunStatus.cancelled);
      await _emit(active, 'run_cancelled', const {'reason': 'user_cancelled'});
      return;
    }
    if (outcome.status != AgentRunStatus.completed) {
      await _fail(active, outcome.errorCode ?? 'internal');
      return;
    }
    final answer = outcome.answer;
    final fresh = await _freshPolicy(active);
    if (fresh == null) {
      await _fail(active, 'policy_revoked');
      return;
    }
    if (answer == null || answer.trim().isEmpty) {
      await _fail(active, 'empty_answer');
      return;
    }
    if (active.scheduled != null) {
      // A scheduled run has no conversation write surface of its own: its
      // answer is kept encrypted on the run row. When (and only when) the
      // owner armed the schedule's delivery toggle, the same bounded answer is
      // also appended into the owner's own private direct conversation with
      // this AI — never a group, never another account, never externally.
      final scheduled = active.scheduled!;
      final bounded = _boundedAnswer(answer);
      await _database.execute(
        "UPDATE agent_runs SET scheduled_answer=? WHERE id=?",
        [
          _cipher.encrypt(bounded, aad: 'agent_run_answer:${active.id}'),
          active.id,
        ],
      );
      final delivery = scheduled.deliverToChat
          ? await _deliverScheduledAnswer(active, bounded)
          : null;
      await _terminal(active, AgentRunStatus.completed);
      await _audit(
        active.source.ownerAccountId,
        'agent.run.completed',
        active.id,
        {
          'toolsExecuted': active.toolsExecuted,
          'scheduleId': scheduled.scheduleId,
          'answerChars': answer.runes.length,
          'deliveryStatus': ?delivery?.status,
        },
      );
      final delivered = delivery?.messagePayload;
      if (delivered != null) {
        // The canonical row reaches the owner's live clients exactly like a
        // normal reply; a publisher failure never changes the stored message.
        try {
          publisher?.publishMessageEvent(delivered);
        } catch (_) {}
      }
      await _emit(active, 'run_completed', {
        'toolsExecuted': active.toolsExecuted,
        'answerChars': answer.runes.length,
        'scheduleId': scheduled.scheduleId,
        'deliveryStatus': ?delivery?.status,
        'finalMessageId': ?delivery?.messageId,
      });
      return;
    }
    // R3/G4b: when the injected store supports caller-owned transactions
    // (production SqliteMessageStore), the final answer, the run's terminal
    // state/final_message_id and the completion audit commit atomically.
    final txAppender = _messages is MessageTxAppender
        ? _messages as MessageTxAppender
        : null;
    if (txAppender != null) {
      final ({StoredMessage message, String finalMessageId})? result =
          await _database.transaction<
            ({StoredMessage message, String finalMessageId})?
          >((tx) async {
            final appended = await txAppender.appendInTransaction(
              tx,
              conversationId: active.source.conversationId,
              senderId: active.source.aiAccountId,
              clientMsgId: 'agent_${active.id}',
              kind: MessageKind.text,
              body: {
                'text': answer,
                'source': 'agent',
                'activityRefs': <String>[],
              },
              // R3 M1: the final answer registers only its index lane in the
              // same transaction; the broker publishes the canonical event
              // below and no accepted-message observer is re-entered.
              origin: MessageOrigin.agent,
            );
            if (appended.isErr) return null;
            final message = appended.value.message;
            final rows = await tx.query(
              'SELECT status, final_message_id FROM agent_runs WHERE id = ?',
              [active.id],
            );
            final existingFinal = rows.isEmpty
                ? null
                : rows.single['final_message_id'] as String?;
            final existingStatus = rows.isEmpty
                ? null
                : rows.single['status'] as String?;
            final alreadyCompleted =
                existingStatus == AgentRunStatus.completed.wire &&
                existingFinal != null;
            final effectiveFinalId = existingFinal ?? message.messageId;
            if (!alreadyCompleted) {
              final now = _clock.now().toUtc();
              final iso = now.toIso8601String();
              // COALESCE preserves an existing final_message_id: a repeated
              // finalization can never rebind a completed run to a new row.
              await tx.execute(
                '''
UPDATE agent_runs SET status = 'completed',
  final_message_id = COALESCE(final_message_id, ?),
  updated_at = ?, completed_at = COALESCE(completed_at, ?)
WHERE id = ?
''',
                [message.messageId, iso, iso, active.id],
              );
              await SqliteAuditLog.recordInTransaction(
                tx,
                AuditEntry(
                  at: now,
                  actorId: active.source.ownerAccountId,
                  action: 'agent.run.completed',
                  targetKind: 'agent_run',
                  targetId: active.id,
                  // Body-free: ids and counts only, never the answer text.
                  meta: {
                    'messageId': effectiveFinalId,
                    'toolsExecuted': active.toolsExecuted,
                  },
                ),
              );
            }
            return (message: message, finalMessageId: effectiveFinalId);
          });
      if (result == null) {
        await _fail(active, 'message_append_failed');
        return;
      }
      active.messageAppended = true;
      final message = result.message;
      try {
        publisher?.publishMessageEvent(message.toPayload());
      } catch (_) {}
      await _emit(active, 'run_completed', {
        'finalMessageId': result.finalMessageId,
        'toolsExecuted': active.toolsExecuted,
      });
      return;
    }
    // Legacy path for injected MessageStore doubles that are not
    // MessageTxAppender (custom test fakes): keep the previous behavior.
    final appended = await _messages.append(
      conversationId: active.source.conversationId,
      senderId: active.source.aiAccountId,
      clientMsgId: 'agent_${active.id}',
      kind: MessageKind.text,
      body: {'text': answer, 'source': 'agent', 'activityRefs': <String>[]},
    );
    if (appended.isErr) {
      await _fail(active, 'message_append_failed');
      return;
    }
    active.messageAppended = true;
    final message = appended.value.message;
    await _database.execute(
      '''
UPDATE agent_runs SET status='completed',final_message_id=?,updated_at=?,completed_at=?
WHERE id=?
''',
      [
        message.messageId,
        _clock.now().toUtc().toIso8601String(),
        _clock.now().toUtc().toIso8601String(),
        active.id,
      ],
    );
    await _audit(
      active.source.ownerAccountId,
      'agent.run.completed',
      active.id,
      {'messageId': message.messageId, 'toolsExecuted': active.toolsExecuted},
    );
    try {
      publisher?.publishMessageEvent(message.toPayload());
    } catch (_) {}
    await _emit(active, 'run_completed', {
      'finalMessageId': message.messageId,
      'toolsExecuted': active.toolsExecuted,
    });
  }

  /// Delivers one completed scheduled answer into the owner's own private chat
  /// with the same AI. Never throws: the delivery implementation records the
  /// run/schedule delivery status and one audit row, and a host without a
  /// delivery port records the same failure surfaces here.
  Future<AgentDeliveryReport> _deliverScheduledAnswer(
    _ActiveRun active,
    String answer,
  ) async {
    final scheduled = active.scheduled!;
    final delivery = _delivery;
    if (delivery == null) {
      await _recordDeliveryFailure(active, 'delivery_unavailable');
      return const AgentDeliveryReport.failed('delivery_unavailable');
    }
    try {
      return await delivery.deliver(
        runId: active.id,
        scheduleId: scheduled.scheduleId,
        ownerId: active.source.ownerAccountId,
        aiProfileId: active.source.aiProfileId,
        aiAccountId: active.source.aiAccountId,
        answer: answer,
      );
    } catch (_) {
      await _recordDeliveryFailure(active, 'delivery_internal');
      return const AgentDeliveryReport.failed('delivery_internal');
    }
  }

  /// Fallback failure recording for a host assembled without a delivery port.
  /// The P4-t1 surfaces are reused: the run row, the schedule row and one
  /// body-free audit row.
  Future<void> _recordDeliveryFailure(_ActiveRun active, String code) async {
    final scheduled = active.scheduled!;
    final now = _clock.now().toUtc().toIso8601String();
    try {
      await _database.execute(
        'UPDATE agent_runs SET scheduled_delivery_status=?,'
        'scheduled_delivery_error=?,updated_at=? WHERE id=?',
        [agentDeliveryFailed, code, now, active.id],
      );
      await _schedules?.markDelivery(
        id: scheduled.scheduleId,
        runId: active.id,
        status: agentDeliveryFailed,
      );
      await _auditSchedule(
        active.source.ownerAccountId,
        'agent.schedule.delivery_failed',
        scheduled.scheduleId,
        active.id,
        {'status': agentDeliveryFailed, 'errorCode': code},
      );
    } catch (_) {
      // Storage unavailable: the answer is still on the run row.
    }
  }

  Future<void> _fail(_ActiveRun active, String rawCode) async {
    if (active.terminal) return;
    final code = RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(rawCode)
        ? rawCode
        : 'internal';
    await _terminal(active, AgentRunStatus.failed, errorCode: code);
    await _emit(active, 'run_failed', {
      'errorCode': code,
      'toolsExecuted': active.toolsExecuted,
      'fallback': active.toolsExecuted == 0 && !active.messageAppended,
    });
    await _audit(active.source.ownerAccountId, 'agent.run.failed', active.id, {
      'errorCode': code,
      'toolsExecuted': active.toolsExecuted,
    });
    if (active.toolsExecuted == 0 &&
        !active.messageAppended &&
        active.incoming != null) {
      try {
        await _fallback(active.incoming!, 'Agent 运行失败，已改用普通回复；本次未执行任何工具。');
      } catch (_) {
        // The original accepted message remains durable; no unsafe retry.
      }
    }
  }

  Future<void> _terminal(
    _ActiveRun active,
    AgentRunStatus status, {
    String? errorCode,
  }) async {
    active.terminal = true;
    final now = _clock.now().toUtc().toIso8601String();
    await _database.execute(
      'UPDATE agent_runs SET status=?,error_code=?,updated_at=?,completed_at=? WHERE id=?',
      [status.wire, errorCode, now, now, active.id],
    );
    final scheduled = active.scheduled;
    if (scheduled == null) return;
    // The schedule row is the durable, owner-visible outcome: last_status is
    // the terminal run status, and every terminal path leaves an audit row.
    await _schedules?.markOutcome(
      id: scheduled.scheduleId,
      runId: active.id,
      status: status.wire,
    );
    await _auditSchedule(
      active.source.ownerAccountId,
      'agent.schedule.${status.wire}',
      scheduled.scheduleId,
      active.id,
      {
        'errorCode': ?errorCode,
        'toolsExecuted': active.toolsExecuted,
        'occurrenceAt': scheduled.occurrenceAt.toUtc().toIso8601String(),
      },
    );
  }

  Future<AgentPolicy?> _freshPolicy(_ActiveRun active) async {
    try {
      final result = await _policyStore.read(
        ownerId: active.source.ownerAccountId,
        ai: AiId.parse(active.source.aiProfileId),
      );
      if (result.isErr ||
          !result.value.enabled ||
          result.value.scenarios[AgentScenario.privateChat] != true) {
        return null;
      }
      final live = result.value;
      final scheduled = active.scheduled;
      if (scheduled == null) return live;
      // Rewriting the budgets here is what makes the per-run caps hold at every
      // later policy re-read inside the harness, not only at admission.
      return live.copyWith(budgets: scheduled.caps.clampBudgets(live.budgets));
    } catch (_) {
      return null;
    }
  }

  Future<AgentApprovalDecision> _requestApproval(
    _ActiveRun active,
    AgentApprovalPrompt prompt,
  ) async {
    // Unattended: no human can answer, so a scheduled run may never park a
    // pending approval. Deny before the row is written.
    if (active.scheduled != null) return AgentApprovalDecision.deny;
    if (active.cancelRequested || await _freshPolicy(active) == null) {
      return AgentApprovalDecision.deny;
    }
    final id = _id('ap');
    final now = _clock.now().toUtc();
    final expires = now.add(approvalTtl);
    final pending = _PendingApproval(prompt);
    active.approvals[id] = pending;
    await _database.transaction((tx) async {
      await tx.execute(
        '''
INSERT INTO agent_approvals(
 id,run_id,tool_call_id,tool_name,tier,arguments_summary,status,created_at,expires_at
) VALUES(?,?,?,?,?,?,'pending',?,?)
''',
        [
          id,
          active.id,
          prompt.callId,
          prompt.toolName,
          prompt.tier,
          _cipher.encrypt(
            _bounded(prompt.argumentsSummary),
            aad: 'agent_approval:$id',
          ),
          now.toIso8601String(),
          expires.toIso8601String(),
        ],
      );
      await tx.execute(
        "UPDATE agent_runs SET status='awaiting_approval',updated_at=? WHERE id=?",
        [now.toIso8601String(), active.id],
      );
    });
    final preview = prompt.preview == null
        ? null
        : _boundedPreview(prompt.preview!);
    await _emit(active, 'approval_requested', {
      'approvalId': id,
      'callId': prompt.callId,
      'toolName': prompt.toolName,
      // The row above keeps the harness tier; only the wire carries the
      // client tier name the switch centre can parse.
      'tier': clientApprovalTier(prompt.tier, prompt.toolName),
      'argumentsSummary': _bounded(prompt.argumentsSummary),
      'expiresAt': expires.toIso8601String(),
      // C1: the owner approves the write with its body in view. This field
      // exists ONLY on approval_requested; the encrypted approval row above,
      // the tool events and every audit row stay body-free.
      if (preview != null) 'preview': preview.text,
      if (preview != null)
        'previewTruncated': prompt.previewTruncated || preview.truncated,
    });
    pending.timer = Timer(approvalTtl, () {
      unawaited(_expireApproval(active.id, id));
    });
    final decision = await pending.completer.future;
    if (!active.cancelRequested && !active.terminal) {
      await _database.execute(
        "UPDATE agent_runs SET status='running',updated_at=? WHERE id=? AND status='awaiting_approval'",
        [_clock.now().toUtc().toIso8601String(), active.id],
      );
    }
    return decision;
  }

  @override
  Future<Result<void>> answerApproval({
    required String id,
    required String approvalId,
    required String ownerId,
    required AgentApprovalResponse decision,
  }) async {
    final state = await runState(id: id, ownerId: ownerId);
    if (state.isErr) return Err(state.failureOrNull!);
    final active = _active[id];
    final pending = active?.approvals[approvalId];
    if (active == null || pending == null || pending.completer.isCompleted) {
      return err(FailureCode.conflict, 'Approval is not pending');
    }
    final rows = await _database.query(
      "SELECT expires_at FROM agent_approvals WHERE id=? AND run_id=? AND status='pending'",
      [approvalId, id],
    );
    if (rows.isEmpty) {
      return err(FailureCode.conflict, 'Approval is not pending');
    }
    final expires = DateTime.tryParse(rows.single['expires_at'] as String);
    if (expires == null || !expires.isAfter(_clock.now().toUtc())) {
      await _expireApproval(id, approvalId);
      return const Ok(null);
    }
    final policy = await _freshPolicy(active);
    var allowed = decision != AgentApprovalResponse.deny && policy != null;
    if (policy?.grantFor(pending.prompt.toolName) == AgentToolGrant.deny) {
      allowed = false;
    }
    var response = AgentApprovalDecision.deny;
    var storedDecision = 'deny';
    if (allowed && decision == AgentApprovalResponse.once) {
      response = AgentApprovalDecision.once;
      storedDecision = 'once';
    } else if (allowed && decision == AgentApprovalResponse.always) {
      if (pending.prompt.tier == 'read') {
        final updated = await _policyStore.write(
          ownerId: ownerId,
          ai: AiId.parse(active.source.aiProfileId),
          expectedRevision: policy!.revision,
          policy: policy.copyWith(
            toolGrants: {pending.prompt.toolName: AgentToolGrant.always},
          ),
        );
        if (updated.isErr) return Err(updated.failureOrNull!);
        response = AgentApprovalDecision.always;
        storedDecision = 'always';
      } else {
        active.sessionAllowed.add(pending.prompt.toolName);
        response = AgentApprovalDecision.once;
        storedDecision = 'session-allow';
      }
    }
    await _resolveApproval(
      active,
      approvalId,
      allowed: allowed,
      response: response,
      decision: storedDecision,
      reason: allowed ? 'user' : 'user_denied',
    );
    return const Ok(null);
  }

  Future<void> _expireApproval(String runId, String approvalId) async {
    final active = _active[runId];
    final pending = active?.approvals[approvalId];
    if (active == null || pending == null || pending.completer.isCompleted) {
      return;
    }
    await _resolveApproval(
      active,
      approvalId,
      allowed: false,
      response: AgentApprovalDecision.deny,
      decision: 'deny',
      reason: 'timeout',
      expired: true,
    );
  }

  Future<void> _resolveApproval(
    _ActiveRun active,
    String approvalId, {
    required bool allowed,
    required AgentApprovalDecision response,
    required String decision,
    required String reason,
    bool expired = false,
  }) async {
    final pending = active.approvals[approvalId];
    if (pending == null || pending.completer.isCompleted) return;
    pending.timer?.cancel();
    final now = _clock.now().toUtc().toIso8601String();
    final updated = await _database.execute(
      '''
UPDATE agent_approvals SET status=?,decision=?,resolved_at=?
WHERE id=? AND run_id=? AND status='pending'
''',
      [
        allowed ? 'allowed' : (expired ? 'expired' : 'denied'),
        decision,
        now,
        approvalId,
        active.id,
      ],
    );
    if (updated != 1) return;
    await _emit(active, 'approval_resolved', {
      'approvalId': approvalId,
      'callId': pending.prompt.callId,
      'decision': decision,
      'reason': reason,
    });
    await _audit(
      active.source.ownerAccountId,
      'agent.approval.resolved',
      active.id,
      {
        'approvalId': approvalId,
        'toolName': pending.prompt.toolName,
        'decision': decision,
        'reason': reason,
        // C3 audit hygiene: the approval prompt keeps its bounded command
        // text (it is encrypted at rest in agent_approvals), while the
        // plaintext audit row only records its size.
        'argumentsChars': _bounded(pending.prompt.argumentsSummary).length,
      },
    );
    if (!pending.completer.isCompleted) pending.completer.complete(response);
  }

  @override
  Future<Result<AgentRunView>> cancel({
    required String id,
    required String ownerId,
  }) async {
    final state = await runState(id: id, ownerId: ownerId);
    if (state.isErr) return Err(state.failureOrNull!);
    if (state.value.status == AgentRunStatus.completed ||
        state.value.status == AgentRunStatus.failed ||
        state.value.status == AgentRunStatus.cancelled) {
      return state;
    }
    if (state.value.status == AgentRunStatus.queued) {
      // A queued run leaves the durable queue; the next queued run starts.
      final now = _clock.now().toUtc();
      await _serialized(() async {
        await _database.transaction((tx) async {
          final updated = await tx.execute(
            "UPDATE agent_runs SET status='cancelled',completed_at=?,updated_at=? "
            "WHERE id=? AND status='queued'",
            [now.toIso8601String(), now.toIso8601String(), id],
          );
          if (updated != 1) return;
          final seqRows = await tx.query(
            'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
            [id],
          );
          await _insertEvent(
            tx,
            id,
            seqRows.single['next'] as int,
            'run_cancelled',
            {'reason': 'user_cancelled'},
            now,
          );
        });
        _notifications.add(id);
      });
      await _pumpQueue();
      return runState(id: id, ownerId: ownerId);
    }
    final active = _active[id];
    if (active == null) {
      final now = _clock.now().toUtc().toIso8601String();
      await _database.execute(
        "UPDATE agent_runs SET status='cancelled',updated_at=?,completed_at=? WHERE id=?",
        [now, now, id],
      );
      return runState(id: id, ownerId: ownerId);
    }
    active.cancelRequested = true;
    for (final entry in active.approvals.entries.toList()) {
      if (!entry.value.completer.isCompleted) {
        await _resolveApproval(
          active,
          entry.key,
          allowed: false,
          response: AgentApprovalDecision.deny,
          decision: 'deny',
          reason: 'cancelled',
        );
      }
    }
    active.session?.cancel();
    return runState(id: id, ownerId: ownerId);
  }

  @override
  Future<Result<AgentRunView>> runState({
    required String id,
    required String ownerId,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM agent_runs WHERE id=? AND owner_id=?',
      [id, ownerId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Agent run not found');
    try {
      final row = rows.single;
      int? position;
      if (row['status'] == 'queued') {
        final count = await _database.query(
          "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued' "
          'AND queue_seq IS NOT NULL AND queue_seq <= ?',
          [row['queue_seq']],
        );
        position = count.single['n'] as int;
      }
      return Ok(_runView(row, queuePosition: position));
    } catch (_) {
      return err(FailureCode.internal, 'Agent run unavailable');
    }
  }

  @override
  Future<Result<List<AgentRunView>>> recentRuns({
    required String ownerId,
    String? aiId,
    int limit = 20,
  }) async {
    if (limit < 1 || limit > 50) {
      return err(FailureCode.invalidArgument, 'Invalid agent run limit');
    }
    if (aiId != null && !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(aiId)) {
      return err(FailureCode.invalidArgument, 'Invalid agent id');
    }
    // Uses the existing agent_runs_owner(owner_id, ai_id, created_at) index.
    final rows = aiId == null
        ? await _database.query(
            'SELECT * FROM agent_runs WHERE owner_id=? '
            'ORDER BY created_at DESC, id DESC LIMIT ?',
            [ownerId, limit],
          )
        : await _database.query(
            'SELECT * FROM agent_runs WHERE owner_id=? AND ai_id=? '
            'ORDER BY created_at DESC, id DESC LIMIT ?',
            [ownerId, aiId, limit],
          );
    try {
      // queuePosition is intentionally not projected here: the history list is
      // a single bounded query, and a queued run's live position is available
      // from runState. No body or event payload is ever read for this view.
      return Ok([for (final row in rows) _runView(row)]);
    } catch (_) {
      return err(FailureCode.internal, 'Agent runs unavailable');
    }
  }

  AgentRunView _runView(Map<String, Object?> row, {int? queuePosition}) =>
      AgentRunView(
        id: row['id'] as String,
        ownerId: row['owner_id'] as String,
        aiId: row['ai_id'] as String,
        aiAccountId: row['ai_account_id'] as String,
        conversationId: row['conversation_id'] as String,
        sourceMessageId: row['source_message_id'] as String,
        status: AgentRunStatus.values.singleWhere(
          (value) => value.wire == row['status'],
        ),
        policyRevision: row['policy_revision'] as int,
        toolsExecuted: row['tools_executed'] as int,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        errorCode: row['error_code'] as String?,
        finalMessageId: row['final_message_id'] as String?,
        completedAt: row['completed_at'] == null
            ? null
            : DateTime.parse(row['completed_at'] as String),
        queuePosition: queuePosition,
        deliveryStatus: row['scheduled_delivery_status'] as String?,
        deliveryErrorCode: row['scheduled_delivery_error'] as String?,
      );

  @override
  Future<Result<List<AgentEventView>>> events({
    required String id,
    required String ownerId,
    int after = 0,
  }) async {
    if (after < 0) {
      return err(FailureCode.invalidArgument, 'Invalid event cursor');
    }
    final owned = await _database.query(
      'SELECT id FROM agent_runs WHERE id=? AND owner_id=?',
      [id, ownerId],
    );
    if (owned.isEmpty) return err(FailureCode.notFound, 'Agent run not found');
    final rows = await _database.query(
      'SELECT seq,type,at,payload FROM agent_run_events WHERE run_id=? AND seq>? ORDER BY seq LIMIT 1000',
      [id, after],
    );
    try {
      return Ok([
        for (final row in rows)
          AgentEventView(
            seq: row['seq'] as int,
            type: row['type'] as String,
            runId: id,
            at: DateTime.parse(row['at'] as String),
            payload: _decryptEvent(
              id,
              row['seq'] as int,
              row['payload'] as String,
            ),
          ),
      ]);
    } catch (_) {
      return err(FailureCode.internal, 'Agent events unavailable');
    }
  }

  Map<String, Object?> _decryptEvent(String runId, int seq, String payload) {
    final plain = _cipher.decrypt(payload, aad: 'agent_event:$runId:$seq');
    if (plain.isErr) throw const FormatException('Event decryption failed');
    final decoded = jsonDecode(plain.value);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid event payload');
    }
    return decoded.cast<String, Object?>();
  }

  Future<void> _emit(
    _ActiveRun active,
    String type,
    Map<String, Object?> payload,
  ) async {
    const types = {
      'run_queued',
      'text_delta',
      'tool_requested',
      'tool_running',
      'tool_result',
      'approval_requested',
      'approval_resolved',
      'run_completed',
      'run_failed',
      'run_cancelled',
    };
    if (!types.contains(type)) throw ArgumentError('Unknown agent event type');
    final now = _clock.now().toUtc();
    late int sequence;
    await _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT COALESCE(MAX(seq),0)+1 AS next FROM agent_run_events WHERE run_id=?',
        [active.id],
      );
      sequence = rows.single['next'] as int;
      await _insertEvent(tx, active.id, sequence, type, payload, now);
      if (type == 'tool_running') {
        active.toolsExecuted++;
        await tx.execute(
          'UPDATE agent_runs SET tools_executed=tools_executed+1,updated_at=? WHERE id=?',
          [now.toIso8601String(), active.id],
        );
      }
      if (type.startsWith('tool_')) {
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: active.source.ownerAccountId,
            action: 'agent.$type',
            targetKind: 'agent_run',
            targetId: active.id,
            meta: _toolAuditMeta(payload),
          ),
        );
      }
    });
    _notifications.add(active.id);
  }

  Future<void> _insertEvent(
    Tx tx,
    String runId,
    int seq,
    String type,
    Map<String, Object?> payload,
    DateTime at,
  ) async {
    final safe = Map<String, Object?>.of(payload)
      ..remove('seq')
      ..remove('type')
      ..remove('runId')
      ..remove('at');
    final encoded = jsonEncode(safe);
    if (utf8.encode(encoded).length > 65536) {
      throw ArgumentError('Agent event payload too large');
    }
    await tx.execute(
      'INSERT INTO agent_run_events(run_id,seq,type,at,payload) VALUES(?,?,?,?,?)',
      [
        runId,
        seq,
        type,
        at.toIso8601String(),
        _cipher.encrypt(encoded, aad: 'agent_event:$runId:$seq'),
      ],
    );
  }

  Future<void> _audit(
    String actor,
    String action,
    String target,
    Map<String, Object?> meta,
  ) => SqliteAuditLog(_database).record(
    AuditEntry(
      at: _clock.now(),
      actorId: actor,
      action: action,
      targetKind: 'agent_run',
      targetId: target,
      meta: meta,
    ),
  );

  /// Schedule-scoped audit row: the durable, owner-visible outcome of a
  /// scheduled occurrence, keyed by the schedule and carrying the run id.
  /// Body-free by construction: callers pass counts and ids only.
  Future<void> _auditSchedule(
    String actor,
    String action,
    String scheduleId,
    String runId,
    Map<String, Object?> meta,
  ) => SqliteAuditLog(_database).record(
    AuditEntry(
      at: _clock.now(),
      actorId: actor,
      action: action,
      targetKind: 'agent_schedule',
      targetId: scheduleId,
      meta: {'runId': runId, ...meta},
    ),
  );

  Future<_AgentSource?> _loadSource(StoredMessage incoming) =>
      _database.transaction((tx) async {
        final grant = await OwnerAiDirectConsent.resolveInTx(
          tx,
          ownerAccountId: incoming.senderId,
          conversationId: incoming.conversationId,
        );
        if (grant == null) return null;
        final rows = await tx.query(
          '''
SELECT m.body FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE m.message_id=? AND m.conversation_id=? AND m.sender_id=? AND m.seq=?
 AND m.kind='text' AND m.recalled_at IS NULL
 AND s.owner_account_id=? AND s.ai_profile_id=? AND s.ai_account_id=?
 AND s.conversation_id=? AND s.grant_revision=?
 AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)
''',
          [
            incoming.messageId,
            grant.conversationId,
            grant.ownerAccountId,
            incoming.seq,
            grant.ownerAccountId,
            grant.aiProfileId,
            grant.aiAccountId,
            grant.conversationId,
            grant.revision,
          ],
        );
        if (rows.length != 1) return null;
        final plain = _cipher.decrypt(
          rows.single['body'] as String,
          aad: 'messages:body:${incoming.messageId}',
        );
        if (plain.isErr) return null;
        final body = jsonDecode(plain.value);
        if (body is! Map<String, dynamic> ||
            body.length != 1 ||
            body['text'] is! String ||
            (body['text'] as String).trim().isEmpty) {
          return null;
        }
        return _AgentSource(
          ownerAccountId: grant.ownerAccountId,
          aiProfileId: grant.aiProfileId,
          aiAccountId: grant.aiAccountId,
          conversationId: grant.conversationId,
          sourceMessageId: incoming.messageId,
          text: body['text'] as String,
        );
      });
}

/// The durable launch identity of one run. The queue never re-resolves a
/// different AI/model binding: a resumed run keeps exactly these ids.
final class _AgentSource {
  const _AgentSource({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.sourceMessageId,
    required this.text,
  });
  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final String sourceMessageId;
  final String text;
}

final class _ActiveRun {
  _ActiveRun(
    this.id,
    this.incoming,
    this.source,
    this.policy,
    this.startedAt, {
    this.scheduled,
  });
  final String id;

  /// Null for a scheduled run: it has no triggering message and therefore no
  /// plain-reply fallback.
  final StoredMessage? incoming;
  final _AgentSource source;
  final AgentPolicy policy;
  final DateTime startedAt;

  /// Non-null only for an unattended scheduled run.
  final AgentScheduledRun? scheduled;
  late AgentRunHooks hooks;
  AgentRunSession? session;
  final Map<String, _PendingApproval> approvals = {};
  final Set<String> sessionAllowed = {};
  bool cancelRequested = false;
  bool terminal = false;
  bool messageAppended = false;
  int toolsExecuted = 0;
}

final class _PendingApproval {
  _PendingApproval(this.prompt);
  final AgentApprovalPrompt prompt;
  final Completer<AgentApprovalDecision> completer = Completer();
  Timer? timer;
}

String _bounded(String value) {
  final runes = value.runes.toList();
  return String.fromCharCodes(runes.take(2048));
}

/// Rune cap of the answer a scheduled run stores encrypted on its run row. The
/// answer is never delivered to a conversation (a scheduled run is read-only),
/// so this is a bounded record, not a message body.
const int _scheduledAnswerCap = 8192;

String _boundedAnswer(String value) =>
    String.fromCharCodes(value.runes.take(_scheduledAnswerCap));

/// Recovers the due occurrence of a queued scheduled run from its synthetic
/// `source_message_id` (`scheduled:<scheduleId>:<occurrenceMs>`).
DateTime? _scheduledOccurrence(String sourceMessageId) {
  final parts = sourceMessageId.split(':');
  if (parts.length != 3 || parts.first != 'scheduled') return null;
  final millis = int.tryParse(parts[2]);
  if (millis == null) return null;
  return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
}

/// Rune cap of the owner-facing write preview. Mirrors
/// `agentAppToolPreviewCap` in agent_app_tools.dart; the broker stays
/// self-sufficient so a prompt built by any caller is bounded the same way.
const int _previewCap = 280;

final _previewControls = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

/// Server-side re-bound of the owner-facing write preview. The supervisor
/// already caps it; this keeps the wire bounded even if a future caller does
/// not: it strips the same control-character class the projector removes, caps
/// at the same rune count, and reports whether THIS bound cut the text.
({String text, bool truncated}) _boundedPreview(String value) {
  final cleaned = value.replaceAll(_previewControls, '');
  final runes = cleaned.runes.toList();
  if (runes.length <= _previewCap) return (text: cleaned, truncated: false);
  return (text: String.fromCharCodes(runes.take(_previewCap)), truncated: true);
}

/// Scalar-only audit metadata for one tool event (C3 audit hygiene).
///
/// The run event keeps its current bounded `argumentsSummary`/`resultSummary`
/// (the event payload is encrypted at rest), but the plaintext `audit_log.meta`
/// must stay body-free: for the built-in tools those summaries can carry shell
/// command text, file contents or write payloads, and for app/MCP tools they
/// can carry owner data. Only the bounded size of each summary is recorded.
Map<String, Object?> _toolAuditMeta(Map<String, Object?> payload) {
  final meta = <String, Object?>{
    'callId': ?payload['callId'],
    'toolName': ?payload['toolName'],
    'isError': ?payload['isError'],
  };
  if (payload['argumentsSummary'] case final String summary) {
    meta['argumentsChars'] = _bounded(summary).length;
  }
  if (payload['resultSummary'] case final String summary) {
    meta['resultChars'] = _bounded(summary).length;
  }
  return meta;
}
