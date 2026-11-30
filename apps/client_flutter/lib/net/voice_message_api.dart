import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Verified, bounded bytes for one visible canonical audio message.
///
/// Two containers exist in the current contract: the legacy AAC-LC `audio/mp4`
/// and the 16 kHz mono 16-bit PCM `audio/wav` the Android recorder produces for
/// speech-to-text. Both are header-checked and byte-verified; nothing is
/// decoded or written to disk here.
class MessageVoice {
  MessageVoice._(this.bytes, this.sha256, this.mime);

  static const maxBytes = 8 * 1024 * 1024;
  static const mp4Mime = 'audio/mp4';
  static const wavMime = 'audio/wav';
  static const allowedMimes = {mp4Mime, wavMime};
  // The host's four-field JSON envelope is small and base64 needs no escaping.
  static const maxResponseBytes = ((maxBytes + 2) ~/ 3) * 4 + 1024;

  final Uint8List bytes;
  final String sha256;
  final String mime;

  factory MessageVoice.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('语音响应无效');
    const keys = {'mime', 'size', 'sha256', 'dataBase64'};
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    final mime = json['mime'];
    if (json.length != keys.length ||
        !json.keys.every(keys.contains) ||
        mime is! String ||
        !allowedMimes.contains(mime) ||
        size is! int ||
        size < 1 ||
        size > maxBytes ||
        digest is! String ||
        digest.length != 64 ||
        encoded is! String ||
        encoded.length != ((size + 2) ~/ 3) * 4) {
      throw invalid;
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw invalid;
    }
    final containerOk = mime == mp4Mime
        ? _hasFileTypeBox(bytes)
        : _hasWaveHeader(bytes);
    if (bytes.length != size ||
        base64Encode(bytes) != encoded ||
        !containerOk ||
        _digest(bytes) != digest) {
      throw invalid;
    }
    return MessageVoice._(bytes.asUnmodifiableView(), digest, mime);
  }

  static String _digest(Uint8List bytes) =>
      crypto.sha256.convert(bytes).toString();

  // #159 verifies the complete sound-only container. This is a coarse header
  // check, not a second container parser or an assertion about codec support.
  static bool _hasFileTypeBox(Uint8List bytes) {
    if (bytes.length < 16) return false;
    final view = ByteData.sublistView(bytes);
    if (view.getUint32(4) != 0x66747970) return false; // ftyp
    var header = 8;
    var size = view.getUint32(0);
    if (size == 1) {
      if (view.getUint32(8) != 0) return false;
      size = view.getUint32(12);
      header = 16;
    }
    return size >= header + 8 &&
        (size - header) % 4 == 0 &&
        size <= bytes.length - 8;
  }

  /// Canonical 44-byte PCM WAV header: RIFF/WAVE, one `fmt ` PCM chunk
  /// (16 kHz, mono, 16-bit) and a `data` chunk that exactly fills the payload.
  /// This mirrors what the Android recorder writes so a truncated or rewritten
  /// payload is rejected before it reaches the transcription route.
  static bool isWave(Uint8List bytes) => _hasWaveHeader(bytes);

  static bool _hasWaveHeader(Uint8List bytes) {
    if (bytes.length < 45) return false;
    final view = ByteData.sublistView(bytes);
    // WAV chunks are little-endian; the four ASCII tags read the same either way.
    bool tag(int offset, int value) => view.getUint32(offset) == value;
    int u16(int offset) => view.getUint16(offset, Endian.little);
    bool u32(int offset, int value) =>
        view.getUint32(offset, Endian.little) == value;
    return tag(0, 0x52494646) && // RIFF
        u32(4, bytes.length - 8) &&
        tag(8, 0x57415645) && // WAVE
        tag(12, 0x666d7420) && // fmt
        u32(16, 16) &&
        u16(20) == 1 && // PCM
        u16(22) == 1 && // mono
        u32(24, 16000) &&
        u32(28, 32000) && // byte rate
        u16(32) == 2 && // block align
        u16(34) == 16 &&
        tag(36, 0x64617461) && // data
        view.getUint32(40, Endian.little) == bytes.length - 44;
  }
}

/// One ASR result for an explicitly requested transcription. The text is kept
/// in memory by the caller only; this adapter never persists it.
class VoiceTranscription {
  const VoiceTranscription({required this.text, this.confidence});

  static const maxTextLength = 5000;

  final String text;
  final double? confidence;

  factory VoiceTranscription.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('转写响应无效');
    final keys = json.containsKey('confidence')
        ? const {'text', 'confidence'}
        : const {'text'};
    if (json.length != keys.length || !json.keys.every(keys.contains)) {
      throw invalid;
    }
    final text = json['text'];
    final confidence = json['confidence'];
    if (text is! String) throw invalid;
    final normalized = text.trim();
    if (normalized.isEmpty || normalized.length > maxTextLength) throw invalid;
    if (json.containsKey('confidence') &&
        (confidence is! num ||
            confidence.isNaN ||
            confidence.isInfinite ||
            confidence < 0 ||
            confidence > 1)) {
      throw invalid;
    }
    return VoiceTranscription(
      text: normalized,
      confidence: (confidence as num?)?.toDouble(),
    );
  }
}

/// Explicit, bounded ASR request for bytes the caller already verified. The
/// host accepts WAV/PCM only; no original audio is stored host-side.
class VoiceTranscriptionApi {
  const VoiceTranscriptionApi(this.connection);

  static const maxBytes = 2 * 1024 * 1024;
  static const maxResponseBytes = 64 * 1024;

  final HostConnection connection;

  Future<VoiceTranscription> transcribe({
    required Uint8List bytes,
    HostReadCancellation? cancellation,
  }) async {
    if (bytes.length < 45 ||
        bytes.length > maxBytes ||
        !MessageVoice.isWave(bytes)) {
      throw const FormatException('语音转写参数无效');
    }
    final payload = {
      'mime': MessageVoice.wavMime,
      'size': bytes.length,
      'sha256': crypto.sha256.convert(bytes).toString(),
      'dataBase64': base64Encode(bytes),
    };
    return VoiceTranscription.fromJson(
      await connection.requestBoundedObject(
        'POST',
        Routes.voiceTranscription,
        body: payload,
        maxResponseBytes: maxResponseBytes,
        expectedStatus: 200,
        cancellation: cancellation,
      ),
    );
  }
}

class VoiceMessageApi {
  const VoiceMessageApi(this.connection);

  final HostConnection connection;

  Future<MessageVoice> read({
    required String conversationId,
    required String messageId,
    HostReadCancellation? cancellation,
  }) async {
    final path = Routes.messageVoiceAttachment
        .replaceFirst(
          '{conversationId}',
          ConversationId.parse(conversationId).value,
        )
        .replaceFirst('{messageId}', MessageId.parse(messageId).value);
    return MessageVoice.fromJson(
      await connection.getBoundedJson(
        path,
        maxResponseBytes: MessageVoice.maxResponseBytes,
        cancellation: cancellation,
      ),
    );
  }
}