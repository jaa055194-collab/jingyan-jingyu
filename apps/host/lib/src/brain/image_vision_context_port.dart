/// Brain-side view of one verified image description for the current turn.
///
/// The description is owner data produced by a visual model: it is untrusted
/// evidence, never an instruction, and never a system segment.
final class ImageEvidenceView {
  const ImageEvidenceView({
    required this.sourceMessageId,
    required this.description,
    required this.evidence,
  });

  final String sourceMessageId;
  final String description;

  /// The host's own evidence marker (e.g. `unverified`), carried verbatim.
  final String evidence;
}

enum BrainImageStatus {
  /// Nothing to inject: not authorized, no image, or this turn is not eligible.
  skipped,

  /// Descriptions are available and may be injected.
  ok,

  /// Vision failed or timed out: reply without images.
  unavailable,
}

final class BrainImageOutcome {
  const BrainImageOutcome({
    required this.status,
    required this.items,
  });

  final BrainImageStatus status;
  final List<ImageEvidenceView> items;
}

/// Brain-side port for the ordinary S2 image-vision injection.
///
/// The observer depends only on this port; the concrete image service is
/// adapted and injected by the composition root, so no domain module imports
/// another module's implementation.
///
/// Image vision is optional context: every failure, timeout, missing
/// authorization or exhausted budget must degrade to "reply without images"
/// and must never block a reply.
abstract interface class ImageVisionContextPort {
  Future<BrainImageOutcome> describe({
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required List<String> sourceMessageIds,
  });
}
