import 'package:jingyu_core/jingyu_core.dart';

import 'database.dart';

/// Accept-time hook that stamps an eligible owner image message for visual
/// understanding. Defined in the shared kernel so the message-accept path and
/// the image module never import each other.
///
/// The hook must never fail the message: an image without a stamp stays an
/// ordinary chat message, it just has no AI understanding eligibility.
typedef ImageSourceStamper =
    Future<void> Function({
      required Tx tx,
      required String sourceMessageId,
      required String ownerAccountId,
      required String aiProfileId,
      required String aiAccountId,
      required String conversationId,
      required int grantRevision,
      required Map<String, Object?> body,
    });

/// Late-bound holder: the accept path is composed before the image module
/// exists, so the real stamper is assigned once it is built.
final class ImageSourceStamperSlot {
  ImageSourceStamper? stamper;

  Future<void> call({
    required Tx tx,
    required String sourceMessageId,
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
    required Map<String, Object?> body,
  }) async {
    final current = stamper;
    if (current == null) return;
    await current(
      tx: tx,
      sourceMessageId: sourceMessageId,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      grantRevision: grantRevision,
      body: body,
    );
  }
}

/// Bounded, verified attachment bytes handed to the visual port.
final class ImageAttachmentBytes {
  const ImageAttachmentBytes({
    required this.bytes,
    required this.mime,
    required this.size,
    required this.sha256,
  });

  final List<int> bytes;
  final String mime;
  final int size;
  final String sha256;
}

/// Current visual/chat recipient snapshot for one owner+AI. Epoch changes mean
/// the receiving side changed and every stored grant/stamp must be invalidated.
final class ImageRecipient {
  const ImageRecipient({
    required this.visionEpoch,
    required this.chatEpoch,
    required this.label,
    required this.remote,
    required this.available,
  });

  final int visionEpoch;
  final int chatEpoch;
  final String label;
  final bool remote;
  final bool available;
}

typedef ImageBytesReader =
    Future<Result<ImageAttachmentBytes>> Function({
      required String attachmentId,
      required String ownerId,
      required String conversationId,
    });

typedef ImageRecipientResolver =
    Future<ImageRecipient> Function({
      required String ownerId,
      required String aiProfileId,
    });

typedef ImageDescribePort =
    Future<Result<String>> Function({
      required String ownerId,
      required String aiProfileId,
      required List<int> bytes,
      required String mime,
      required bool allowRemote,
      required String? remoteRecipient,
    });
