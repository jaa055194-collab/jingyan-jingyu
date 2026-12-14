import '../ai/image/image_vision_service.dart';
import '../brain/image_vision_context_port.dart';

/// Adapts the image vision service to the brain-side port.
///
/// composition is the only layer allowed to see both sides, so the observer
/// keeps depending on [ImageVisionContextPort] alone. The service still owns
/// every gate: authorization, accept-time stamp, recipient epoch, byte
/// verification, format and size bounds, and the local-first recipient. This
/// adapter only decides which per-message outcomes are usable evidence.
ImageVisionContextPort imageVisionContextPortFor(ImageVisionService service) =>
    _ImageVisionContextAdapter(service);

final class _ImageVisionContextAdapter implements ImageVisionContextPort {
  _ImageVisionContextAdapter(this._service);

  final ImageVisionService _service;

  @override
  Future<BrainImageOutcome> describe({
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required List<String> sourceMessageIds,
  }) async {
    final items = <ImageEvidenceView>[];
    var failed = false;
    for (final messageId in sourceMessageIds) {
      try {
        final outcome = await _service.describe(
          ownerId: ownerAccountId,
          aiProfileId: aiProfileId,
          conversationId: conversationId,
          sourceMessageId: messageId,
        );
        if (outcome.isOk && outcome.description != null) {
          items.add(
            ImageEvidenceView(
              sourceMessageId: messageId,
              description: outcome.description!,
              evidence: outcome.evidence,
            ),
          );
        }
      } catch (_) {
        // One failing message must not stop the others, and must never block
        // the reply: the caller simply gets fewer (or no) descriptions.
        failed = true;
      }
    }
    if (items.isNotEmpty) {
      return BrainImageOutcome(status: BrainImageStatus.ok, items: items);
    }
    return BrainImageOutcome(
      status: failed ? BrainImageStatus.unavailable : BrainImageStatus.skipped,
      items: const [],
    );
  }
}
