/// 群相册 / 群文件的宿主媒体目录访问与共享边界。
///
/// 附件本体沿用既有宿主的**明文**磁盘存储（`{mediaDir}/{ownerAccountId}/{attachmentId}`，
/// 见 `messages/attachments.dart`），索引行由 `AttachmentService` 负责生命周期；
/// 本类只做有界读取、长度与 sha256 复校、尽力删除，以及对外的统一上界常量。
/// 任何失败都只返回 null（对外统一 404），绝不返回磁盘路径或摘录正文。
library;

import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

import '../../storage/database.dart';

/// 一次有界媒体读取的结果。元数据全部来自附件索引，字节已通过 sha256 校验。
class GroupMediaBlob {
  const GroupMediaBlob({
    required this.mime,
    required this.size,
    required this.sha256,
    required this.bytes,
  });

  final String mime;
  final int size;
  final String sha256;
  final List<int> bytes;
}

/// 从附件索引到媒体文件所需的列（不含抽取正文，也不含对外路径）。
typedef GroupStoredBlob = ({
  String relPath,
  String mime,
  int size,
  String sha256,
});

/// 群媒体共享边界与宿主媒体目录读取。
///
/// 存量口径：附件本体是宿主明文磁盘文件（既有实现如此），本切片不新增整文件
/// 加密；PR 与文档如实记录该限制。
class GroupMediaStorage {
  const GroupMediaStorage({required this.mediaDir});

  /// 宿主媒体根目录（`{dataDir}/media`）。
  final String mediaDir;

  /// 相册图片的单次读取上限（登记校验与字节下发共用）。
  static const int maxImageBytes = 8 * 1024 * 1024;

  /// 群文件内容的单次下发上限；更大的文件只在列表可见（不返回字节）。
  static const int maxFileContentBytes = 8 * 1024 * 1024;

  /// 群文件登记上限（与既有 `AttachmentService` 的单附件声明上限一致）。
  static const int maxFileRegistrationBytes = 128 * 1024 * 1024;

  /// 列表 `limit` 白名单范围。
  static const int maxListLimit = 50;
  static const int defaultListLimit = 20;

  /// 只允许光栅图片；与 `AttachmentService` 的图片预览白名单一致。
  static const Set<String> imageMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  /// 群文件只登记非图片附件（图片走群相册）。
  static const Set<String> fileKinds = {'file', 'text', 'video', 'live2d'};

  /// 读取附件索引行；不存在返回 null。
  ///
  /// 必须传入调用方的 [Tx]：授权（成员 + 历史边界）与索引读取要在同一个事务里
  /// 完成，不能先查后另开事务。
  static Future<Map<String, Object?>?> attachmentRow(
    Tx tx,
    String attachmentId,
  ) async {
    final rows = await tx.query(
      'SELECT id, owner_account_id, conversation_id, kind, mime, size, '
      'sha256, rel_path, width, height FROM attachments WHERE id = ?',
      [attachmentId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  /// 有界读取媒体文件并校验长度与 sha256。
  ///
  /// [blob] 的 `size` 来自索引；文件缺失、长度不符、摘要不符（或任何 IO 异常）
  /// 都返回 null，由调用方按不可见处理。最多读取 `size + 1` 字节以检测增长，
  /// 不会把超大文件读进内存。
  Future<GroupMediaBlob?> readBlob(
    GroupStoredBlob blob, {
    required int maxBytes,
  }) async {
    final declared = blob.size;
    if (declared < 0 || declared > maxBytes) return null;
    try {
      final file = File('$mediaDir/${blob.relPath}');
      if (!await file.exists()) return null;
      final handle = await file.open();
      try {
        if (await handle.length() != declared) return null;
        final bytes = await handle.read(declared + 1);
        if (bytes.length != declared) return null;
        if (sha256.convert(bytes).toString() != blob.sha256) return null;
        return GroupMediaBlob(
          mime: blob.mime,
          size: declared,
          sha256: blob.sha256,
          bytes: bytes,
        );
      } finally {
        await handle.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// 删除媒体文件（尽力而为）。索引行由 `AttachmentService.deleteAttachment`
  /// 负责；孤立文件由后续清理负责，本方法不向上抛错。
  Future<void> deleteBlob(String relPath) async {
    try {
      final file = File('$mediaDir/$relPath');
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 行已删除；孤立的 blob 由后续清理负责。
    }
  }
}
