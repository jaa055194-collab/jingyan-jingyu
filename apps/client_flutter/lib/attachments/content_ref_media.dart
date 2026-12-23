/// R3/A3 引用受权读取适配：把各来源的现有受权路由统一成预览/缩略图/语音读取。
///
/// 不新增宿主路由、不绕过来源裁决：
/// - 消息图片 → `AttachmentApi.readMessageImage`（现有消息图片路由）；
/// - 群相册图片 → `GroupAlbumApi.readImage`（现有群相册图片路由）；
/// - 动态配图 → `MomentsApi.readAttachment`（现有动态附件路由）；
/// - 生成图 → `ImageGenerationApi.readGenerationAttachment`（需 `sourceAiId`）；
/// - 消息语音 → `VoiceMessageApi.read`（现有消息语音路由）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:jingyu_core/jingyu_core.dart';

import '../net/attachment_api.dart';
import '../net/group_media_api.dart';
import '../net/host_connection.dart';
import '../net/image_generation_api.dart';
import '../net/moments_api.dart';
import '../net/voice_message_api.dart';
import 'content_ref_thumbnail_cache.dart';
import 'content_ref_view.dart';

/// 当前来源没有受权读取通道（或不是图片/语音）。
class ContentRefPreviewUnsupported implements Exception {
  const ContentRefPreviewUnsupported(this.message);
  final String message;
}

/// 读取一张引用图片的编码字节（缩略图/预览共用）。
///
/// 失败映射为 [ContentRefThumbnailFetchException] 以便缓存与界面给出诚实状态；
/// 未受权/已撤销/不存在统一按「不可用」处理，不泄漏细节。
Future<Uint8List> readContentRefPreviewBytes(
  HostConnection connection,
  ContentRefView ref,
) async {
  try {
    switch (ref.previewKind) {
      case ContentRefPreviewKind.messageImage:
        final image = await AttachmentApi(connection).readMessageImage(
          conversationId: ref.scopeId,
          messageId: ref.sourceId,
        );
        return image.bytes;
      case ContentRefPreviewKind.groupAlbumImage:
        final image = await GroupAlbumApi(connection).readImage(
          conversationId: ref.scopeId,
          itemId: ref.sourceId,
        );
        return image.bytes;
      case ContentRefPreviewKind.momentImage:
        final image = await MomentsApi(connection).readAttachment(ref.sourceId);
        return image.bytes;
      case ContentRefPreviewKind.generatedImage:
        final ai = ref.sourceAiId;
        if (ai == null || ai.isEmpty) {
          throw const ContentRefThumbnailFetchException(
            ContentRefThumbnailFailure.unavailable,
            '生成图缺少所属 AI，暂不可预览',
          );
        }
        final image = await ImageGenerationApi(
          connection,
        ).readGenerationAttachment(ai, ref.sourceId);
        return image.bytes;
      case ContentRefPreviewKind.messageAudio:
        final voice = await readContentRefAudio(connection, ref);
        return voice.bytes;
      case ContentRefPreviewKind.file:
        throw const ContentRefThumbnailFetchException(
          ContentRefThumbnailFailure.unsupported,
          '普通文件请使用下载',
        );
      case ContentRefPreviewKind.unsupported:
        throw const ContentRefThumbnailFetchException(
          ContentRefThumbnailFailure.unsupported,
          '该来源暂不支持预览',
        );
    }
  } on ContentRefThumbnailFetchException {
    rethrow;
  } on HostRequestException catch (error) {
    throw _mapHostFailure(error.failure);
  } on FormatException {
    throw const ContentRefThumbnailFetchException(
      ContentRefThumbnailFailure.invalid,
      '内容无效，无法显示',
    );
  } on SocketException {
    throw const ContentRefThumbnailFetchException(
      ContentRefThumbnailFailure.offline,
      '当前离线，联网后可重试',
    );
  } on HttpException {
    throw const ContentRefThumbnailFetchException(
      ContentRefThumbnailFailure.offline,
      '当前离线，联网后可重试',
    );
  } on TimeoutException {
    throw const ContentRefThumbnailFetchException(
      ContentRefThumbnailFailure.offline,
      '请求超时，请稍后重试',
    );
  } catch (_) {
    throw const ContentRefThumbnailFetchException(
      ContentRefThumbnailFailure.unavailable,
      '内容暂不可用',
    );
  }
}

