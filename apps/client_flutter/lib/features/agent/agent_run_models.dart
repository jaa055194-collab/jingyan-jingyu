import 'package:jingyu_core/jingyu_core.dart';

/// One retained host-Agent run status.
enum AgentRunStatus {
  queued('queued'),
  running('running'),
  awaitingApproval('awaiting_approval'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const AgentRunStatus(this.wire);

  final String wire;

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

/// One metadata-only row of the owner's retired Agent run history.
///
/// Parsing is strict: a wrong type, an unknown status, a non-UTC timestamp or a
/// negative counter rejects the page instead of rendering a half-trusted row.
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

  static const minLimit = 1;
  static const maxLimit = 50;
  static const defaultLimit = 20;
  static const _maxErrorCodeLength = 128;

  final String runId;
  final String aiId;
  final String conversationId;
  final AgentRunStatus status;
  final int policyRevision;
  final int toolsExecuted;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? completedAt;
  final String? errorCode;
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
      if (runs[index].createdAt.isAfter(runs[index - 1].createdAt)) {
        throw const FormatException('Agent run history order is invalid');
      }
    }
    return AgentRunHistoryPage(List<AgentRunSummary>.unmodifiable(runs));
  }
}
