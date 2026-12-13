import 'package:jingyu_core/jingyu_core.dart';

import 'agent_policy.dart';
import 'agent_redaction.dart';

/// One host-owned run status.
///
/// The wire names are a closed set: a value this build does not know rejects
/// the payload instead of rendering an unlabelled state.
enum AgentRunStatus {
  queued('queued'),
  running('running'),
  awaitingApproval('awaiting_approval'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const AgentRunStatus(this.wire);

  /// The exact string the host projects for this status.
  final String wire;

  /// True once the host will not emit another event for the run.
  bool get isTerminal =>
      this == AgentRunStatus.completed ||
      this == AgentRunStatus.failed ||
      this == AgentRunStatus.cancelled;

  static AgentRunStatus parse(Object? raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    throw const FormatException('Agent run state is invalid');
  }
}

final class AgentRunState {
  const AgentRunState({
    required this.runId,
    required this.status,
    required this.lastSeq,
    this.queuePosition,
  });

  final String runId;
  final AgentRunStatus status;
  final int lastSeq;

  /// 1-based position among the host's durably queued runs; null unless queued.
  final int? queuePosition;

  bool get isTerminal => status.isTerminal;

  factory AgentRunState.fromJson(Map<String, Object?> json) {
    final runId = json['runId'];
    final status = json['status'];
    final lastSeq = json['lastSeq'] ?? 0;
    final position = json['queuePosition'];
    if (runId is! String ||
        status is! String ||
        lastSeq is! int ||
        lastSeq < 0 ||
        (position != null && (position is! int || position < 1))) {
      throw const FormatException('Agent run state is invalid');
    }
    validateId(runId, kind: 'run');
    return AgentRunState(
      runId: runId,
      status: AgentRunStatus.parse(status),
      lastSeq: lastSeq,
      queuePosition: position as int?,
    );
  }
}

/// One metadata-only row of the owner's Agent run history.
///
/// The host projects this view from its `agent_runs` table and never reads a
/// message body, tool argument or event payload for it. Parsing is strict: a
/// wrong type, an unknown status, a non-UTC timestamp or a negative counter
/// rejects the page instead of rendering a half-trusted row.
final class AgentRunSummary {
  const AgentRunSummary({
    required this.runId,
    required this.aiId,
    required this.conversationId,
    required this.status,
    required this.policyRevision,
    required this.toolsExecuted,
    required this.createdAt,
    required this.updatedAt,
    this.completedAt,
    this.errorCode,
    this.finalMessageId,
  });

  /// Smallest page size the host list route accepts.
  static const minLimit = 1;

  /// Largest page size the host list route accepts.
  static const maxLimit = 50;

  /// Page size used when the caller does not narrow it.
  static const defaultLimit = 20;

  /// A fixed host failure code is short; a longer string is not a code this
  /// build can attribute, so the row is rejected.
  static const _maxErrorCodeLength = 128;

  final String runId;
  final String aiId;
  final String conversationId;
  final AgentRunStatus status;
  final int policyRevision;
  final int toolsExecuted;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Set once the host finished the run; absent while it is still active.
  final DateTime? completedAt;

  /// The host's fixed neutral failure code, e.g. `queue_full`.
  final String? errorCode;

  /// The message the host appended for a successful run, when it did.
  final String? finalMessageId;

  bool get isTerminal => status.isTerminal;

  factory AgentRunSummary.fromJson(Object? raw) {
    if (raw is! Map || raw.keys.any((key) => key is! String)) {
      throw const FormatException('Agent run history is invalid');
    }
    final json = raw.cast<String, Object?>();
    final runId = json['runId'];
    final aiId = json['aiId'];
    final conversationId = json['conversationId'];
    final policyRevision = json['policyRevision'];
    final toolsExecuted = json['toolsExecuted'];
    final errorCode = json['errorCode'];
    final finalMessageId = json['finalMessageId'];
    if (runId is! String ||
        aiId is! String ||
        conversationId is! String ||
        policyRevision is! int ||
        policyRevision < 0 ||
        toolsExecuted is! int ||
        toolsExecuted < 0 ||
        (errorCode != null &&
            (errorCode is! String ||
                errorCode.isEmpty ||
                errorCode.length > _maxErrorCodeLength)) ||
        (finalMessageId != null && finalMessageId is! String)) {
      throw const FormatException('Agent run history is invalid');
    }
    validateId(runId, kind: 'run');
    validateId(aiId, kind: 'ai');
    validateId(conversationId, kind: 'conversation');
    if (finalMessageId case final String messageId) {
      validateId(messageId, kind: 'message');
    }
    final createdAt = _timestamp(json['createdAt']);
    final updatedAt = _timestamp(json['updatedAt']);
    final rawCompletedAt = json['completedAt'];
    final completedAt = rawCompletedAt == null
        ? null
        : _timestamp(rawCompletedAt);
    if (updatedAt.isBefore(createdAt) ||
        (completedAt != null && completedAt.isBefore(createdAt))) {
      throw const FormatException('Agent run history is invalid');
    }
    return AgentRunSummary(
      runId: runId,
      aiId: aiId,
      conversationId: conversationId,
      status: AgentRunStatus.parse(json['status']),
      policyRevision: policyRevision,
      toolsExecuted: toolsExecuted,
      createdAt: createdAt,
      updatedAt: updatedAt,
      completedAt: completedAt,
      errorCode: errorCode as String?,
      finalMessageId: finalMessageId as String?,
    );
  }

