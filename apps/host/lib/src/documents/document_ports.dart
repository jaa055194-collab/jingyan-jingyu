/// Narrow attachment boundary used by the R3/D2 document library.
///
/// Kept in `src/documents` so the architecture import gate never needs a new
/// `documents -> messages` edge: the composition root supplies the real
/// `AttachmentService` methods, exactly like `agentOwnerFileAttachmentPort`.
library;

import 'package:jingyu_core/jingyu_core.dart';

/// Chunked binary upload/delete of one owner attachment.
typedef HostDocumentAttachmentPort = ({
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String mime,
    required int size,
    required String kind,
    String? conversationId,
  })
  initiateUpload,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String uploadId,
    required int index,
    required List<int> bytes,
  })
  uploadChunk,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String uploadId,
    String? expectedSha256,
  })
  completeUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String uploadId,
  })
  abortUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String attachmentId,
  })
  deleteAttachment,
});
