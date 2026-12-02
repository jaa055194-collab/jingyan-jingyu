import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

/// Synthetic 16 kHz mono 16-bit PCM WAV with the canonical 44-byte header.
/// Used only by tests; never a recording or a real user's audio.
Uint8List wavPcm({
  int samples = 16000,
  int sampleRate = 16000,
  int channels = 1,
  int bits = 16,
}) {
  final blockAlign = channels * bits ~/ 8;
  final dataBytes = samples * blockAlign;
  final out = ByteData(44 + dataBytes);
  void ascii(int offset, String value) {
    for (var index = 0; index < value.length; index++) {
      out.setUint8(offset + index, value.codeUnitAt(index));
    }
  }

  ascii(0, 'RIFF');
  out.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little); // PCM
  out.setUint16(22, channels, Endian.little);
  out.setUint32(24, sampleRate, Endian.little);
  out.setUint32(28, sampleRate * blockAlign, Endian.little);
  out.setUint16(32, blockAlign, Endian.little);
  out.setUint16(34, bits, Endian.little);
  ascii(36, 'data');
  out.setUint32(40, dataBytes, Endian.little);
  return out.buffer.asUint8List();
}

/// Host four-field media envelope for one synthetic clip.
Map<String, Object?> voiceEnvelope(
  Uint8List bytes, {
  String mime = 'audio/wav',
}) => {
  'mime': mime,
  'size': bytes.length,
  'sha256': sha256.convert(bytes).toString(),
  'dataBase64': base64Encode(bytes),
};