  static DateTime _timestamp(Object? value) {
    if (value is! String || !value.endsWith('Z')) {
      throw const FormatException('Agent run history is invalid');
    }
    final parsed = DateTime.tryParse(value);
    if (parsed == null) {
      throw const FormatException('Agent run history is invalid');
    }
    return parsed.toUtc();
  }
}

/// The newest-first page returned by `GET /api/v1/agent-runs`.
///
/// The host already scopes rows to the authenticated owner; this parser only
/// enforces the bounded, metadata-only shape and the documented order.
final class AgentRunHistoryPage {
  const AgentRunHistoryPage(this.runs);

  final List<AgentRunSummary> runs;

  bool get isEmpty => runs.isEmpty;

  factory AgentRunHistoryPage.fromJson(Object? raw) {
    if (raw is! Map || raw.keys.any((key) => key is! String)) {
      throw const FormatException('Agent run history is invalid');
    }
    final rows = raw.cast<String, Object?>()['runs'];
    if (rows is! List || rows.length > AgentRunSummary.maxLimit) {
      throw const FormatException('Agent run history is invalid');
    }
    final runs = <AgentRunSummary>[
      for (final row in rows) AgentRunSummary.fromJson(row),
    ];
    for (var index = 1; index < runs.length; index++) {
      // The host orders by `created_at DESC, id DESC`. A page that breaks that
      // order cannot be presented as "newest first" without lying about it.
      if (runs[index].createdAt.isAfter(runs[index - 1].createdAt)) {
        throw const FormatException('Agent run history order is invalid');
      }
    }
    return AgentRunHistoryPage(List<AgentRunSummary>.unmodifiable(runs));
  }
}

enum AgentRunEventType {
  runStarted,
  runQueued,
  textDelta,
  toolRequested,
  toolRunning,
  toolResult,
  approvalRequested,
  approvalResolved,
  runCompleted,
  runFailed,
  runCancelled,
  unknown,
}

enum AgentApprovalDecision { once, always, deny }

final class AgentApprovalRequest {
  const AgentApprovalRequest({
    required this.approvalId,
    required this.toolCallId,
    required this.toolName,
    required this.tier,
    required this.argumentsSummary,
    required this.reason,
    required this.expiresAt,
    this.resolvedDecision,
    this.deniedByTimeout = false,
    this.preview,
    this.previewTruncated = false,
  });

  final String approvalId;
  final String toolCallId;
  final String toolName;
  final AgentToolTier tier;
  final String argumentsSummary;
  final String reason;
  final DateTime expiresAt;
  final AgentApprovalDecision? resolvedDecision;
  final bool deniedByTimeout;

  /// The write payload the owner is about to approve, verbatim and unmasked.
  /// Null on every non-write approval and on a malformed host value.
  final String? preview;
  final bool previewTruncated;

  bool get isResolved => resolvedDecision != null || deniedByTimeout;

  bool isExpired(DateTime now) =>
      !isResolved && !now.toUtc().isBefore(expiresAt.toUtc());

  bool get offersSessionAllow => tier == AgentToolTier.read;

  AgentApprovalRequest copyWith({
    AgentApprovalDecision? resolvedDecision,
    bool? deniedByTimeout,
  }) => AgentApprovalRequest(
    approvalId: approvalId,
    toolCallId: toolCallId,
    toolName: toolName,
    tier: tier,
    argumentsSummary: argumentsSummary,
    reason: reason,
    expiresAt: expiresAt,
    resolvedDecision: resolvedDecision ?? this.resolvedDecision,
    deniedByTimeout: deniedByTimeout ?? this.deniedByTimeout,
    // The preview outlives the decision: the owner keeps seeing what they
    // approved (or denied) after approval_resolved.
    preview: preview,
    previewTruncated: previewTruncated,
  );
}

final class AgentRunEvent {
  const AgentRunEvent({
    required this.seq,
    required this.runId,
    required this.at,
    required this.type,
    this.wireType,
    this.text,
    this.toolCallId,
    this.toolName,
    this.tier,
    this.argumentsSummary,
    this.resultSummary,
    this.reason,
    this.approvalId,
    this.expiresAt,
    this.decision,
    this.ok,
    this.message,
    this.preview,
    this.previewTruncated = false,
    this.queuePosition,
  });

  final int seq;
  final String runId;
  final DateTime at;
  final AgentRunEventType type;
  final String? wireType;
  final String? text;
  final String? toolCallId;
  final String? toolName;
  final AgentToolTier? tier;
  final String? argumentsSummary;
  final String? resultSummary;
  final String? reason;
  final String? approvalId;
  final DateTime? expiresAt;
  final AgentApprovalDecision? decision;
  final bool? ok;
  final String? message;

