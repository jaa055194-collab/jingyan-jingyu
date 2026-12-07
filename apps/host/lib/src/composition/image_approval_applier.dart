import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/diary.dart';
import '../ai/companion/companion_support.dart';
import '../ai/companion/image_approval.dart';
import '../messages/attachments.dart';
import '../moments/moments_module.dart';
import '../moments/moments_service.dart';
import '../storage/database.dart';

/// AC-12 生图审批的跨域组合：M06 只定义审批协议，实际日记/朋友圈写入与
/// 附件复制由宿主装配提供。
final class ImageApprovalComposition {
  const ImageApprovalComposition({
    required DiaryService diary,
    required MomentService moments,
    required AttachmentService attachments,
  }) : _diary = diary,
       _moments = moments,
       _attachments = attachments;

  final DiaryService _diary;
  final MomentService _moments;
  final AttachmentService _attachments;

  /// 朋友圈审批先在事务外把 owner 原图复制成 AI 名下附件。
  ///
  /// 复制失败返回 Err，审批保持 pending；若后续 applier 或裁决失败，组合层
  /// 的 discard 会尽力删除这份已复制附件，避免留下无引用的孤立附件。
  Future<Result<ImageApprovalPreparedAttachment>> prepareMomentAttachment({
    required String ownerAccountId,
    required String aiAccountId,
    required String approvalId,
    required String generationId,
    required Map<String, Object?> payload,
  }) async {
    final sourceAttachmentId = payload['attachmentId'];
    if (sourceAttachmentId is! String || !isValidId(sourceAttachmentId)) {
      return err(FailureCode.invalidArgument, 'Invalid moment attachment');
    }
    final copied = await _attachments.copyImageToAccount(
      ownerAccountId: ownerAccountId,
      sourceAttachmentId: sourceAttachmentId,
      recipientAccountId: aiAccountId,
    );
    if (copied.isErr) return Err(copied.failureOrNull!);
    final attachmentId = copied.value['id'];
    if (attachmentId is! String || !isValidId(attachmentId)) {
      return err(FailureCode.internal, 'Generated image copy failed');
    }
    return Ok(
      ImageApprovalPreparedAttachment(
        attachmentId: attachmentId,
        discard: () async {
          try {
            await _attachments.deleteAttachment(
              ownerAccountId: aiAccountId,
              attachmentId: attachmentId,
            );
          } catch (_) {
            // 尽力清理；附件服务已统一处理 blob/账本清理语义。
          }
        },
      ),
    );
  }

  /// 日记直接绑定 owner 名下原图；朋友圈使用 prepare 返回的 AI 拷贝。
  ImageApprovalApplier get apply =>
      (
        Tx tx, {
        required String ownerAccountId,
        required String aiAccountId,
        required String generationId,
        required String scene,
        required String targetKind,
        String? targetId,
        required Map<String, Object?> payload,
      }) async {
        final attachmentId = payload['attachmentId'];
        if (attachmentId is! String || !isValidId(attachmentId)) {
          return err(
            FailureCode.invalidArgument,
            'Invalid generated attachment',
          );
        }
        if (targetKind == 'diary') {
          if (targetId == null || !isValidId(targetId)) {
            return err(FailureCode.invalidArgument, 'Invalid diary target');
          }
          return _diary.attachIllustrationInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            entryId: targetId,
            generationId: generationId,
            attachmentId: attachmentId,
          );
        }
        if (targetKind != 'moment') {
          return err(FailureCode.invalidArgument, 'Unknown approval target');
        }
        final text = payload['text'];
        final visibility = payload['visibility'];
        final topics = payload['topics'];
        if (text is! String || visibility is! String || topics is! List) {
          return err(
            FailureCode.invalidArgument,
            'Invalid generated moment payload',
          );
        }
        if (topics.any((topic) => topic is! String)) {
          return err(
            FailureCode.invalidArgument,
            'Invalid generated moment topics',
          );
        }
        final published = await _moments.publishGeneratedInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          text: text,
          visibility: visibility,
          topics: [for (final topic in topics) topic as String],
          attachmentId: attachmentId,
          generationId: generationId,
        );
        if (published.isErr) return Err(published.failureOrNull!);
        return const Ok<void>(null);
      };

  /// 朋友圈字节路由端口：先由 MomentService 校验可见性，再按作者归属读取。
  /// 这样 AI 朋友圈只读 AI 拷贝，owner 原图不会绕过任何权限边界。
  MomentImageBytes get momentImageBytes =>
      ({required String viewerAccountId, required String momentId}) async {
        final visible = await _moments.attachmentForViewer(
          viewerAccountId: viewerAccountId,
          momentId: momentId,
        );
        if (visible.isErr) return Err(visible.failureOrNull!);
        final content = await _attachments.readOwnImageContent(
          ownerAccountId: visible.value.authorAccountId,
          attachmentId: visible.value.attachmentId,
        );
        if (content.isErr) return Err(content.failureOrNull!);
        final image = content.value;
        return Ok((
          mime: image.mime,
          size: image.size,
          sha256: image.sha256,
          bytes: image.bytes,
        ));
      };
}
