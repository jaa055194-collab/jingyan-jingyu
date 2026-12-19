import 'package:jingyu_core/jingyu_core.dart';

import '../ai/image/image_vision_module.dart';
import '../ai/image/image_vision_service.dart';
import '../messages/attachments.dart';
import '../storage/image_vision_ports.dart';
import 'composition_inputs.dart';
import 'media_ports.dart';
import 'usage_recording.dart';

/// P5 图片视觉理解（宿主侧首片）装配：
/// * 字节读取复用既有附件服务（owner 作用域、大小/SHA/格式校验）；
/// * 接收方快照与描述端口复用媒体绑定解析；远程目标在图片模块二次校验后
///   仍会在这里被拒绝，保证未授权时零出站；
/// * 只暴露 owner-only 许可路由，不接回复链（后续切片）。
typedef ImageVisionInputs = ({
  StoragePorts storage,
  Clock clock,
  AuthPorts auth,
  AttachmentService attachments,
});

typedef ImageVisionComposition = ({
  OwnerImageVisionModule module,
  ImageVisionService service,
});

ImageVisionComposition composeImageVision(ImageVisionInputs inputs) {
  final storage = inputs.storage;
  // T4: recorder resolver for reply-chain image vision. Noop when the AI has no
  // complete budget configuration; the real ledger owns admission otherwise.
  recorder({required String ownerId, required AiId ai}) => usageRecorderFor(
    db: storage.database,
    clock: inputs.clock,
    ownerId: ownerId,
    ai: ai,
  );
  final describe = imageDescribeFor(
    database: storage.database,
    cipher: storage.cipher,
    urlGuard: storage.urlGuard,
    clock: inputs.clock,
    usageRecorderFor: recorder,
  );
  final service = ImageVisionService(
    database: storage.database,
    clock: inputs.clock,
    readBytes:
        ({
          required attachmentId,
          required ownerId,
          required conversationId,
        }) async => (await inputs.attachments.readVisibleImageContent(
          viewerAccountId: ownerId,
          attachmentId: attachmentId,
          conversationId: conversationId,
          maxBytes: ImageVisionService.maxBytes,
        )).map(
          (content) => ImageAttachmentBytes(
            bytes: content.bytes,
            mime: content.mime,
            size: content.size,
            sha256: content.sha256,
          ),
        ),
    recipient: imageRecipientFor(
      database: storage.database,
      cipher: storage.cipher,
      urlGuard: storage.urlGuard,
      clock: inputs.clock,
    ),
    describe: ({
      required ownerId,
      required aiProfileId,
      required bytes,
      required mime,
      required allowRemote,
      required remoteRecipient,
    }) => describe(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      bytes: bytes,
      mime: mime,
      allowRemote: allowRemote,
      remoteRecipient: remoteRecipient,
    ),
    describeWithUsage: ({
      required ownerId,
      required aiProfileId,
      required bytes,
      required mime,
      required allowRemote,
      required remoteRecipient,
      required usage,
    }) => describe(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      bytes: bytes,
      mime: mime,
      allowRemote: allowRemote,
      remoteRecipient: remoteRecipient,
      usage: usage,
    ),
  );
  return (
    module: OwnerImageVisionModule(service, inputs.auth.authenticate),
    service: service,
  );
}
