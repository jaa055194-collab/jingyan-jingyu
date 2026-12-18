/// Typed models shared by the R3 G4a tool adapter and its persistence ports.
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

/// Stable error codes raised by [ToolAdapterException].
abstract final class ToolAdapterErrorCode {
  static const invalidInvocation = 'invalid_invocation';
  static const unknownTool = 'unknown_tool';
  static const invalidArguments = 'invalid_arguments';
  static const toolAlreadyRegistered = 'tool_already_registered';
  static const callConflict = 'call_conflict';
  static const adapterClosed = 'adapter_closed';
  static const approvalNotFound = 'approval_not_found';
  static const approvalActorMismatch = 'approval_actor_mismatch';
  static const approvalAlreadyResolved = 'approval_already_resolved';
  static const approvalStale = 'approval_stale';
  static const approvalExpired = 'approval_expired';
  static const approvalCancelled = 'approval_cancelled';
  static const approvalGenerationMismatch = 'approval_generation_mismatch';
  static const approvalRevisionMismatch = 'approval_revision_mismatch';
  static const invalidState = 'invalid_state';
  static const staleGeneration = 'stale_generation';
  static const budgetExhausted = 'budget_exhausted';
}

/// A deterministic, body-free failure from the adapter itself.
final class ToolAdapterException implements Exception {
  const ToolAdapterException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'ToolAdapterException($code): $message';
}

/// Identity and input of one model-requested tool call.
///
/// [ownerId] + [aiProfileId] + [runId] + [callId] is the logical call key.
/// [generation] fences executor generations: an old generation can never
/// claim, complete or reconcile a call after a newer generation took over.
final class ToolInvocation {
  ToolInvocation({
    required this.ownerId,
    required this.aiProfileId,
    required this.runId,
    required this.generation,
    required this.callId,
    required this.toolName,
    required Map<String, Object?> arguments,
  }) : arguments = Map.unmodifiable(arguments);

  final String ownerId;
  final String aiProfileId;
  final String runId;
  final int generation;
  final String callId;
  final String toolName;
  final Map<String, Object?> arguments;

  /// Stable key for the logical call, independent of generation and arguments.
  String get logicalKey => jsonEncode([ownerId, aiProfileId, runId, callId]);

  String get argumentsDigest => jingyuToolArgumentsDigest(arguments);

  void validate() {
    void requiredText(String value, String field) {
      if (value.trim().isEmpty) {
        throw ToolAdapterException(
          ToolAdapterErrorCode.invalidInvocation,
          '$field must not be empty',
        );
      }
    }

    requiredText(ownerId, 'ownerId');
    requiredText(aiProfileId, 'aiProfileId');
    requiredText(runId, 'runId');
    requiredText(callId, 'callId');
    requiredText(toolName, 'toolName');
    if (generation < 1) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.invalidInvocation,
        'generation must be >= 1',
      );
    }
  }
}

/// The policy's answer for one candidate call.
final class ToolAccessGrant {
  const ToolAccessGrant({
    required this.allowed,
    required this.approvalRequired,
    required this.authorizationRevision,
    this.reason,
  });

  final bool allowed;

  /// Whether this call needs explicit owner approval. Read-only calls are
  /// normally allowed without approval; every write requires approval.
  final bool approvalRequired;

  /// Monotonic authorization version. Approvals bind to this value; a newer
  /// revision invalidates every older approval for the same call.
  final int authorizationRevision;

  final String? reason;
}

/// Request passed to the live authorization source before begin and claim.
final class ToolAccessRequest {
  const ToolAccessRequest({required this.invocation, required this.definition});

  final ToolInvocation invocation;
  final JingyuToolDefinition definition;
}

/// Live policy source. The adapter re-reads it before begin and again right
/// before claim so revoked permissions take effect immediately.
abstract interface class ToolAccessPolicy {
  Future<ToolAccessGrant> authorize(ToolAccessRequest request);
}

/// Test/reference policy. Production wires the host's real capability,
/// grant and scenario store behind [ToolAccessPolicy].
final class StaticToolAccessPolicy implements ToolAccessPolicy {
  StaticToolAccessPolicy({
    this.allowed = true,
    this.revision = 1,
    this.denyApprovalForWrites = false,
    Set<String> deniedTools = const {},
    Set<String> autoApprovedTools = const {},
  }) : _deniedTools = {...deniedTools},
       _autoApprovedTools = {...autoApprovedTools};

