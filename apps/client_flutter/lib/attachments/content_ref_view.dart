/// R3/A3 共用引用视图模型。
///
/// 「我的附件」列表、图片/语音预览与聊天文件下载卡使用同一模型与展示规则，
/// 避免各入口对来源标签、大小/时间、预览能力与保存文件名各说各话。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';

import '../net/my_attachments_api.dart';
import 'attachment_content.dart';

/// 一条引用可用的预览/读取通道（按来源类型分派到现有受权路由）。
enum ContentRefPreviewKind {
  /// 消息图片：`AttachmentApi.readMessageImage`（现有消息图片路由）。
  messageImage,

  /// 群相册图片：现有群相册图片路由（`GroupAlbumApi.readImage`）。
  groupAlbumImage,

  /// 动态配图：现有动态附件路由（`MomentsApi.readAttachment`）。
  momentImage,

  /// 生成图：现有生成图受权路由（`ImageGenerationApi.readGenerationAttachment`）。
  generatedImage,

  /// 消息语音：现有消息语音路由（`VoiceMessageApi.read`）。
  messageAudio,

  /// 普通文件：A2 `ContentDownloader`（`/content-refs/{refId}` 分段校验）。
  file,

  /// 当前来源/类别没有受权读取通道：诚实标注「暂不支持预览」。
  unsupported,
}

/// 一条引用的共享视图。字段均为安全元数据；[size] 在聊天文件卡未知时可为空。
final class ContentRefView {
  const ContentRefView({
    required this.refId,
    required this.sourceKind,
    required this.sourceId,
    required this.scopeId,
    required this.kind,
    required this.mime,
    required this.revision,
    required this.contentVersion,
    this.size,
    this.createdAt,
    this.sourceAiId,
    this.displayName,
  });

  factory ContentRefView.fromItem(MyAttachmentItem item, {String? displayName}) =>
      ContentRefView(
        refId: item.refId,
        sourceKind: item.sourceKind,
        sourceId: item.sourceId,
        scopeId: item.scopeId,
        kind: item.kind,
        mime: item.mime,
        size: item.size,
        revision: item.revision,
        contentVersion: item.contentVersion,
        createdAt: item.createdAt,
        sourceAiId: item.sourceAiId,
        displayName: displayName,
      );

  /// 聊天中规范 `file` 消息的下载卡模型。
  ///
  /// `refId` 由 [contentRefIdForMessageAttachment] 确定性推导，与宿主
  /// `ContentReferenceService.refIdFor('message', messageId, 'attachment')` 一致。
  factory ContentRefView.chatFile({
    required String messageId,
    required String conversationId,
    String? name,
    int? size,
  }) => ContentRefView(
    refId: contentRefIdForMessageAttachment(messageId),
    sourceKind: ContentRefSourceKind.message,
    sourceId: messageId,
    scopeId: conversationId,
    kind: 'file',
    mime: 'application/octet-stream',
    size: size,
    revision: 0,
    contentVersion: 0,
    displayName: name == null ? null : FileAttachmentContent.safeDisplayName(name),
  );

  final String refId;
  final ContentRefSourceKind sourceKind;
  final String sourceId;

  /// 会话来源为会话 ID；动态/生成图/Agent 产物为作者或本人账号。
  final String scopeId;
  final String kind;
  final String mime;
  final int? size;

  /// 引用修订（文件卡未知时为 0；仅用于缩略图键与展示）。
  final int revision;
  final int contentVersion;
  final DateTime? createdAt;
  final String? sourceAiId;
  final String? displayName;

  /// 预览通道；无受权通道时为 [ContentRefPreviewKind.unsupported]。
  ContentRefPreviewKind get previewKind {
    switch (kind) {
      case 'file':
        return ContentRefPreviewKind.file;
      case 'image':
        switch (sourceKind) {
          case ContentRefSourceKind.message:
            return ContentRefPreviewKind.messageImage;
          case ContentRefSourceKind.groupAlbum:
            return ContentRefPreviewKind.groupAlbumImage;
          case ContentRefSourceKind.moment:
            return ContentRefPreviewKind.momentImage;
          case ContentRefSourceKind.generatedImage:
            final ai = sourceAiId;
            return ai != null && ai.isNotEmpty
                ? ContentRefPreviewKind.generatedImage
                : ContentRefPreviewKind.unsupported;
          case ContentRefSourceKind.groupFile:
          case ContentRefSourceKind.agentArtifact:
            return ContentRefPreviewKind.unsupported;
        }
      case 'audio':
        return sourceKind == ContentRefSourceKind.message
            ? ContentRefPreviewKind.messageAudio
            : ContentRefPreviewKind.unsupported;
      default:
        return ContentRefPreviewKind.unsupported;
    }
  }

  bool get canPreviewImage => switch (previewKind) {
    ContentRefPreviewKind.messageImage ||
    ContentRefPreviewKind.groupAlbumImage ||
    ContentRefPreviewKind.momentImage ||
    ContentRefPreviewKind.generatedImage => true,
    _ => false,
  };

