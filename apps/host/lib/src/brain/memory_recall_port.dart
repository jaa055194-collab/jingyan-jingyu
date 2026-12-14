/// Brain-side view of one verified recall evidence item. `text` and quotes are
/// owner data: the caller must inject them as untrusted user content, never as
/// instructions.
final class RecallEvidenceView {
  const RecallEvidenceView({
    required this.kind,
    required this.id,
    required this.text,
    required this.date,
    required this.quotes,
  });

  /// `memory` or `message`, rendered for the untrusted segment only.
  final String kind;
  final String id;
  final String text;
  final String? date;
  final List<({String messageId, String text, String sentAt})> quotes;
}

enum BrainRecallStatus {
  /// The planner decided this turn does not need recall.
  skipped,

  /// Recall ran and found nothing usable: the caller must still reply as
  /// usual, marking the turn as "no earlier record verified" so past facts
  /// are not invented.
  noEvidence,

  /// Evidence is available and may be injected.
  ok,

  /// Recall failed or timed out: the caller must reply without evidence.
  unavailable,

  /// The grant went stale or the purpose is not authorised: reply without
  /// evidence.
  blocked,
}

final class BrainRecallOutcome {
  const BrainRecallOutcome({
    required this.status,
    required this.items,
    required this.allowedIds,
    this.skipReason,
  });

  final BrainRecallStatus status;
  final List<RecallEvidenceView> items;

  /// Every source id the caller may cite in this turn. A reply that references
  /// anything outside this set must not be published.
  final Set<String> allowedIds;
  final String? skipReason;
}

/// Brain-side port for the ordinary S2 recall path.
///
/// The observer depends only on this port; the concrete recall service is
/// adapted and injected by the composition root, so no domain module imports
/// another module's implementation.
///
/// Recall is optional context: every failure, timeout or missing authorisation
/// must degrade to "no evidence, reply as usual" and must never block a reply.
abstract interface class MemoryRecallPort {
  Future<BrainRecallOutcome> recall({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
    required String currentText,
    required String requestId,
    required DateTime now,
    required int batchMinSeq,
    required List<String> batchMessageIds,
    required List<String> excludeMessageIds,
  });
}
