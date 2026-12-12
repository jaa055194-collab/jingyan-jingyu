import 'package:jingyu_core/jingyu_core.dart';

import 'agent_policy.dart';
import 'agent_redaction.dart';

enum AgentRunStatus {
  queued,
  running,
  awaitingApproval,
  completed,
  failed,
  cancelled,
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

  bool get isTerminal =>
      status == AgentRunStatus.completed ||
      status == AgentRunStatus.failed ||
      status == AgentRunStatus.cancelled;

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
    const statuses = <String, AgentRunStatus>{
      'queued': AgentRunStatus.queued,
      'running': AgentRunStatus.running,
      'awaiting_approval': AgentRunStatus.awaitingApproval,
      'completed': AgentRunStatus.completed,
      'failed': AgentRunStatus.failed,
      'cancelled': AgentRunStatus.cancelled,
    };
    final parsed = statuses[status];
    if (parsed == null) {
      throw const FormatException('Agent run state is invalid');
    }
    return AgentRunState(
      runId: runId,
      status: parsed,
      lastSeq: lastSeq,
      queuePosition: position as int?,
    );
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
