/// 视觉抽帧脱敏入口（阶段七，FR-33、AC-13）。
///
/// 客户端负责人脸像素化/去 EXIF/降采样；宿主这里做「第二道校验」：
/// 只接受 JPEG/PNG、大小与真实长边受控、拒绝空帧/坏头/尺寸声明不一致，
/// 原帧不写磁盘、不写日志、不进消息历史。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 校验一张出站前的脱敏帧。
abstract final class VisionFrameGuard {
  /// 返回 null 表示通过；否则返回安全失败（不含图像内容）。
  ///
  /// [declaredLongEdge] 是数据体或控制帧声明的长边；会与从文件头解析出的
  /// 真实长边交叉校验，避免“声明很小、实际很大”的绕过。
  static Failure? validate({
    required String mime,
    required List<int> bytes,
    required int declaredLongEdge,
  }) {
    if (!voiceVisionMimeTypes.contains(mime)) {
      return const Failure(FailureCode.invalidArgument, '帧图类型不支持');
    }
    if (bytes.isEmpty || bytes.length > maxVoiceImageBytes) {
      return const Failure(FailureCode.invalidArgument, '帧图大小非法');
    }
    if (declaredLongEdge < 64 || declaredLongEdge > maxVoiceImageEdge) {
      return const Failure(FailureCode.invalidArgument, '帧图尺寸非法');
    }
    if (!_matchesMagic(mime, bytes)) {
      return const Failure(FailureCode.invalidArgument, '帧图魔数不匹配');
    }
    final actual = detectLongEdge(mime: mime, bytes: bytes);
    if (actual == null) {
      return const Failure(FailureCode.invalidArgument, '帧图尺寸不可识别');
    }
    if (actual < 64 || actual > maxVoiceImageEdge) {
      return const Failure(FailureCode.invalidArgument, '帧图真实尺寸非法');
    }
    if (actual != declaredLongEdge) {
      return const Failure(FailureCode.invalidArgument, '帧图尺寸声明不一致');
    }
    // 拒绝明显的空帧/纯色帧（脱敏后仍应有足够熵），避免把空白画面送去理解。
    // 文件头本身只能提供约 8 个不同字节，因此门槛取 16：真实照片远高于此，
    // 空白/纯色帧（含仅模板头的伪帧）会在这里被拒绝。
    final seen = <int>{};
    for (final byte in bytes.take(4096)) {
      seen.add(byte);
      if (seen.length >= 16) break;
    }
    if (seen.length < 16) {
      return const Failure(FailureCode.invalidArgument, '帧图内容过空');
    }
    return null;
  }

  /// 从文件头解析真实长边（max(宽, 高)）；无法识别返回 null。
  ///
  /// 只做头部解析，不解码像素、不依赖第三方库；不读取任何像素内容。
  static int? detectLongEdge({
    required String mime,
    required List<int> bytes,
  }) {
    if (mime == 'image/png') return _pngLongEdge(bytes);
    if (mime == 'image/jpeg') return _jpegLongEdge(bytes);
    return null;
  }

  static bool _matchesMagic(String mime, List<int> bytes) {
    if (mime == 'image/png') {
      return bytes.length >= 8 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47 &&
          bytes[4] == 0x0D &&
          bytes[5] == 0x0A &&
          bytes[6] == 0x1A &&
          bytes[7] == 0x0A;
    }
    if (mime == 'image/jpeg') {
      return bytes.length >= 3 &&
          bytes[0] == 0xFF &&
          bytes[1] == 0xD8 &&
          bytes[2] == 0xFF;
    }
    return false;
  }

  /// PNG：签名 8 字节 + 第一个块必须是 IHDR（长度/类型/宽/高，均为大端）。
  static int? _pngLongEdge(List<int> bytes) {
    if (bytes.length < 24) return null;
    const signature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    for (var i = 0; i < signature.length; i++) {
      if (bytes[i] != signature[i]) return null;
    }
    // 第一个块长度（4 字节大端）必须为 13，类型必须为 IHDR。
    if (bytes[8] != 0 || bytes[9] != 0 || bytes[10] != 0 || bytes[11] != 13) {
      return null;
    }
    if (bytes[12] != 0x49 ||
        bytes[13] != 0x48 ||
        bytes[14] != 0x44 ||
        bytes[15] != 0x52) {
      return null; // IHDR
    }
    final width = (bytes[16] << 24) |
        (bytes[17] << 16) |
        (bytes[18] << 8) |
        bytes[19];
    final height = (bytes[20] << 24) |
        (bytes[21] << 16) |
        (bytes[22] << 8) |
        bytes[23];
    if (width <= 0 || height <= 0) return null;
    return width >= height ? width : height;
  }

  /// JPEG：扫描 marker segment 找到第一个 SOF0–SOF15（排除 DHT/JPG/DAC）。
  static int? _jpegLongEdge(List<int> bytes) {
    final length = bytes.length;
    if (length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
    var offset = 2;
    while (offset + 3 < length) {
      if (bytes[offset] != 0xFF) return null;
      var marker = bytes[offset + 1];
      // 允许 0xFF 填充字节。
      while (marker == 0xFF && offset + 2 < length) {
        offset++;
        marker = bytes[offset + 1];
      }
      offset += 2;
      // 无长度的独立 marker。
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9)) continue;
      if (offset + 2 > length) return null;
      final segmentLength = (bytes[offset] << 8) | bytes[offset + 1];
      if (segmentLength < 2 || offset + segmentLength > length) return null;
      final isSof =
          marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 && // DHT
          marker != 0xC8 && // JPG
          marker != 0xCC; // DAC
      if (isSof) {
        // precision(1) height(2) width(2)，从段长度字段之后开始。
        if (segmentLength < 7 || offset + 7 > length) return null;
        final height = (bytes[offset + 3] << 8) | bytes[offset + 4];
        final width = (bytes[offset + 5] << 8) | bytes[offset + 6];
        if (width <= 0 || height <= 0) return null;
        return width >= height ? width : height;
      }
      offset += segmentLength;
    }
    return null;
  }
}
