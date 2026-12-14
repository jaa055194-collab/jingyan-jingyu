import '../ai/memory/memory_recall_service.dart';
import '../ai/memory/memory_recall_types.dart';
import '../brain/memory_recall_port.dart';

/// Adapts the recall service to the brain-side port.
///
/// composition is the only layer allowed to see both sides, so the observer
/// keeps depending on [MemoryRecallPort] alone. The recall purpose is always
/// `s2Recall`: it is planned like a chat turn and authorised on its own, so a
/// later per-AI grant cannot be inherited from another purpose.
MemoryRecallPort memoryRecallPortFor(MemoryRecallService service) =>
    _MemoryRecallAdapter(service);

final class _MemoryRecallAdapter implements MemoryRecallPort {
  _MemoryRecallAdapter(this._service);

  final MemoryRecallService _service;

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
