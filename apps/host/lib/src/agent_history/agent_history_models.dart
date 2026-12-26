/// R3/G8 — read-only projection of the retired host Agent's durable history.
///
/// These types deliberately contain no execution, recovery, approval or event
/// subscription API. They are a copy of the old broker's *read* projection only.
library;

/// Status recorded on the retained `agent_runs` row.
enum AgentRunStatus {
  queued('queued'),
  running('running'),
  awaitingApproval('awaiting_approval'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const AgentRunStatus(this.wire);

  final String wire;

  static AgentRunStatus parse(Object? raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    throw const FormatException('Unknown recorded agent run status');
  }
}

/// Metadata-only run view. No message body, tool arguments or event payload is
/// ever read for this projection.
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
    required this.lastSeq,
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

  /// Highest persisted event sequence of the run. History only: there is no
  /// live stream behind this number after retirement.
  final int lastSeq;

  final String? errorCode;
  final String? finalMessageId;
  final DateTime? completedAt;

  /// Recorded position among the frozen queued rows; null when not queued.
  final int? queuePosition;

  final String? deliveryStatus;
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
    'lastSeq': lastSeq,
    'errorCode': ?errorCode,
    'finalMessageId': ?finalMessageId,
    'completedAt': ?completedAt?.toUtc().toIso8601String(),
    'queuePosition': ?queuePosition,
    'deliveryStatus': ?deliveryStatus,
    'deliveryErrorCode': ?deliveryErrorCode,
  };
}