  bool allowed;
  int revision;
  final Set<String> _deniedTools;
  final Set<String> _autoApprovedTools;

  /// Test hook: when true, even a write definition is auto-approved. Kept
  /// false in normal use so writes can never silently skip consent.
  bool denyApprovalForWrites;

  Set<String> get deniedTools => Set.unmodifiable(_deniedTools);
  Set<String> get autoApprovedTools => Set.unmodifiable(_autoApprovedTools);

  void denyTool(String name) {
    _deniedTools.add(name);
    revision++;
  }

  void allowTool(String name) {
    _deniedTools.remove(name);
    revision++;
  }

  void autoApproveTool(String name) {
    _autoApprovedTools.add(name);
    revision++;
  }

  void bumpRevision() {
    revision++;
  }

  @override
  Future<ToolAccessGrant> authorize(ToolAccessRequest request) async {
    final name = request.definition.name;
    if (!allowed || _deniedTools.contains(name)) {
      return ToolAccessGrant(
        allowed: false,
        approvalRequired: true,
        authorizationRevision: revision,
        reason: 'policy_denied',
      );
    }
    final approvalRequired =
        request.definition.requiresApproval &&
        !_autoApprovedTools.contains(name) &&
        !denyApprovalForWrites;
    return ToolAccessGrant(
      allowed: true,
      approvalRequired: approvalRequired,
      authorizationRevision: revision,
    );
  }
}

enum ToolCallStatus {
  awaitingApproval,
  approved,
  claimed,
  succeeded,
  failed,
  denied,
  expired,
  revoked,
  budgetExhausted,
  unknown,
  cancelled;

  bool get isTerminal => switch (this) {
    succeeded ||
    failed ||
    denied ||
    expired ||
    revoked ||
    budgetExhausted ||
    cancelled => true,
    awaitingApproval || approved || claimed || unknown => false,
  };

  bool get needsReconciliation => this == unknown;
}

enum ToolApprovalDecision { once, always, deny }

enum ToolApprovalStatus {
  pending,
  approvedOnce,
  approvedAlways,
  denied,
  expired,
  cancelled,
}

/// Permission granted by an `always` decision. It is deliberately narrow:
/// same owner/AI/tool/arguments digest/authorization revision. Any argument
/// or revision change requires a fresh approval, and the grant is lost on
/// restart (fail closed).
final class ToolSessionGrant {
  const ToolSessionGrant({
    required this.ownerId,
    required this.aiProfileId,
    required this.toolName,
    required this.argumentsDigest,
    required this.authorizationRevision,
  });

  final String ownerId;
  final String aiProfileId;
  final String toolName;
  final String argumentsDigest;
  final int authorizationRevision;

  String get key => jsonEncode([
    ownerId,
    aiProfileId,
    toolName,
    argumentsDigest,
    authorizationRevision,
  ]);
}

