/// 语音音频的小工具：WAV 解析、PCM 元数据与 TTS 音频格式映射。
///
/// 只做本地字节解析，不播放、不落盘、不依赖任何厂商 SDK。
library;

import 'dart:typed_data';

/// 一段 PCM 音频（16-bit 小端，WAV 内 `pcm_s16le` 或裸 PCM）。
class PcmAudio {
  const PcmAudio({
    required this.pcm,
    required this.sampleRate,
    required this.channels,
    required this.bitsPerSample,
  });

  final Uint8List pcm;
  final int sampleRate;
  final int channels;
  final int bitsPerSample;

  int get bytesPerSample => (bitsPerSample + 7) ~/ 8;

  int get bytesPerFrame => bytesPerSample * channels;

  Duration get duration {
    final frames = bytesPerFrame == 0 ? 0 : pcm.length ~/ bytesPerFrame;
    if (sampleRate <= 0) return Duration.zero;
    return Duration(microseconds: (frames * 1000000) ~/ sampleRate);
  }

  /// 解析 WAV（RIFF/WAVE）。只接受 `pcm_s16le`；`data` 长度可能是流式占位
  /// 0xFFFFFFFF，此时按剩余字节计。无法识别时返回 null，不抛异常。
  static PcmAudio? fromWav(Uint8List bytes) {
    if (bytes.length < 44) return null;
    if (bytes[0] != 0x52 || bytes[1] != 0x49 || bytes[2] != 0x46 ||
        bytes[3] != 0x46) {
      return null; // RIFF
    }
    if (bytes[8] != 0x57 || bytes[9] != 0x41 || bytes[10] != 0x56 ||
        bytes[11] != 0x45) {
      return null; // WAVE
    }
    final view = ByteData.sublistView(bytes);
    int? channels;
    int? sampleRate;
    int? bits;
    var audioFormat = 1;
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final size = view.getUint32(offset + 4, Endian.little);
      final body = offset + 8;
      if (id == 'fmt ') {
        if (body + 16 > bytes.length) return null;
        audioFormat = view.getUint16(body, Endian.little);
        channels = view.getUint16(body + 2, Endian.little);
        sampleRate = view.getUint32(body + 4, Endian.little);
        bits = view.getUint16(body + 14, Endian.little);
      } else if (id == 'data') {
        if (channels == null || sampleRate == null || bits == null) return null;
        final end = size == 0xFFFFFFFF || body + size > bytes.length
            ? bytes.length
            : body + size;
        final pcm = Uint8List.sublistView(bytes, body, end);
        if (audioFormat != 1 || bits != 16 || channels < 1) return null;
        return PcmAudio(
          pcm: pcm,
          sampleRate: sampleRate,
          channels: channels,
          bitsPerSample: bits,
        );
      }
      final next = body + size + (size & 1);
      if (next <= offset) return null;
      offset = next;
    }
    return null;
  }
}

/// TTS 音频格式相关的固定事实（来自厂商文档，不是密钥）。
abstract final class VoiceAudioFormats {
  static const Set<String> ttsFormats = {'mp3', 'pcm', 'ogg_opus', 'wav'};

  static const Set<int> ttsSampleRates = {
    8000,
    16000,
    22050,
    24000,
    32000,
    44100,
    48000,
  };

  /// 客户端可播放的 MIME 白名单（与客户端 DTO 校验保持一致）。
  static const Set<String> clientMimeTypes = {'audio/mpeg', 'audio/wav'};

  static String mimeForTtsFormat(String format) {
    return switch (format) {
      'wav' => 'audio/wav',
      'mp3' => 'audio/mpeg',
      'pcm' => 'audio/L16',
      'ogg_opus' => 'audio/ogg',
      _ => 'application/octet-stream',
    };
  }

  /// 字节层面的粗略识别；只用于本地测试/客户端 DTO 校验，不是解码。
  static bool looksLikeWav(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;

  static bool looksLikeMp3(Uint8List bytes) {
    if (bytes.length < 4) return false;
    if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) {
      return true; // ID3
    }
    // MPEG audio frame sync: 0xFF Ex (not 0xFF Fx reserved).
    return bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0;
  }
}
