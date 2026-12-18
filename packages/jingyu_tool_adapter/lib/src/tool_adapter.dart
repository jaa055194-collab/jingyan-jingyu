/// R3 G4a tool adapter: shared definitions, per-call approval, budgets,
/// exactly-once claim receipts, reconciliation and bounded event delivery.
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import 'event_buffer.dart';
import 'ledger.dart';
import 'models.dart';

final class _RegisteredTool {
  const _RegisteredTool(this.definition, this.handler);

  final JingyuToolDefinition definition;
  final ToolHandler handler;
}

final class _ApprovalState {
  _ApprovalState({
    required this.approvalId,
    required this.callKey,
    required this.ownerId,
    required this.aiProfileId,
    required this.runId,
    required this.callId,
    required this.toolName,
    required this.argumentsDigest,
    required this.generation,
    required this.authorizationRevision,
    required this.createdAtMs,
    required this.expiresAtMs,
    required this.preview,
  });

  final String approvalId;
  final String callKey;
  final String ownerId;
  final String aiProfileId;
  final String runId;
  final String callId;
  final String toolName;
  final String argumentsDigest;
  final int generation;
  final int authorizationRevision;
  final int createdAtMs;
  final int expiresAtMs;
  final String? preview;
  ToolApprovalStatus status = ToolApprovalStatus.pending;
  ToolApprovalDecision? decision;
  String? decidedBy;
  int? decidedAtMs;

  ToolApproval view() => ToolApproval(
    approvalId: approvalId,
    callKey: callKey,
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    runId: runId,
    callId: callId,
    toolName: toolName,
    argumentsDigest: argumentsDigest,
    generation: generation,
    authorizationRevision: authorizationRevision,
    status: status,
    createdAtMs: createdAtMs,
    expiresAtMs: expiresAtMs,
    decision: decision,
    decidedBy: decidedBy,
    decidedAtMs: decidedAtMs,
    preview: preview,
  );
}

/// The adapter owns registration, authorization rechecks, approval, budget,
/// at-most-once claim, receipts and event delivery for shared tools.
///
/// State transitions that decide a claim, approval or close outcome mutate
/// memory and the ledger synchronously, so concurrent async callers can never
/// both win: at most one caller claims a logical call, at most one approval
/// resolution is recorded, and close resolves each pending approval once.
final class ToolAdapter {
  ToolAdapter({
    required ToolAccessPolicy policy,
    ToolCallLedger? ledger,
    Clock clock = const SystemClock(),
    this.approvalTtl = const Duration(minutes: 2),
    this.dispatchTimeout,
    int eventCapacity = 256,
    int defaultMaxPendingEvents = 64,
  }) : _policy = policy,
       _ledger = ledger ?? InMemoryToolCallLedger(),
       _clock = clock,
       _events = ToolEventBuffer(capacity: eventCapacity),
       _defaultMaxPendingEvents = defaultMaxPendingEvents {
    if (approvalTtl <= Duration.zero) {
      throw ArgumentError.value(approvalTtl, 'approvalTtl', 'must be > 0');
    }
    if (defaultMaxPendingEvents < 1) {
      throw ArgumentError.value(
        defaultMaxPendingEvents,
        'defaultMaxPendingEvents',
        'must be >= 1',
      );
    }
    _recoverLedger();
  }

  final ToolAccessPolicy _policy;
  final ToolCallLedger _ledger;
  final Clock _clock;
  final Duration approvalTtl;
  final Duration? dispatchTimeout;
  final ToolEventBuffer _events;
  final int _defaultMaxPendingEvents;

  final Map<String, _RegisteredTool> _tools = {};
  final Map<String, _ApprovalState> _approvals = {};
  final Map<String, ToolBudget> _budgets = {};
  final Map<int, ToolEventSubscription> _subscriptions = {};
  final Set<String> _sessionGrants = {};
  final Set<String> _reconciling = {};
  int _nextApproval = 1;
  int _nextSubscription = 1;
  bool _closed = false;

  bool get isClosed => _closed;
  int get latestEventSeq => _events.latestSeq;
  int get droppedEvents => _events.droppedEvents;
  List<String> get registeredToolNames => List.unmodifiable(_tools.keys);