ContentRefThumbnailFetchException _mapHostFailure(Failure failure) {
  switch (failure.code) {
    case FailureCode.notFound:
    case FailureCode.forbidden:
    case FailureCode.unauthenticated:
      return const ContentRefThumbnailFetchException(
        ContentRefThumbnailFailure.denied,
        '内容不可用或无权查看',
      );
    case FailureCode.conflict:
      return const ContentRefThumbnailFetchException(
        ContentRefThumbnailFailure.unavailable,
        '内容已变化，请刷新后重试',
      );
    case FailureCode.unavailable:
    case FailureCode.rateLimited:
    case FailureCode.internal:
      return const ContentRefThumbnailFetchException(
        ContentRefThumbnailFailure.offline,
        '宿主暂不可用，请稍后重试',
      );
    default:
      return const ContentRefThumbnailFetchException(
        ContentRefThumbnailFailure.unavailable,
        '内容暂不可用',
      );
  }
}

/// 图片解码：按 480 逻辑像素盒等比解码并返回真实尺寸，供缓存核算像素预算。
///
/// 先读编码头取原始宽高，再算出**保持宽高比**的目标尺寸：只传一个
/// `targetWidth`/`targetHeight` 无法把长边限制在 480，而同时传两个相同值会让
/// Flutter 拉伸到正方形（浪费解码像素，也失真）。小图不放大。
Future<ContentRefThumbnailDimensions> decodeContentRefThumbnail(
  Uint8List input,
) async {
  const target = ContentRefThumbnailCache.targetLogicalPx;
  final buffer = await ui.ImmutableBuffer.fromUint8List(input);
  ui.ImageDescriptor? descriptor;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    if (width < 1 || height < 1) {
      throw const FormatException('图片尺寸无效');
    }
    final int targetWidth;
    final int targetHeight;
    if (width >= height) {
      targetWidth = width > target ? target : width;
      targetHeight = (height * targetWidth / width).round().clamp(1, target);
    } else {
      targetHeight = height > target ? target : height;
      targetWidth = (width * targetHeight / height).round().clamp(1, target);
    }
    final codec = await descriptor.instantiateCodec(
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    try {
      final frame = await codec.getNextFrame();
      final image = frame.image;
      try {
        return ContentRefThumbnailDimensions(
          width: image.width,
          height: image.height,
        );
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  } finally {
    descriptor?.dispose();
    buffer.dispose();
  }
}

/// 生产用缩略图缓存：真实受权读取 + 480 盒解码。
ContentRefThumbnailCache createContentRefThumbnailCache({
  required HostConnection connection,
  required String accountId,
}) => ContentRefThumbnailCache(
  accountId: accountId,
  fetch: (ref) => readContentRefPreviewBytes(connection, ref),
  decode: decodeContentRefThumbnail,
);

/// 已读取并校验的语音字节（消息语音）。
final class ContentRefAudioPayload {
  const ContentRefAudioPayload({
    required this.bytes,
    required this.mime,
    required this.sha256,
  });

  final Uint8List bytes;
  final String mime;
  final String sha256;

  /// WAV 时的播放时长；非 WAV 或无有效头时为 null（不猜测）。
  int? get wavDurationMs {
    if (mime != 'audio/wav' || bytes.length < 44) return null;
    final view = ByteData.sublistView(bytes);
    int u16(int offset) => view.getUint16(offset, Endian.little);
    int u32(int offset) => view.getUint32(offset, Endian.little);
    if (!_tag(bytes, 0, 0x52494646) ||
        !_tag(bytes, 8, 0x57415645) ||
        !_tag(bytes, 12, 0x666d7420) ||
        !_tag(bytes, 36, 0x64617461) ||
        u16(20) != 1) {
      return null;
    }
    final sampleRate = u32(24);
    final channels = u16(22);
    final bits = u16(34);
    final dataBytes = u32(40);
    if (sampleRate < 1 ||
        channels < 1 ||
        bits < 8 ||
        dataBytes <= 0 ||
        dataBytes > bytes.length - 44) {
      return null;
    }
    final bytesPerSecond = sampleRate * channels * (bits ~/ 8);
    if (bytesPerSecond < 1) return null;
    return dataBytes * 1000 ~/ bytesPerSecond;
  }

  static bool _tag(Uint8List bytes, int offset, int value) =>
      ByteData.sublistView(bytes).getUint32(offset) == value;
}

/// 读取消息语音（仅 `message` + `kind == audio`）。
Future<ContentRefAudioPayload> readContentRefAudio(
  HostConnection connection,
  ContentRefView ref,
) async {
  if (!ref.canPreviewAudio) {
    throw const ContentRefPreviewUnsupported('该来源暂不支持语音预览');
  }
  final voice = await VoiceMessageApi(
    connection,
  ).read(conversationId: ref.scopeId, messageId: ref.sourceId);
  return ContentRefAudioPayload(
    bytes: voice.bytes,
    mime: voice.mime,
    sha256: voice.sha256,
  );
}
