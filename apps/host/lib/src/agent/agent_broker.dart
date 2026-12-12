import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../../message_event_publisher.dart';
import '../messages/message_store.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'agent_approval_tier.dart';
import 'agent_policy_store.dart';

enum AgentRunStatus {
  running('running'),
  awaitingApproval('awaiting_approval'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const AgentRunStatus(this.wire);
  final String wire;
}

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
    this.publisher,
    this.approvalTtl = const Duration(minutes: 2),
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _policyStore = policyStore,
       _messages = messages,
       _sessionFactory = sessionFactory,
       _fallback = fallback {
    if (approvalTtl <= Duration.zero) {
      throw ArgumentError('Approval TTL must be positive');
    }
  }

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final AgentPolicyStore _policyStore;
  final MessageStore _messages;
  final AgentRunSessionFactory _sessionFactory;
  final AgentPlainReplyFallback _fallback;
  final MessageEventPublisher? publisher;
  final Duration approvalTtl;
  final Random _random = Random.secure();
  final Map<String, _ActiveRun> _active = {};
  final StreamController<String> _notifications =
      StreamController<String>.broadcast(sync: true);

  @override
  Stream<String> get notifications => _notifications.stream;

  String _id(String prefix) =>
      '${prefix}_${_clock.now().microsecondsSinceEpoch.toRadixString(16)}_'
      '${List<int>.generate(12, (_) => _random.nextInt(256)).map((value) => value.toRadixString(16).padLeft(2, '0')).join()}';

  Future<void> close() async {
    for (final active in _active.values) {
      active.cancelRequested = true;
      active.session?.cancel();
    }
    await _notifications.close();
  }

  Future<bool> handleAccepted(StoredMessage incoming) async {
    final existing = await _database.query(
      'SELECT id FROM agent_runs WHERE source_message_id=?',
      [incoming.messageId],
    );
    if (existing.isNotEmpty) return true;
    final source = await _loadSource(incoming);
    if (source == null) return false;
    final policyResult = await _policyStore.read(
      ownerId: source.grant.ownerAccountId,
      ai: AiId.parse(source.grant.aiProfileId),
    );
    if (policyResult.isErr ||
        !policyResult.value.enabled ||
        policyResult.value.scenarios[AgentScenario.privateChat] != true) {
      return false;
    }
    final policy = policyResult.value;
    final id = _id('ar');
    final now = _clock.now().toUtc();
    final active = _ActiveRun(id, incoming, source, policy, now);
    try {
      await _database.transaction((tx) async {
        await tx.execute(
          '''
INSERT INTO agent_runs(
 id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
 policy_revision,tools_executed,created_at,updated_at
) VALUES(?,?,?,?,?,?,'running',?,0,?,?)
''',
          [
            id,
            source.grant.ownerAccountId,
            source.grant.aiProfileId,
            source.grant.aiAccountId,
            source.grant.conversationId,
            incoming.messageId,
            policy.revision,
            now.toIso8601String(),
            now.toIso8601String(),
          ],
        );
        await _insertEvent(tx, id, 1, 'run_started', {
          'aiId': source.grant.aiProfileId,
          'conversationId': source.grant.conversationId,
          'sourceMessageId': incoming.messageId,
          'policyRevision': policy.revision,
        }, now);
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: now,
            actorId: source.grant.ownerAccountId,
            action: 'agent.run.started',
            targetKind: 'agent_run',
            targetId: id,
            meta: {'policyRevision': policy.revision},
          ),
        );
      });
    } catch (_) {
      final duplicate = await _database.query(
        'SELECT id FROM agent_runs WHERE source_message_id=?',
        [incoming.messageId],
      );
      if (duplicate.isNotEmpty) return true;
      return false;
    }
    _active[id] = active;
    _notifications.add(id);
    active.hooks = AgentRunHooks(
      emit: (type, payload) => _emit(active, type, payload),
      requestApproval: (prompt) => _requestApproval(active, prompt),
      readPolicy: () => _freshPolicy(active),
      isSessionAllowed: (tool) => active.sessionAllowed.contains(tool),
      isCancellationRequested: () => active.cancelRequested,
    );
    try {
      final session = await _sessionFactory(
        AgentRunLaunch(
          id: id,
          ownerId: source.grant.ownerAccountId,
          ai: AiId.parse(source.grant.aiProfileId),
          aiAccountId: source.grant.aiAccountId,
          conversationId: source.grant.conversationId,
          sourceMessageId: incoming.messageId,
          text: source.text,
          policy: policy,
          startedAt: now,
          hooks: active.hooks,
        ),
      );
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
      _active.remove(id);
    }
    return true;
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
    final appended = await _messages.append(
      conversationId: active.source.grant.conversationId,
      senderId: active.source.grant.aiAccountId,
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
      active.source.grant.ownerAccountId,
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
    await _audit(
      active.source.grant.ownerAccountId,
      'agent.run.failed',
      active.id,
      {'errorCode': code, 'toolsExecuted': active.toolsExecuted},
    );
    if (active.toolsExecuted == 0 && !active.messageAppended) {
      try {
        await _fallback(active.incoming, 'Agent 运行失败，已改用普通回复；本次未执行任何工具。');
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
  }

  Future<AgentPolicy?> _freshPolicy(_ActiveRun active) async {
    try {
      final result = await _policyStore.read(
        ownerId: active.source.grant.ownerAccountId,
        ai: AiId.parse(active.source.grant.aiProfileId),
      );
      if (result.isErr ||
          !result.value.enabled ||
          result.value.scenarios[AgentScenario.privateChat] != true) {
        return null;
      }
      return result.value;
    } catch (_) {
      return null;
    }
  }

  Future<AgentApprovalDecision> _requestApproval(
    _ActiveRun active,
    AgentApprovalPrompt prompt,
  ) async {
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
      if (prompt.preview != null) 'preview': _boundedPreview(prompt.preview!),
      if (prompt.preview != null) 'previewTruncated': prompt.previewTruncated,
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
          ai: AiId.parse(active.source.grant.aiProfileId),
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
      active.source.grant.ownerAccountId,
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
      return Ok(_runView(rows.single));
    } catch (_) {
      return err(FailureCode.internal, 'Agent run unavailable');
    }
  }

  AgentRunView _runView(Map<String, Object?> row) => AgentRunView(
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
            actorId: active.source.grant.ownerAccountId,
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
        return _AgentSource(grant, body['text'] as String);
      });
}

final class _AgentSource {
  const _AgentSource(this.grant, this.text);
  final OwnerAiDirectGrant grant;
  final String text;
}

final class _ActiveRun {
  _ActiveRun(this.id, this.incoming, this.source, this.policy, this.startedAt);
  final String id;
  final StoredMessage incoming;
  final _AgentSource source;
  final AgentPolicy policy;
  final DateTime startedAt;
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

/// Server-side re-bound of the owner-facing write preview. The supervisor
/// already caps it; this keeps the wire bounded even if a future caller does
/// not.
String _boundedPreview(String value) {
  final runes = value.runes.toList();
  return String.fromCharCodes(runes.take(280));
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