  /// Registers one tool and its handler. A duplicate name is rejected before
  /// anything is replaced; the first registration stays authoritative.
  void register(JingyuToolDefinition definition, ToolHandler handler) {
    final name = definition.name;
    if (name.trim().isEmpty || name != name.trim()) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.invalidInvocation,
        'tool name must be non-empty without surrounding whitespace',
      );
    }
    if (definition.tier == JingyuToolTier.write &&
        (!definition.requiresApproval || !definition.idempotent)) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.invalidInvocation,
        'write tool $name must require approval and idempotency',
      );
    }
    if (_tools.containsKey(name)) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.toolAlreadyRegistered,
        'tool $name is already registered',
      );
    }
    _tools[name] = _RegisteredTool(definition, handler);
  }

  /// Registers every definition in [manifest] exactly once using [handlerFor].
  void registerManifest(
    JingyuToolManifest manifest,
    ToolHandler Function(JingyuToolDefinition definition) handlerFor,
  ) {
    for (final definition in manifest.tools) {
      if (_tools.containsKey(definition.name)) {
        throw ToolAdapterException(
          ToolAdapterErrorCode.toolAlreadyRegistered,
          'tool ${definition.name} is already registered',
        );
      }
    }
    for (final definition in manifest.tools) {
      register(definition, handlerFor(definition));
    }
  }

  /// Attaches a per-run budget. Without one a run is unbounded.
  void setBudget({
    required String ownerId,
    required String aiProfileId,
    required String runId,
    required ToolBudget budget,
  }) {
    _budgets[jsonEncode([ownerId, aiProfileId, runId])] = budget;
  }

  ToolBudget? budgetFor(ToolInvocation invocation) =>
      _budgets[_budgetKey(invocation)];

  /// Starts or re-reads one logical call.
  ///
  /// Same call and arguments are idempotent. Changed arguments on an
  /// unclaimed call invalidate any old approval and require fresh consent.
  /// Once a call is claimed or terminal, reusing its call id with different
  /// arguments is a conflict.
  Future<ToolCallReceipt> begin(
    ToolInvocation invocation, {
    String? preview,
  }) async {
    _ensureOpen();
    invocation.validate();
    final registered = _registeredTool(invocation);
    _validateArguments(registered.definition, invocation.arguments);
    final grant = await _policy.authorize(
      ToolAccessRequest(
        invocation: invocation,
        definition: registered.definition,
      ),
    );
    _ensureOpen();
    final key = invocation.logicalKey;
    final digest = invocation.argumentsDigest;
    final now = _nowMs;
    final existing = _ledger.load(key);
    if (existing == null) {
      return _beginFresh(
        invocation,
        grant,
        attempt: 1,
        createdAtMs: now,
        preview: _boundedPreview(preview),
      );
    }
    final sameTarget =
        existing.toolName == invocation.toolName &&
        existing.argumentsDigest == digest;
    if (!sameTarget) {
      if (existing.status == ToolCallStatus.awaitingApproval ||
          existing.status == ToolCallStatus.approved) {
        _cancelPendingApproval(existing, now);
        return _beginFresh(
          invocation,
          grant,
          attempt: existing.attempt + 1,
          createdAtMs: existing.createdAtMs,
          preview: _boundedPreview(preview),
        );
      }
      throw const ToolAdapterException(
        ToolAdapterErrorCode.callConflict,
        'call id already used with different tool or arguments',
      );
    }
    if (existing.status == ToolCallStatus.claimed ||
        existing.status == ToolCallStatus.unknown ||
        existing.status.isTerminal) {
      return existing; // Replay: never approve, claim or charge a second time.
    }
    if (existing.status == ToolCallStatus.awaitingApproval) {
      final pendingId = existing.approvalId;
      final state = pendingId == null ? null : _approvals[pendingId];
      if (state != null &&
          state.status == ToolApprovalStatus.pending &&
          now >= state.expiresAtMs) {
        state.status = ToolApprovalStatus.expired;
        state.decidedAtMs = now;
        final expired = existing.copyWith(
          status: ToolCallStatus.expired,
          approvalStatus: ToolApprovalStatus.expired,
          errorCode: 'approval_expired',
          updatedAtMs: now,
        );
        _ledger.save(expired);
        _emit(
          ToolEventType.approvalResolved,
          expired,
          approvalId: state.approvalId,
          approvalStatus: ToolApprovalStatus.expired,
        );
        _emit(ToolEventType.callExpired, expired);
        return expired;
      }
      if (!grant.allowed) {
        if (state != null && state.status == ToolApprovalStatus.pending) {
          state.status = ToolApprovalStatus.cancelled;
          state.decidedAtMs = now;
          _emit(
            ToolEventType.approvalResolved,
            existing,
            approvalId: state.approvalId,
            approvalStatus: ToolApprovalStatus.cancelled,
          );
        }
        final denied = existing.copyWith(
          status: ToolCallStatus.denied,
          approvalStatus: state?.status ?? existing.approvalStatus,
          errorCode: grant.reason ?? 'policy_denied',
          updatedAtMs: now,
        );
        _ledger.save(denied);
        _emit(ToolEventType.callDenied, denied);
        return denied;
      }
      final bindingMatches =
          existing.generation == invocation.generation &&
          existing.authorizationRevision == grant.authorizationRevision;
      if (!bindingMatches || !grant.approvalRequired) {
        _cancelPendingApproval(existing, now);
        return _beginFresh(
          invocation,
          grant,
          attempt: existing.attempt + 1,
          createdAtMs: existing.createdAtMs,
          preview: _boundedPreview(preview),
        );
      }
      if (state != null && state.status == ToolApprovalStatus.pending) {
        return existing;
      }
      _cancelPendingApproval(existing, now);
      return _beginFresh(
        invocation,
        grant,
        attempt: existing.attempt + 1,
        createdAtMs: existing.createdAtMs,
        preview: _boundedPreview(preview),
      );
    }
    // existing.status == approved
    if (!grant.allowed) {
      final revoked = existing.copyWith(
        status: ToolCallStatus.revoked,
        errorCode: grant.reason ?? 'policy_denied',
        updatedAtMs: now,
      );
      _ledger.save(revoked);
      _emit(ToolEventType.callRevoked, revoked);
      return revoked;
    }
    final bindingMatches =
        existing.generation == invocation.generation &&
        existing.authorizationRevision == grant.authorizationRevision;
    if (!bindingMatches) {
      return _beginFresh(
        invocation,
        grant,
        attempt: existing.attempt + 1,
        createdAtMs: existing.createdAtMs,
        preview: _boundedPreview(preview),
      );
    }
    return existing;
  }

  /// Resolves one pending approval exactly once.
  ///
  /// `always` becomes a narrow session grant for the same owner/AI/tool,
  /// arguments digest and authorization revision. Changing arguments or
  /// revision therefore always requires a new approval.
  ToolCallReceipt decideApproval(
    String approvalId, {
    required String actorId,
    required ToolApprovalDecision decision,
    int? authorizationRevision,
    int? generation,
  }) {
    _ensureOpen();
    final state = _approvals[approvalId];
    if (state == null) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.approvalNotFound,
        'approval $approvalId was not found',
      );
    }
    if (state.ownerId != actorId) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.approvalActorMismatch,
        'only the bound owner may decide this approval',
      );
    }
    final record = _ledger.load(state.callKey);
    if (record == null || record.approvalId != approvalId) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.approvalStale,
        'approval $approvalId no longer matches the current call attempt',
      );
    }
    if (state.status != ToolApprovalStatus.pending) {
      if (state.status == ToolApprovalStatus.expired) {
        throw ToolAdapterException(
          ToolAdapterErrorCode.approvalExpired,
          'approval $approvalId expired',
        );
      }
      if (state.status == ToolApprovalStatus.cancelled) {
        throw ToolAdapterException(
          ToolAdapterErrorCode.approvalCancelled,
          'approval $approvalId was cancelled',
        );
      }
      if (state.decision == decision) return record;
      throw ToolAdapterException(
        ToolAdapterErrorCode.approvalAlreadyResolved,
        'approval $approvalId was already resolved',
      );
    }
    if (generation != null && generation != state.generation) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.approvalGenerationMismatch,
        'approval is bound to another execution generation',
      );
    }
    if (authorizationRevision != null &&
        authorizationRevision != state.authorizationRevision) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.approvalRevisionMismatch,
        'approval is bound to another authorization revision',
      );
    }
    final now = _nowMs;
    if (now >= state.expiresAtMs) {
      state.status = ToolApprovalStatus.expired;
      state.decidedAtMs = now;
      final expired = record.copyWith(
        status: ToolCallStatus.expired,
        approvalStatus: ToolApprovalStatus.expired,
        errorCode: 'approval_expired',
        updatedAtMs: now,
      );
      _ledger.save(expired);
      _emit(
        ToolEventType.approvalResolved,
        expired,
        approvalId: approvalId,
        approvalStatus: ToolApprovalStatus.expired,
      );
      _emit(ToolEventType.callExpired, expired);
      throw ToolAdapterException(
        ToolAdapterErrorCode.approvalExpired,
        'approval $approvalId expired',
      );
    }
    state.decision = decision;
    state.decidedBy = actorId;
    state.decidedAtMs = now;
    switch (decision) {
      case ToolApprovalDecision.deny:
        state.status = ToolApprovalStatus.denied;
        final denied = record.copyWith(
          status: ToolCallStatus.denied,
          approvalStatus: ToolApprovalStatus.denied,
          errorCode: 'approval_denied',
          updatedAtMs: now,
        );
        _ledger.save(denied);
        _emit(
          ToolEventType.approvalResolved,
          denied,
          approvalId: approvalId,
          approvalStatus: ToolApprovalStatus.denied,
        );
        _emit(ToolEventType.callDenied, denied);
        return denied;
      case ToolApprovalDecision.once:
        state.status = ToolApprovalStatus.approvedOnce;
        final approved = record.copyWith(
          status: ToolCallStatus.approved,
          approvalStatus: ToolApprovalStatus.approvedOnce,
          errorCode: null,
          updatedAtMs: now,
        );
        _ledger.save(approved);
        _emit(
          ToolEventType.approvalResolved,
          approved,
          approvalId: approvalId,
          approvalStatus: ToolApprovalStatus.approvedOnce,
        );
        _emit(ToolEventType.callApproved, approved);
        return approved;
      case ToolApprovalDecision.always:
        state.status = ToolApprovalStatus.approvedAlways;
        _sessionGrants.add(
          ToolSessionGrant(
            ownerId: state.ownerId,
            aiProfileId: state.aiProfileId,
            toolName: state.toolName,
            argumentsDigest: state.argumentsDigest,
            authorizationRevision: state.authorizationRevision,
          ).key,
        );
        final approved = record.copyWith(
          status: ToolCallStatus.approved,
          approvalStatus: ToolApprovalStatus.approvedAlways,
          errorCode: null,
          updatedAtMs: now,
        );
        _ledger.save(approved);
        _emit(
          ToolEventType.approvalResolved,
          approved,
          approvalId: approvalId,
          approvalStatus: ToolApprovalStatus.approvedAlways,
        );
        _emit(ToolEventType.callApproved, approved);
        return approved;
    }
  }

  /// Claims and dispatches one call. This is the only path to a handler.
  ///
  /// A second caller for the same logical call sees the existing receipt and
  /// never invokes the handler again. A write handler that throws or times out
  /// ends in `unknown` and must be reconciled before anything else happens.
  Future<ToolCallReceipt> dispatch(ToolInvocation invocation) async {
    _ensureOpen();
    invocation.validate();
    final registered = _registeredTool(invocation);
    _validateArguments(registered.definition, invocation.arguments);
    final key = invocation.logicalKey;
    final digest = invocation.argumentsDigest;
    var record = _ledger.load(key);
    if (record == null ||
        record.toolName != invocation.toolName ||
        record.argumentsDigest != digest ||
        record.status == ToolCallStatus.awaitingApproval ||
        record.status == ToolCallStatus.approved) {
      record = await begin(invocation);
      if (record.status != ToolCallStatus.approved) return record;
    } else {
      return record;
    }
    final grant = await _policy.authorize(
      ToolAccessRequest(
        invocation: invocation,
        definition: registered.definition,
      ),
    );
    _ensureOpen();
    final now = _nowMs;
    final current = _ledger.load(key);
    if (current == null) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.invalidState,
        'call record disappeared before claim',
      );
    }
    if (current.toolName != invocation.toolName ||
        current.argumentsDigest != digest) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.callConflict,
        'call id changed while claiming',
      );
    }
    if (current.status != ToolCallStatus.approved) {
      return current; // Lost the race or became terminal while rechecking.
    }
    if (!grant.allowed) {
      final revoked = current.copyWith(
        status: ToolCallStatus.revoked,
        errorCode: grant.reason ?? 'policy_denied',
        updatedAtMs: now,
      );
      _ledger.save(revoked);
      _emit(ToolEventType.callRevoked, revoked);
      return revoked;
    }
    if (grant.authorizationRevision != current.authorizationRevision) {
      // Approval after the old revision is stale. Re-evaluate the new
      // revision instead of executing under a permission that no longer holds.
      _cancelPendingApproval(current, now);
      return _beginFresh(
        invocation,
        grant,
        attempt: current.attempt + 1,
        createdAtMs: current.createdAtMs,
      );
    }
    final budget = _budgets[_budgetKey(invocation)];
    if (budget != null && !budget.reserve(key)) {
      final exhausted = current.copyWith(
        status: ToolCallStatus.budgetExhausted,
        errorCode: 'budget_exhausted',
        updatedAtMs: now,
      );
      _ledger.save(exhausted);
      _emit(ToolEventType.callBudgetExhausted, exhausted);
      return exhausted;
    }
    final claimToken =
        'claim:${current.callKey}:${current.attempt}:'
        '${current.generation}:${current.claimCount + 1}';
    final claimed = current.copyWith(
      status: ToolCallStatus.claimed,
      claimToken: claimToken,
      claimCount: current.claimCount + 1,
      errorCode: null,
      updatedAtMs: now,
    );
    _ledger.save(claimed);
    _emit(ToolEventType.callClaimed, claimed);

    final request = ToolHandlerRequest(
      invocation: invocation,
      definition: registered.definition,
      claimToken: claimToken,
      argumentsDigest: digest,
    );
    ToolHandlerResult? result;
    var timedOut = false;
    try {
      final execution = Future<ToolHandlerResult>.sync(
        () => registered.handler.execute(request),
      );
      final timeout = dispatchTimeout;
      result = await (timeout == null ? execution : execution.timeout(timeout));
    } on TimeoutException {
      timedOut = true;
    } catch (_) {
      result = null;
    }
    final latest = _ledger.load(key);
    if (latest == null ||
        latest.claimToken != claimToken ||
        latest.status != ToolCallStatus.claimed) {
      return latest ?? claimed;
    }
    final completedAt = _nowMs;
    if (result == null) {
      if (!registered.definition.idempotent &&
          !registered.definition.requiresApproval) {
        final failed = latest.copyWith(
          status: ToolCallStatus.failed,
          errorCode: timedOut ? 'timeout' : 'tool_error',
          updatedAtMs: completedAt,
        );
        _ledger.save(failed);
        _emit(ToolEventType.callFailed, failed);
        return failed;
      }
      final unknown = latest.copyWith(
        status: ToolCallStatus.unknown,
        errorCode: timedOut ? 'timeout' : 'result_unknown',
        updatedAtMs: completedAt,
      );
      _ledger.save(unknown);
      _emit(ToolEventType.callUnknown, unknown);
      return unknown;
    }
    if (result.succeeded) {
      final output = result.output == null
          ? null
          : Map<String, Object?>.unmodifiable(result.output!);
      final succeeded = latest.copyWith(
        status: ToolCallStatus.succeeded,
        result: output,
        receiptId: result.receiptId ?? claimToken,
        errorCode: null,
        updatedAtMs: completedAt,
      );
      _ledger.save(succeeded);
      _emit(ToolEventType.callSucceeded, succeeded);
      return succeeded;
    }
    final output = result.output == null
        ? null
        : Map<String, Object?>.unmodifiable(result.output!);
    final failed = latest.copyWith(
      status: ToolCallStatus.failed,
      result: output,
      receiptId: result.receiptId ?? claimToken,
      errorCode: result.errorCode ?? 'tool_failed',
      updatedAtMs: completedAt,
    );
    _ledger.save(failed);
    _emit(ToolEventType.callFailed, failed);
    return failed;
  }

  /// Reconciles a call whose dispatch result is unknown.
  ///
  /// The handler's receipt lookup is the only way out of `unknown`: success,
  /// a confirmed failure, or a confirmed not-applied outcome. An inconclusive
  /// lookup leaves the call unknown (never retried in place).
  Future<ToolCallReceipt> reconcile(ToolInvocation invocation) async {
    _ensureOpen();
    invocation.validate();
    final registered = _registeredTool(invocation);
    _validateArguments(registered.definition, invocation.arguments);
    final key = invocation.logicalKey;
    final record = _ledger.load(key);
    if (record == null) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.invalidState,
        'no call exists to reconcile',
      );
    }
    if (record.toolName != invocation.toolName ||
        record.argumentsDigest != invocation.argumentsDigest) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.callConflict,
        'reconcile arguments do not match the recorded call',
      );
    }
    if (record.generation != invocation.generation) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.staleGeneration,
        'only the claiming generation may reconcile this call',
      );
    }
    if (record.status == ToolCallStatus.succeeded ||
        record.status == ToolCallStatus.failed) {
      return record;
    }
    if (record.status != ToolCallStatus.unknown) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.invalidState,
        'call is ${record.status.name}, not unknown',
      );
    }
    if (_reconciling.contains(key)) return record;
    _reconciling.add(key);
    try {
      final outcome = await registered.handler.reconcile(
        ToolHandlerRequest(
          invocation: invocation,
          definition: registered.definition,
          claimToken: record.claimToken ?? '',
          argumentsDigest: invocation.argumentsDigest,
        ),
      );
      final current = _ledger.load(key);
      if (current == null ||
          current.status != ToolCallStatus.unknown ||
          current.generation != record.generation) {
        return current ?? record;
      }
      final now = _nowMs;
      switch (outcome.outcome) {
        case ToolReconcileOutcome.succeeded:
          final output = outcome.output == null
              ? null
              : Map<String, Object?>.unmodifiable(outcome.output!);
          final succeeded = current.copyWith(
            status: ToolCallStatus.succeeded,
            result: output,
            receiptId: outcome.receiptId ?? current.claimToken ?? 'reconciled',
            errorCode: null,
            updatedAtMs: now,
          );
          _ledger.save(succeeded);
          _emit(ToolEventType.callReconciled, succeeded);
          return succeeded;
        case ToolReconcileOutcome.failed:
          final output = outcome.output == null
              ? null
              : Map<String, Object?>.unmodifiable(outcome.output!);
          final failed = current.copyWith(
            status: ToolCallStatus.failed,
            result: output,
            receiptId: outcome.receiptId ?? current.claimToken ?? 'reconciled',
            errorCode: outcome.errorCode ?? 'reconciled_failed',
            updatedAtMs: now,
          );
          _ledger.save(failed);
          _emit(ToolEventType.callReconciled, failed);
          return failed;
        case ToolReconcileOutcome.notApplied:
          final failed = current.copyWith(
            status: ToolCallStatus.failed,
            result: const {'notApplied': true},
            receiptId: outcome.receiptId ?? current.claimToken,
            errorCode: 'not_applied',
            updatedAtMs: now,
          );
          _ledger.save(failed);
          _emit(ToolEventType.callReconciled, failed);
          return failed;
        case ToolReconcileOutcome.unknown:
          _emit(ToolEventType.callReconciled, current);
          return current;
      }
    } catch (_) {
      return _ledger.load(key) ?? record;
    } finally {
      _reconciling.remove(key);
    }
  }

  /// Current durable receipt for one logical call, or null if never begun.
  ToolCallReceipt? query(ToolInvocation invocation) =>
      _ledger.load(invocation.logicalKey);

  /// Terminal query by logical key; works after close and after events were
  /// evicted from the bounded buffer.
  ToolCallReceipt? queryByCall({
    required String ownerId,
    required String aiProfileId,
    required String runId,
    required String callId,
  }) => _ledger.load(jsonEncode([ownerId, aiProfileId, runId, callId]));

  /// All receipts recorded for one run, sorted by call key.
  List<ToolCallReceipt> receiptsForRun({
    required String ownerId,
    required String aiProfileId,
    required String runId,
  }) => List.unmodifiable(
    _ledger
        .loadAll()
        .where(
          (receipt) =>
              receipt.ownerId == ownerId &&
              receipt.aiProfileId == aiProfileId &&
              receipt.runId == runId,
        )
        .toList(),
  );

  ToolApproval? approval(String approvalId) => _approvals[approvalId]?.view();

  List<ToolApproval> pendingApprovals({String? ownerId}) => List.unmodifiable([
    for (final state in _approvals.values)
      if (state.status == ToolApprovalStatus.pending &&
          (ownerId == null || state.ownerId == ownerId))
        state.view(),
  ]);

  /// Reads from the bounded event ring. If the cursor was evicted (or is from
  /// another adapter lifetime), `needsResync` is true and the caller must use
  /// [query] / [queryByCall] instead.
  ToolEventPage readEvents({required int afterSeq, int limit = 64}) =>
      _events.readAfter(afterSeq, limit: limit);

  /// Opens a bounded live subscription after [afterSeq]. Events already in the
  /// ring are read with [readEvents]; this subscription only sees new events.
  ToolEventSubscription subscribe({int afterSeq = 0, int? maxPending}) {
    final subscription = ToolEventSubscription.internal(
      _nextSubscription++,
      afterSeq,
      maxPending ?? _defaultMaxPendingEvents,
      (subscription) {
        _subscriptions.remove(subscription.id);
      },
    );
    _subscriptions[subscription.id] = subscription;
    return subscription;
  }

  /// Stops accepting new work and resolves every unclaimed call once.
  ///
  /// Pending approvals become `cancelled`, approved-but-not-claimed calls
  /// become `cancelled`, and a handler already claimed keeps running to its
  /// own terminal receipt. A racing owner decision either won before close
  /// (one resolution event) or is rejected after close; it can never both win.
  void close() {
    if (_closed) return;
    _closed = true;
    final now = _nowMs;
    for (final state in _approvals.values.toList()) {
      if (state.status != ToolApprovalStatus.pending) continue;
      state.status = ToolApprovalStatus.cancelled;
      state.decidedAtMs = now;
      final record = _ledger.load(state.callKey);
      if (record == null || record.approvalId != state.approvalId) continue;
      if (record.status != ToolCallStatus.awaitingApproval) continue;
      final cancelled = record.copyWith(
        status: ToolCallStatus.cancelled,
        approvalStatus: ToolApprovalStatus.cancelled,
        errorCode: 'adapter_closed',
        updatedAtMs: now,
      );
      _ledger.save(cancelled);
      _emit(
        ToolEventType.approvalResolved,
        cancelled,
        approvalId: state.approvalId,
        approvalStatus: ToolApprovalStatus.cancelled,
      );
      _emit(ToolEventType.callCancelled, cancelled);
    }
    for (final record in _ledger.loadAll()) {
      if (record.status == ToolCallStatus.awaitingApproval) {
        final pendingApproval = record.approvalId == null
            ? null
            : _approvals[record.approvalId!];
        if (pendingApproval?.status == ToolApprovalStatus.pending) {
          continue; // Handled by the approval loop above.
        }
        final cancelled = record.copyWith(
          status: ToolCallStatus.cancelled,
          approvalStatus: ToolApprovalStatus.cancelled,
          errorCode: 'adapter_closed',
          updatedAtMs: now,
        );
        _ledger.save(cancelled);
        _emit(ToolEventType.callCancelled, cancelled);
      } else if (record.status == ToolCallStatus.approved) {
        final cancelled = record.copyWith(
          status: ToolCallStatus.cancelled,
          errorCode: 'adapter_closed',
          updatedAtMs: now,
        );
        _ledger.save(cancelled);
        _emit(ToolEventType.callCancelled, cancelled);
      }
    }
  }

  // -------------------------------------------------------------------------
  // Internals. Everything below mutates state synchronously.
  // -------------------------------------------------------------------------

  int get _nowMs => _clock.now().toUtc().millisecondsSinceEpoch;

  String _budgetKey(ToolInvocation invocation) => jsonEncode([
    invocation.ownerId,
    invocation.aiProfileId,
    invocation.runId,
  ]);

  void _ensureOpen() {
    if (_closed) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.adapterClosed,
        'tool adapter is closed',
      );
    }
  }

  _RegisteredTool _registeredTool(ToolInvocation invocation) {
    final registered = _tools[invocation.toolName];
    if (registered == null) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.unknownTool,
        'tool ${invocation.toolName} is not registered',
      );
    }
    return registered;
  }

  void _validateArguments(
    JingyuToolDefinition definition,
    Map<String, Object?> arguments,
  ) {
    try {
      validateJingyuToolArguments(definition, arguments);
    } on JingyuToolArgumentException catch (error) {
      throw ToolAdapterException(
        ToolAdapterErrorCode.invalidArguments,
        error.message,
      );
    }
  }

  String? _boundedPreview(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.replaceAll(
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'),
      '',
    );
    final runes = cleaned.runes.toList();
    if (runes.isEmpty) return null;
    if (runes.length <= 280) return cleaned;
    return String.fromCharCodes(runes.take(280));
  }

  _ApprovalState _newApproval(
    ToolInvocation invocation,
    ToolAccessGrant grant,
    int now,
    String? preview,
  ) {
    final approvalId = 'approval-${_nextApproval++}-$now';
    final state = _ApprovalState(
      approvalId: approvalId,
      callKey: invocation.logicalKey,
      ownerId: invocation.ownerId,
      aiProfileId: invocation.aiProfileId,
      runId: invocation.runId,
      callId: invocation.callId,
      toolName: invocation.toolName,
      argumentsDigest: invocation.argumentsDigest,
      generation: invocation.generation,
      authorizationRevision: grant.authorizationRevision,
      createdAtMs: now,
      expiresAtMs: now + approvalTtl.inMilliseconds,
      preview: preview,
    );
    _approvals[approvalId] = state;
    return state;
  }

  ToolCallReceipt _beginFresh(
    ToolInvocation invocation,
    ToolAccessGrant grant, {
    required int attempt,
    required int createdAtMs,
    String? preview,
  }) {
    final now = _nowMs;
    ToolCallReceipt record({
      required ToolCallStatus status,
      String? approvalId,
      ToolApprovalStatus? approvalStatus,
      String? errorCode,
    }) => ToolCallReceipt(
      callKey: invocation.logicalKey,
      ownerId: invocation.ownerId,
      aiProfileId: invocation.aiProfileId,
      runId: invocation.runId,
      generation: invocation.generation,
      callId: invocation.callId,
      toolName: invocation.toolName,
      argumentsDigest: invocation.argumentsDigest,
      authorizationRevision: grant.authorizationRevision,
      status: status,
      attempt: attempt,
      claimCount: 0,
      createdAtMs: createdAtMs,
      updatedAtMs: now,
      approvalId: approvalId,
      approvalStatus: approvalStatus,
      errorCode: errorCode,
    );

    if (!grant.allowed) {
      final denied = record(
        status: ToolCallStatus.denied,
        errorCode: grant.reason ?? 'policy_denied',
      );
      _ledger.save(denied);
      _emit(ToolEventType.callDenied, denied);
      return denied;
    }
    final budget = _budgets[_budgetKey(invocation)];
    if (budget != null && !budget.hasCapacity) {
      final exhausted = record(
        status: ToolCallStatus.budgetExhausted,
        errorCode: 'budget_exhausted',
      );
      _ledger.save(exhausted);
      _emit(ToolEventType.callBudgetExhausted, exhausted);
      return exhausted;
    }
    if (grant.approvalRequired) {
      final sessionKey = ToolSessionGrant(
        ownerId: invocation.ownerId,
        aiProfileId: invocation.aiProfileId,
        toolName: invocation.toolName,
        argumentsDigest: invocation.argumentsDigest,
        authorizationRevision: grant.authorizationRevision,
      ).key;
      if (_sessionGrants.contains(sessionKey)) {
        final approved = record(
          status: ToolCallStatus.approved,
          approvalStatus: ToolApprovalStatus.approvedAlways,
        );
        _ledger.save(approved);
        _emit(ToolEventType.callApproved, approved);
        return approved;
      }
      final approval = _newApproval(invocation, grant, now, preview);
      final awaiting = record(
        status: ToolCallStatus.awaitingApproval,
        approvalId: approval.approvalId,
        approvalStatus: ToolApprovalStatus.pending,
      );
      _ledger.save(awaiting);
      _emit(
        ToolEventType.approvalRequested,
        awaiting,
        approvalId: approval.approvalId,
        approvalStatus: ToolApprovalStatus.pending,
      );
      return awaiting;
    }
    final approved = record(status: ToolCallStatus.approved);
    _ledger.save(approved);
    _emit(ToolEventType.callApproved, approved);
    return approved;
  }

  void _cancelPendingApproval(ToolCallReceipt receipt, int now) {
    final approvalId = receipt.approvalId;
    if (approvalId == null) return;
    final state = _approvals[approvalId];
    if (state == null || state.status != ToolApprovalStatus.pending) return;
    state.status = ToolApprovalStatus.cancelled;
    state.decidedAtMs = now;
    _emit(
      ToolEventType.approvalResolved,
      receipt,
      approvalId: approvalId,
      approvalStatus: ToolApprovalStatus.cancelled,
    );
  }

  void _emit(
    ToolEventType type,
    ToolCallReceipt receipt, {
    String? approvalId,
    ToolApprovalStatus? approvalStatus,
    ToolCallStatus? status,
    String? errorCode,
  }) {
    final event = _events.add(
      type: type,
      callKey: receipt.callKey,
      toolName: receipt.toolName,
      callId: receipt.callId,
      argumentsDigest: receipt.argumentsDigest,
      generation: receipt.generation,
      atMs: _nowMs,
      authorizationRevision: receipt.authorizationRevision,
      approvalId: approvalId ?? receipt.approvalId,
      approvalStatus: approvalStatus ?? receipt.approvalStatus,
      status: status ?? receipt.status,
      errorCode: errorCode ?? receipt.errorCode,
      receiptId: receipt.receiptId,
    );
    for (final subscription in List<ToolEventSubscription>.of(
      _subscriptions.values,
    )) {
      subscription.deliver(event);
    }
  }

  /// Restart recovery: pending approvals and approved-unclaimed calls fail
  /// closed (expired); calls that were in flight become unknown and must be
  /// reconciled against the real executor before any retry.
  void _recoverLedger() {
    final now = _nowMs;
    for (final record in _ledger.loadAll()) {
      if (record.status == ToolCallStatus.awaitingApproval ||
          record.status == ToolCallStatus.approved) {
        final expired = record.copyWith(
          status: ToolCallStatus.expired,
          approvalId: null,
          errorCode: 'restart_expired',
          updatedAtMs: now,
        );
        _ledger.save(expired);
        _emit(ToolEventType.callExpired, expired);
      } else if (record.status == ToolCallStatus.claimed) {
        final unknown = record.copyWith(
          status: ToolCallStatus.unknown,
          errorCode: 'restart_unknown',
          updatedAtMs: now,
        );
        _ledger.save(unknown);
        _emit(ToolEventType.callUnknown, unknown);
      }
    }
  }
}