  /// The write payload of an approval_requested event, verbatim. It is never
  /// masked: an approval the owner cannot read is not an informed approval.
  final String? preview;
  final bool previewTruncated;

  /// Rune cap applied again on the client, whatever the host sent.
  static const previewCap = 280;

  static final _previewControls = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

  /// 1-based queue position carried by a `run_queued` event.
  final int? queuePosition;

  static const _types = <String, AgentRunEventType>{
    'run_started': AgentRunEventType.runStarted,
    'run_queued': AgentRunEventType.runQueued,
    'text_delta': AgentRunEventType.textDelta,
    'tool_requested': AgentRunEventType.toolRequested,
    'tool_running': AgentRunEventType.toolRunning,
    'tool_result': AgentRunEventType.toolResult,
    'approval_requested': AgentRunEventType.approvalRequested,
    'approval_resolved': AgentRunEventType.approvalResolved,
    'run_completed': AgentRunEventType.runCompleted,
    'run_failed': AgentRunEventType.runFailed,
    'run_cancelled': AgentRunEventType.runCancelled,
  };

  factory AgentRunEvent.fromJson(Map<String, Object?> json) {
    final seq = json['seq'];
    final runId = json['runId'];
    final rawType = json['type'];
    final rawAt = json['at'];
    if (seq is! int ||
        seq < 1 ||
        runId is! String ||
        rawType is! String ||
        rawAt is! String) {
      throw const FormatException('Agent event is invalid');
    }
    validateId(runId, kind: 'run');

    String? string(String name, {bool id = false}) {
      final value = json[name];
      if (value == null) return null;
      if (value is! String) {
        throw const FormatException('Agent event is invalid');
      }
      if (id && value.isNotEmpty) validateId(value, kind: name);
      return value;
    }

    // The tier is the one lenient field of this parser. The host now emits the
    // client tier vocabulary, but an older host still sends the harness alias
    // `exec` and a newer host may send a name this build does not know; both
    // map to the most restrictive client tier so an approval never kills the
    // run stream. Every other field below stays strict.
    final tier = switch (json['tier']) {
      null => null,
      'read' => AgentToolTier.read,
      'write' => AgentToolTier.write,
      'external' => AgentToolTier.external,
      'execute' || 'exec' => AgentToolTier.execute,
      _ => AgentToolTier.execute,
    };
    final decisionName = string('decision');
    final decision = switch (decisionName) {
      null => null,
      'once' => AgentApprovalDecision.once,
      'always' || 'session-allow' => AgentApprovalDecision.always,
      'deny' => AgentApprovalDecision.deny,
      _ => throw const FormatException('Agent approval decision is invalid'),
    };
    final expires = string('expiresAt');
    final ok = json['ok'];
    final isError = json['isError'];
    final position = json['position'];
    if ((ok != null && ok is! bool) ||
        (isError != null && isError is! bool) ||
        (position != null && (position is! int || position < 1))) {
      throw const FormatException('Agent event is invalid');
    }
    String? summary(String name) {
      final value = string(name);
      return value == null ? null : AgentSafeSummary.summarize(value);
    }

    // C1 write preview. Only an approval_requested event with a write tier may
    // carry it, and the value is type-tolerant: a malformed preview is dropped
    // and the event still parses, so a bad host field can never kill the run
    // stream. The text is re-capped here and deliberately NOT masked — an
    // approval the owner cannot read is not an informed approval.
    String? preview;
    var previewTruncated = false;
    if (rawType == 'approval_requested' && tier == AgentToolTier.write) {
      final rawPreview = json['preview'];
      if (rawPreview is String) {
        final runes = rawPreview
            .replaceAll(_previewControls, '')
            .runes
            .toList();
        if (runes.isNotEmpty) {
          previewTruncated =
              json['previewTruncated'] == true || runes.length > previewCap;
          preview = String.fromCharCodes(runes.take(previewCap));
        }
      }
    }

    return AgentRunEvent(
      seq: seq,
      runId: runId,
      at: _utc(rawAt),
      type: _types[rawType] ?? AgentRunEventType.unknown,
      wireType: rawType,
      text: string('text') ?? string('delta'),
      toolCallId: string('toolCallId', id: true) ?? string('callId', id: true),
      toolName: string('toolName'),
      tier: tier,
      argumentsSummary: summary('argumentsSummary'),
      resultSummary: summary('resultSummary'),
      reason: summary('reason'),
      approvalId: string('approvalId', id: true),
      expiresAt: expires == null ? null : _utc(expires),
      decision: decision,
      ok: ok as bool? ?? (isError == null ? null : !(isError as bool)),
      message: summary('message') ?? summary('errorCode'),
      preview: preview,
      previewTruncated: previewTruncated,
      queuePosition: position as int?,
    );
  }

  static DateTime _utc(String value) {
    if (!value.endsWith('Z')) {
      throw const FormatException('Agent event timestamp must be UTC');
    }
    final parsed = DateTime.tryParse(value);
    if (parsed == null) throw const FormatException('Agent event is invalid');
    return parsed.toUtc();
  }
}
