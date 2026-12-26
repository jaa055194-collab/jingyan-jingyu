import '../owner_files/agent_owner_files.dart';
import '../messages/attachments.dart';

AgentOwnerFileAttachmentPort agentOwnerFileAttachmentPort(
  AttachmentService attachments,
) => (
  initiateUpload: attachments.initiateUpload,
  uploadChunk: attachments.uploadChunk,
  completeUpload: attachments.completeUpload,
  abortUpload: attachments.abortUpload,
  deleteAttachment: attachments.deleteAttachment,
  readTextContent:
      ({
        required ownerAccountId,
        required attachmentId,
        maxBytes = 256 * 1024,
      }) async =>
          (await attachments.readOwnTextContent(
            ownerAccountId: ownerAccountId,
            attachmentId: attachmentId,
            maxBytes: maxBytes,
          )).map(
            (content) => <String, Object?>{
              'mime': content.mime,
              'size': content.size,
              'sha256': content.sha256,
              'bytes': content.bytes,
            },
          ),
);