  bool get canPreviewAudio =>
      previewKind == ContentRefPreviewKind.messageAudio;

  bool get isDownloadableFile => previewKind == ContentRefPreviewKind.file;

  bool get canPreview => previewKind != ContentRefPreviewKind.unsupported;

  /// 来源标签（用于列表、预览页与聊天卡）。
  String get sourceLabel => switch (sourceKind) {
    ContentRefSourceKind.message => '聊天消息',
    ContentRefSourceKind.groupFile => '群文件',
    ContentRefSourceKind.groupAlbum => '群相册',
    ContentRefSourceKind.moment => '动态',
    ContentRefSourceKind.generatedImage => '生成图',
    ContentRefSourceKind.agentArtifact => 'Agent 产物',
  };

  /// 内容类别标签。
  String get kindLabel => switch (kind) {
    'image' => '图片',
    'audio' => '语音',
    'file' => '文件',
    'video' => '视频',
    _ => '附件',
  };

  /// 列表主标题：显式安全文件名优先，否则按来源生成可读标签。
  String get title {
    final explicit = displayName;
    if (explicit != null && explicit.isNotEmpty) {
      return FileAttachmentContent.safeDisplayName(explicit);
    }
    final suffix = refId.length <= 8
        ? refId
        : refId.substring(refId.length - 8);
    return '$kindLabel $suffix';
  }

  /// 保存/分享时建议的显示文件名（安全 basename，不携带路径或控制字符）。
  String get suggestedFileName {
    final explicit = displayName;
    if (explicit != null && explicit.isNotEmpty) {
      return FileAttachmentContent.safeDisplayName(explicit);
    }
    final suffix = refId.length <= 8
        ? refId
        : refId.substring(refId.length - 8);
    final ext = _extensionForMime(mime);
    return FileAttachmentContent.safeDisplayName(
      '$kindLabel-$suffix${ext.isEmpty ? '' : '.$ext'}',
    );
  }

  /// 列表副标题：`来源 · 类别 · 大小 · 时间`，未知项省略。
  String get summary {
    final parts = <String>[
      sourceLabel,
      kindLabel,
      if (size != null) formatBytes(size!),
      if (createdAt != null) formatLocalTime(createdAt!),
    ];
    return parts.join(' · ');
  }

  static String formatBytes(int bytes) {
    if (bytes < 0) return '大小未知';
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes / 1024;
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final text = value >= 100
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    final trimmed = text.endsWith('.0')
        ? text.substring(0, text.length - 2)
        : text;
    return '$trimmed ${units[unit]}';
  }

  /// 本地时区的 `yyyy-MM-dd HH:mm`（列表/预览展示用）。
  static String formatLocalTime(DateTime time) {
    final local = time.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _extensionForMime(String mime) {
    final lower = mime.split(';').first.trim().toLowerCase();
    const known = <String, String>{
      'application/pdf': 'pdf',
      'application/json': 'json',
      'application/zip': 'zip',
      'application/x-zip-compressed': 'zip',
      'application/msword': 'doc',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
          'docx',
      'application/vnd.ms-excel': 'xls',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet':
          'xlsx',
      'application/vnd.ms-powerpoint': 'ppt',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation':
          'pptx',
      'text/plain': 'txt',
      'text/csv': 'csv',
      'text/markdown': 'md',
      'image/png': 'png',
      'image/jpeg': 'jpg',
      'image/gif': 'gif',
      'image/webp': 'webp',
      'image/bmp': 'bmp',
      'audio/mpeg': 'mp3',
      'audio/mp4': 'm4a',
      'audio/wav': 'wav',
      'audio/x-wav': 'wav',
      'video/mp4': 'mp4',
      'video/webm': 'webm',
    };
    if (known.containsKey(lower)) return known[lower]!;
    if (lower.startsWith('image/')) {
      final subtype = lower.substring('image/'.length);
      if (RegExp(r'^[a-z0-9]{1,8}$').hasMatch(subtype)) return subtype;
    }
    return '';
  }
}

/// 聊天 `file` 消息对应引用的确定性 `refId`。
///
/// 与宿主 `ContentReferenceService.refIdFor('message', messageId, 'attachment')`
/// 同一算法：`'ref_'` 加上 `sha256(utf8('content-ref\u0000message\u0000' +
/// messageId + '\u0000attachment')).bytes[0..24]` 的 base64url（无 `=` 填充）。
String contentRefIdForMessageAttachment(String messageId) {
  final String valid;
  try {
    valid = MessageId.parse(messageId).value;
  } on FormatException {
    throw ArgumentError.value(messageId, 'messageId', '消息标识无效');
  }
  final digest = crypto.sha256.convert(
    utf8.encode('content-ref\u0000message\u0000$valid\u0000attachment'),
  );
  final encoded = base64Url
      .encode(digest.bytes.sublist(0, 24))
      .replaceAll('=', '');
  return 'ref_$encoded';
}
