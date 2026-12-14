import '../ai/memory/memory_recall_service.dart';
import '../ai/memory/memory_recall_types.dart';
import '../ai/memory/owner_recall_authorization.dart';
import '../brain/memory_recall_port.dart';

/// The three owner-facing tiers mapped to concrete recall limits.
///
/// `safe` is the untouched existing configuration: a negative is never
/// injected. The two other tiers are an explicit owner choice with their own
/// disclosure. The logit gate stays off in every tier.
RecallLimits recallLimitsForPreset(RecallPreset preset) => switch (preset) {
  RecallPreset.safe => const RecallLimits(),
  RecallPreset.balanced => const RecallLimits(
    memorySemanticMin: 0.62,
    messageSemanticMin: 0.70,
    semanticMarginMin: 0.05,
  ),
  RecallPreset.memoryFirst => const RecallLimits(
    memorySemanticMin: 0.55,
    messageSemanticMin: 0.60,
    semanticMarginMin: 0,
  ),
};

/// Adapts the recall service to the brain-side port.
///
/// composition is the only layer allowed to see both sides, so the observer
/// keeps depending on [MemoryRecallPort] alone. The recall purpose is always
/// `s2Recall`: it is planned like a chat turn and authorised on its own, so a
/// later per-AI grant cannot be inherited from another purpose.
MemoryRecallPort memoryRecallPortFor(
  MemoryRecallService service, {
  OwnerRecallAuthorization? authorization,
}) => _MemoryRecallAdapter(service, authorization);

final class _MemoryRecallAdapter implements MemoryRecallPort {
  _MemoryRecallAdapter(this._service, this._authorization);

  final MemoryRecallService _service;
  final OwnerRecallAuthorization? _authorization;

  @override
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
  }) async {
    // The tier only shapes the limits; authorization itself is still decided
    // inside the service, so a disabled switch never recalls in any tier.
    var limits = const RecallLimits();
    try {
      final preset = await _authorization?.presetFor(
        owner: ownerAccountId,
        aiId: aiProfileId,
      );
      if (preset != null) limits = recallLimitsForPreset(preset);
    } catch (_) {
      // Fail closed to the safe tier: a settings read problem can only make
      // recall more conservative, never block the reply.
    }
    final outcome = await _service.recall(
      RecallRequest(
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        conversationId: conversationId,
        grantRevision: grantRevision,
        purpose: RecallPurpose.s2Recall,
        currentText: currentText,
        requestId: requestId,
        now: now,
        batchMinSeq: batchMinSeq,
        batchMessageIds: batchMessageIds,
        excludeMessageIds: excludeMessageIds,
        limits: limits,
      ),
    );
    final items = <RecallEvidenceView>[
      for (final item in outcome.items)
        RecallEvidenceView(
          kind: item.kind.name,
          id: item.id,
          text: item.text,
          date: item.date,
          quotes: [
            for (final quote in item.quotes)
              (
                messageId: quote.messageId,
                text: quote.text,
                sentAt: quote.sentAt,
              ),
          ],
        ),
    ];
    return BrainRecallOutcome(
      status: switch (outcome.status) {
        RecallStatus.skipped => BrainRecallStatus.skipped,
        RecallStatus.noEvidence => BrainRecallStatus.noEvidence,
        RecallStatus.ok => BrainRecallStatus.ok,
        RecallStatus.unavailable => BrainRecallStatus.unavailable,
        RecallStatus.blockedStale => BrainRecallStatus.blocked,
      },
      items: items,
      allowedIds: {
        for (final item in outcome.items) item.id,
        for (final item in outcome.items)
          for (final quote in item.quotes) quote.messageId,
      },
      skipReason: outcome.skipReason,
    );
  }
}
