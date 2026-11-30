import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/net/voice_message_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/voice_wav_fixture.dart';

Map<String, Object?> clipPlatform(Uint8List bytes, {int? durationMs}) => {
  'bytes': bytes,
  'durationMs': durationMs ?? 1000,
  'sampleRate': 16000,
};

void main() {
  test('accepts the recorded 16 kHz mono WAV envelope', () {
    final bytes = wavPcm(samples: 16000);
    final voice = MessageVoice.fromJson(voiceEnvelope(bytes));
    expect(voice.mime, MessageVoice.wavMime);
    expect(voice.bytes, orderedEquals(bytes));
    expect(voice.sha256, voiceEnvelope(bytes)['sha256']);
  });

  test('still accepts the legacy MP4 envelope', () {
    final bytes = Uint8List.fromList([
      0, 0, 0, 24, // box size
      0x66, 0x74, 0x79, 0x70, // ftyp
      0x4d, 0x34, 0x41, 0x20, // M4A
      0, 0, 0, 0,
      0, 0, 0, 0,
      0, 0, 0, 8,
      0, 0, 0, 0,
      0, 0, 0, 0,
    ]);
    final voice = MessageVoice.fromJson(
      voiceEnvelope(bytes, mime: MessageVoice.mp4Mime),
    );
    expect(voice.mime, MessageVoice.mp4Mime);
  });

  test('rejects WAV payloads that fail the RIFF/WAVE/PCM contract', () {
    final valid = wavPcm(samples: 16000);
    final badRiff = Uint8List.fromList(valid)..setAll(0, 'JUNK'.codeUnits);
    final badWave = Uint8List.fromList(valid)..setAll(8, 'JUNK'.codeUnits);
    final badDataSize = Uint8List.fromList(valid)
      ..setAll(40, [0xff, 0xff, 0x00, 0x00]);
    final truncated = Uint8List.sublistView(valid, 0, 30);
    final oddByte = Uint8List.fromList([...valid, 7]);
    for (final bytes in [
      badRiff,
      badWave,
      badDataSize,
      truncated,
      oddByte,
      Uint8List(0),
    ]) {
      expect(
        () => MessageVoice.fromJson(voiceEnvelope(bytes)),
        throwsFormatException,
        reason: 'reject ${bytes.length} bytes',
      );
    }
    // Valid header but a duration that does not match any 2-byte sample count.
    expect(
      () => MessageClipReject.probe(badDataSize),
      throwsFormatException,
    );
  });

  test('rejects a mismatched mime, size, digest or extra key', () {
    final bytes = wavPcm(samples: 16000);
    final valid = voiceEnvelope(bytes);
    for (final change in <Map<String, Object?>>[
      {'mime': 'audio/m4a'},
      {'mime': 'audio/wav; charset=binary'},
      {'size': bytes.length + 2},
      {'sha256': '0' * 64},
      {'path': '/private/recording.wav'},
    ]) {
      expect(
        () => MessageVoice.fromJson({...valid, ...change}),
        throwsFormatException,
      );
    }
    final base64 = valid['dataBase64']! as String;
    expect(
      () => MessageVoice.fromJson({...valid, 'dataBase64': '$base64='}),
      throwsFormatException,
    );
    final raw = base64Decode(base64);
    expect(
      () => MessageVoice.fromJson({...valid, 'mime': 'audio/wav', 'dataBase64': base64Encode([...raw, 0])}),
      throwsFormatException,
    );
  });

  test('VoiceClip accepts only the canonical bounded PCM WAV', () {
    final bytes = wavPcm(samples: 16000);
    final clip = VoiceClip.fromPlatform(clipPlatform(bytes));
    expect(clip.durationMs, 1000);
    expect(clip.sampleRate, 16000);
    expect(clip.bytes, orderedEquals(bytes));
    final badHeader = Uint8List.fromList(bytes)..setAll(0, 'JUNK'.codeUnits);
    for (final raw in <Object?>[
      clipPlatform(badHeader),
      clipPlatform(bytes, durationMs: 1001),
      {'bytes': bytes, 'durationMs': 1000},
      {'bytes': bytes, 'durationMs': 1000, 'sampleRate': 8000},
      {'bytes': 'not-bytes', 'durationMs': 1000, 'sampleRate': 16000},
      'not-a-map',
      null,
    ]) {
      expect(
        () => VoiceClip.fromPlatform(raw),
        throwsFormatException,
        reason: 'reject $raw',
      );
    }
    expect(
      () => VoiceClip.fromPlatform(
        clipPlatform(Uint8List.fromList(List<int>.filled(45, 0))),
      ),
      throwsFormatException,
    );
  });
}

/// Only exercises the private header check through the public factory.
class MessageClipReject {
  static void probe(Uint8List bytes) {
    MessageVoice.fromJson(voiceEnvelope(bytes));
  }
}