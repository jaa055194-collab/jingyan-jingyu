import '../ai/memory/memory_recall_service.dart';
import '../ai/memory/memory_recall_types.dart';
import '../ai/memory/owner_recall_authorization.dart';
import '../brain/memory_recall_port.dart';

/// The three owner-facing tiers mapped to concrete recall limits.
///
/// `safe` is the untouched existing configuration: no tier relaxes a gate by
/// default and production semantics stay exactly as they are. The two other
/// tiers are an explicit owner choice with their own disclosure.
///
/// Numbers below are one same-tool, same-fixture measurement on
/// `zh_golden_v2.json` (60 positives / 70 negatives, local Kurolace,
/// `--reranker=off`, matching the production Agent composition):
///
/// | tier        | memorySemanticMin | messageSemanticMin | marginMin | Recall@10 | hit@5 | negative refusal |
/// |-------------|-------------------|--------------------|-----------|-----------|-------|------------------|
/// | safe        | 0.68 (unchanged)  | 0.76 (unchanged)   | 0         | 0.633     | 0.633 | 0.90             |
/// | balanced    | 0.65              | 0.73               | 0.10      | 0.683     | 0.683 | 0.871            |
/// | memoryFirst | 0.55              | 0.60               | 0         | 0.80      | 0.80  | 0.243            |
///
/// The tiers differ in Recall@10, hit@5 and negative refusal. Note that the
/// default tier measures 0.90 refusal on v2, not 100%: "no false injection" is
/// the design intent of the default tier (it relaxes nothing), not a measured
/// guarantee. The 1.0 figure belongs to the older v1 fixture and pre-#390 tool
/// and is not comparable. The logit gate stays off in every tier.
RecallLimits recallLimitsForPreset(
  RecallPreset preset, {
  int? maxSelectedMemories,
  int? maxSelectedMessages,
}) {
  final base = switch (preset) {
    RecallPreset.safe => const RecallLimits(),
    RecallPreset.balanced => const RecallLimits(
      memorySemanticMin: 0.65,
      messageSemanticMin: 0.73,
      semanticMarginMin: 0.10,
    ),
    RecallPreset.memoryFirst => const RecallLimits(
      memorySemanticMin: 0.55,
      messageSemanticMin: 0.60,
      semanticMarginMin: 0,
    ),
  };
  if (maxSelectedMemories == null && maxSelectedMessages == null) return base;
  return RecallLimits(
    maxMemoryCandidates: base.maxMemoryCandidates,
    maxMessageCandidates: base.maxMessageCandidates,
    maxFused: base.maxFused,
    maxSelectedMemories: maxSelectedMemories ?? base.maxSelectedMemories,
    maxSelectedMessages: maxSelectedMessages ?? base.maxSelectedMessages,
    maxEvidenceBytes: base.maxEvidenceBytes,
    rrfK: base.rrfK,
    memoryLexicalMin: base.memoryLexicalMin,
    memorySemanticMin: base.memorySemanticMin,
    messageLexicalMin: base.messageLexicalMin,
    messageSemanticMin: base.messageSemanticMin,
    semanticMarginMin: base.semanticMarginMin,
    rerankLogitMin: base.rerankLogitMin,
    logitGateAllEvidence: base.logitGateAllEvidence,
    categoryThresholds: base.categoryThresholds,
    rerankMinBlended: base.rerankMinBlended,
  );
}

/// Adapts the recall service to the brain-side port.
///
/// composition is the only layer allowed to see both sides, so the observer
/// keeps depending on [MemoryRecallPort] alone. The recall purpose is always
/// `s2Recall`: it is planned like a chat turn and authorised on its own, so a
/// later per-AI grant cannot be inherited from another purpose.
MemoryRecallPort memoryRecallPortFor(
  MemoryRecallService service, {
  OwnerRecallAuthorization? authorization,
  RecallLimits? limits,
}) => _MemoryRecallAdapter(service, authorization, limits);

final class _MemoryRecallAdapter implements MemoryRecallPort {
  _MemoryRecallAdapter(this._service, this._authorization, this._limits);

  final MemoryRecallService _service;
  final OwnerRecallAuthorization? _authorization;

  /// Test-only override kept for the merged S2 semantic suite; production
  /// never passes it, so the tier alone decides the limits.
  final RecallLimits? _limits;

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
    var limits = _limits ?? const RecallLimits();
    if (_limits == null) {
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