/// Owner-facing approval snapshot. Contains no tool argument bodies, only the
/// optional bounded preview supplied at begin time.
final class ToolApproval {
  const ToolApproval({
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
    required this.status,
    required this.createdAtMs,
    required this.expiresAtMs,
    this.decision,
    this.decidedBy,
    this.decidedAtMs,
    this.preview,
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
  final ToolApprovalStatus status;
  final int createdAtMs;
  final int expiresAtMs;
  final ToolApprovalDecision? decision;
  final String? decidedBy;
  final int? decidedAtMs;
  final String? preview;

  bool get isPending => status == ToolApprovalStatus.pending;

  Map<String, Object?> toJson() => {
    'approvalId': approvalId,
    'callKey': callKey,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'runId': runId,
    'callId': callId,
    'toolName': toolName,
    'argumentsDigest': argumentsDigest,
    'generation': generation,
    'authorizationRevision': authorizationRevision,
    'status': status.name,
    'createdAtMs': createdAtMs,
    'expiresAtMs': expiresAtMs,
    'decision': decision?.name,
    'decidedBy': decidedBy,
    'decidedAtMs': decidedAtMs,
    'preview': preview,
  };
}

/// Durable, body-free outcome of one logical tool call.
final class ToolCallReceipt {
  const ToolCallReceipt({
    required this.callKey,
    required this.ownerId,
    required this.aiProfileId,
    required this.runId,
    required this.generation,
    required this.callId,
    required this.toolName,
    required this.argumentsDigest,
    required this.authorizationRevision,
    required this.status,
    required this.attempt,
    required this.claimCount,
    required this.createdAtMs,
    required this.updatedAtMs,
    this.approvalId,
    this.approvalStatus,
    this.claimToken,
    this.receiptId,
    this.result,
    this.errorCode,
  });

  final String callKey;
  final String ownerId;
  final String aiProfileId;
  final String runId;
  final int generation;
  final String callId;
  final String toolName;
  final String argumentsDigest;
  final int authorizationRevision;
  final ToolCallStatus status;
  final int attempt;
  final int claimCount;
  final int createdAtMs;
  final int updatedAtMs;
  final String? approvalId;
  final ToolApprovalStatus? approvalStatus;
  final String? claimToken;
  final String? receiptId;
  final Map<String, Object?>? result;
  final String? errorCode;

  bool get isTerminal => status.isTerminal;
  bool get needsReconciliation => status.needsReconciliation;

  ToolCallReceipt copyWith({
    int? generation,
    int? authorizationRevision,
    ToolCallStatus? status,
    int? attempt,
    int? claimCount,
    int? updatedAtMs,
    Object? approvalId = _unset,
    Object? approvalStatus = _unset,
    Object? claimToken = _unset,
    Object? receiptId = _unset,
    Object? result = _unset,
    Object? errorCode = _unset,
  }) => ToolCallReceipt(
    callKey: callKey,
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    runId: runId,
    generation: generation ?? this.generation,
    callId: callId,
    toolName: toolName,
    argumentsDigest: argumentsDigest,
    authorizationRevision: authorizationRevision ?? this.authorizationRevision,
    status: status ?? this.status,
    attempt: attempt ?? this.attempt,
    claimCount: claimCount ?? this.claimCount,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    approvalId: identical(approvalId, _unset)
        ? this.approvalId
        : approvalId as String?,
    approvalStatus: identical(approvalStatus, _unset)
        ? this.approvalStatus
        : approvalStatus as ToolApprovalStatus?,
    claimToken: identical(claimToken, _unset)
        ? this.claimToken
        : claimToken as String?,
    receiptId: identical(receiptId, _unset)
        ? this.receiptId
        : receiptId as String?,
    result: identical(result, _unset)
        ? this.result
        : result as Map<String, Object?>?,
    errorCode: identical(errorCode, _unset)
        ? this.errorCode
        : errorCode as String?,
  );

  Map<String, Object?> toJson() => {
    'callKey': callKey,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'runId': runId,
    'generation': generation,
    'callId': callId,
    'toolName': toolName,
    'argumentsDigest': argumentsDigest,
    'authorizationRevision': authorizationRevision,
    'status': status.name,
    'attempt': attempt,
    'claimCount': claimCount,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    'approvalId': approvalId,
    'approvalStatus': approvalStatus?.name,
    'claimToken': claimToken,
    'receiptId': receiptId,
    'result': result,
    'errorCode': errorCode,
  };

  factory ToolCallReceipt.fromJson(Map<String, Object?> json) {
    const keys = {
      'callKey',
      'ownerId',
      'aiProfileId',
      'runId',
      'generation',
      'callId',
      'toolName',
      'argumentsDigest',
      'authorizationRevision',
      'status',
      'attempt',
      'claimCount',
      'createdAtMs',
      'updatedAtMs',
      'approvalId',
      'approvalStatus',
      'claimToken',
      'receiptId',
      'result',
      'errorCode',
    };
    if (json.keys.any((key) => !keys.contains(key)) ||
        json.length != keys.length) {
      throw const FormatException('invalid_tool_receipt_fields');
    }
    final rawStatus = _string(json, 'status');
    final status = _enumByName(ToolCallStatus.values, rawStatus, 'status');
    final rawApproval = json['approvalStatus'];
    final approvalStatus = rawApproval == null
        ? null
        : _enumByName(
            ToolApprovalStatus.values,
            _asString(rawApproval, 'approvalStatus'),
            'approvalStatus',
          );
    final rawResult = json['result'];
    final result = rawResult == null
        ? null
        : _stringKeyedMap(rawResult, 'result');
    return ToolCallReceipt(
      callKey: _string(json, 'callKey'),
      ownerId: _string(json, 'ownerId'),
      aiProfileId: _string(json, 'aiProfileId'),
      runId: _string(json, 'runId'),
      generation: _int(json, 'generation'),
      callId: _string(json, 'callId'),
      toolName: _string(json, 'toolName'),
      argumentsDigest: _string(json, 'argumentsDigest'),
      authorizationRevision: _int(json, 'authorizationRevision'),
      status: status,
      attempt: _int(json, 'attempt'),
      claimCount: _int(json, 'claimCount'),
      createdAtMs: _int(json, 'createdAtMs'),
      updatedAtMs: _int(json, 'updatedAtMs'),
      approvalId: _nullableString(json, 'approvalId'),
      approvalStatus: approvalStatus,
      claimToken: _nullableString(json, 'claimToken'),
      receiptId: _nullableString(json, 'receiptId'),
      result: result,
      errorCode: _nullableString(json, 'errorCode'),
    );
  }
}

const Object _unset = Object();

/// Handler's request: everything needed to execute or reconcile one claimed
/// call, without exposing the adapter's internal state.
final class ToolHandlerRequest {
  const ToolHandlerRequest({
    required this.invocation,
    required this.definition,
    required this.claimToken,
    required this.argumentsDigest,
  });

  final ToolInvocation invocation;
  final JingyuToolDefinition definition;
  final String claimToken;
  final String argumentsDigest;

  String get callKey => invocation.logicalKey;
}

/// Handler-level result. A thrown exception or timeout from a write handler is
/// treated as unknown, never as a safe failure.
final class ToolHandlerResult {
  const ToolHandlerResult.succeeded({
    this.output = const <String, Object?>{},
    this.receiptId,
  }) : succeeded = true,
       errorCode = null;

  const ToolHandlerResult.failed({
    this.errorCode = 'tool_failed',
    this.output,
    this.receiptId,
  }) : succeeded = false;

  final bool succeeded;
  final Map<String, Object?>? output;
  final String? receiptId;
  final String? errorCode;
}

enum ToolReconcileOutcome { succeeded, failed, notApplied, unknown }

/// Handler-level reconciliation outcome after an unknown dispatch.
final class ToolReconcileResult {
  const ToolReconcileResult.succeeded({
    this.output = const <String, Object?>{},
    this.receiptId,
  }) : outcome = ToolReconcileOutcome.succeeded,
       errorCode = null;

  const ToolReconcileResult.failed({
    this.errorCode = 'reconciled_failed',
    this.output,
    this.receiptId,
  }) : outcome = ToolReconcileOutcome.failed;

  const ToolReconcileResult.notApplied({this.receiptId})
    : outcome = ToolReconcileOutcome.notApplied,
      output = null,
      errorCode = 'not_applied';

  const ToolReconcileResult.unknown()
    : outcome = ToolReconcileOutcome.unknown,
      output = null,
      receiptId = null,
      errorCode = null;

  final ToolReconcileOutcome outcome;
  final Map<String, Object?>? output;
  final String? receiptId;
  final String? errorCode;
}

/// Executes one registered tool and optionally supplies its receipt lookup.
abstract class ToolHandler {
  Future<ToolHandlerResult> execute(ToolHandlerRequest request);

  /// Called only after an unknown result; default keeps the call unknown.
  Future<ToolReconcileResult> reconcile(ToolHandlerRequest request) async =>
      const ToolReconcileResult.unknown();
}

enum ToolEventType {
  approvalRequested,
  approvalResolved,
  callApproved,
  callDenied,
  callClaimed,
  callSucceeded,
  callFailed,
  callUnknown,
  callReconciled,
  callRevoked,
  callExpired,
  callCancelled,
  callBudgetExhausted,
}

/// Body-free event published into the bounded buffer and subscriptions.
final class ToolEvent {
  const ToolEvent({
    required this.seq,
    required this.type,
    required this.callKey,
    required this.toolName,
    required this.callId,
    required this.argumentsDigest,
    required this.generation,
    required this.atMs,
    this.authorizationRevision,
    this.approvalId,
    this.approvalStatus,
    this.status,
    this.errorCode,
    this.receiptId,
  });

  final int seq;
  final ToolEventType type;
  final String callKey;
  final String toolName;
  final String callId;
  final String argumentsDigest;
  final int generation;
  final int atMs;
  final int? authorizationRevision;
  final String? approvalId;
  final ToolApprovalStatus? approvalStatus;
  final ToolCallStatus? status;
  final String? errorCode;
  final String? receiptId;

  Map<String, Object?> toJson() => {
    'seq': seq,
    'type': type.name,
    'callKey': callKey,
    'toolName': toolName,
    'callId': callId,
    'argumentsDigest': argumentsDigest,
    'generation': generation,
    'atMs': atMs,
    'authorizationRevision': authorizationRevision,
    'approvalId': approvalId,
    'approvalStatus': approvalStatus?.name,
    'status': status?.name,
    'errorCode': errorCode,
    'receiptId': receiptId,
  };
}

/// Paginated result of the bounded event buffer.
final class ToolEventPage {
  const ToolEventPage({
    required this.events,
    required this.nextCursor,
    required this.hasMore,
    required this.needsResync,
    required this.latestSeq,
    required this.droppedEvents,
  });

  final List<ToolEvent> events;

  /// Cursor to pass as `afterSeq` on the next read.
  final int nextCursor;
  final bool hasMore;

  /// True when the requested cursor fell off the bounded buffer (or belongs to
  /// an older adapter lifetime). The caller must query receipts instead of
  /// replaying events.
  final bool needsResync;
  final int latestSeq;
  final int droppedEvents;
}

/// Poll result for one bounded live subscription.
final class ToolSubscriptionPoll {
  const ToolSubscriptionPoll({
    required this.events,
    required this.nextCursor,
    required this.active,
    required this.detached,
    this.detachReason,
  });

  final List<ToolEvent> events;
  final int nextCursor;
  final bool active;

  /// True when the consumer fell more than its pending capacity behind. The
  /// consumer must reconnect from [nextCursor] and may need a terminal query.
  final bool detached;
  final String? detachReason;
}

/// Numeric budgets are optional (`null` means unlimited).
final class ToolBudget {
  ToolBudget({this.maxCalls, this.maxCost});

  final int? maxCalls;
  final int? maxCost;
  int _usedCalls = 0;
  int _usedCost = 0;
  final Set<String> _reservedCalls = {};

  int get usedCalls => _usedCalls;
  int get usedCost => _usedCost;

  bool get hasCapacity {
    if (maxCalls != null && _usedCalls >= maxCalls!) return false;
    if (maxCost != null && _usedCost >= maxCost!) return false;
    return true;
  }

  /// Reserves once per logical call key. Returns false when exhausted.
  bool reserve(String callKey, {int cost = 1}) {
    if (_reservedCalls.contains(callKey)) return true;
    if (cost < 1) {
      throw const ToolAdapterException(
        ToolAdapterErrorCode.invalidInvocation,
        'budget cost must be >= 1',
      );
    }
    if (!hasCapacity) return false;
    if (maxCost != null && _usedCost + cost > maxCost!) return false;
    _reservedCalls.add(callKey);
    _usedCalls++;
    _usedCost += cost;
    return true;
  }
}

T _enumByName<T extends Enum>(List<T> values, String name, String field) {
  for (final value in values) {
    if (value.name == name) return value;
  }
  throw FormatException('invalid_$field');
}

String _asString(Object? value, String field) {
  if (value is! String) throw FormatException('invalid_$field');
  return value;
}

String _string(Map<String, Object?> json, String key) =>
    _asString(json[key], key);

String? _nullableString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) throw FormatException('invalid_$key');
  return value;
}

int _int(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) throw FormatException('invalid_$key');
  return value;
}

Map<String, Object?> _stringKeyedMap(Object? value, String field) {
  if (value is! Map) throw FormatException('invalid_$field');
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) throw FormatException('invalid_$field');
    result[key] = entry.value;
  }
  return Map.unmodifiable(result);
}
