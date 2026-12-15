import 'dart:io';

import 'package:client_flutter/net/voice_message_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';

/// P2-13：语音消息格式契约（v4.3 协议修订，2026-12-15 业主确认 2B：保留 WAV）。
///
/// 规格 FR-19 曾要求“统一 AAC-LC 单声道 48k `.m4a`”，而 Android 录音端实际为
/// 16 kHz 单声道 16-bit PCM WAV（与转写输入一致）。本测试把修订后的规格、
/// 兼容矩阵文档与客户端常量锁在一起，避免三者再次漂移。
void main() {
  // `flutter test` 以 apps/client_flutter 为工作目录。
  final root = Directory.current.parent.parent.path;
  final spec = File('$root/鲸言鲸语-需求规格-v4.2.md');
  final matrix = File('$root/docs/voice-message-format.md');

  test('spec FR-19 records the WAV decision and keeps m4a as a compatible legacy container', () {
    final text = spec.readAsStringSync();
    final start = text.indexOf('**FR-19 语音消息**');
    expect(start, greaterThanOrEqualTo(0), reason: 'FR-19 section must exist');
    final end = text.indexOf('**FR-20', start);
    final section = text.substring(start, end);
    expect(
      section,
      isNot(contains('统一 **AAC-LC 单声道 48k `.m4a`**')),
      reason: 'the superseded uniform-AAC statement must be revised, not kept verbatim',
    );
    expect(section, contains('16 kHz 单声道 16-bit PCM `.wav`'));
    expect(section, contains('AAC-LC 单声道 48 kHz `.m4a`'));
    expect(section, contains('docs/voice-message-format.md'));
  });

  test('compatibility matrix documents the constants implemented by the client', () {
    expect(matrix.existsSync(), isTrue, reason: 'docs/voice-message-format.md must exist');
    final doc = matrix.readAsStringSync();

    // Client read/playback bound and the two accepted containers.
    expect(MessageVoice.maxBytes, 8 * 1024 * 1024);
    expect(MessageVoice.wavMime, 'audio/wav');
    expect(MessageVoice.mp4Mime, 'audio/mp4');
    expect(doc, contains('8388608'));
    expect(doc, contains('audio/wav'));
    expect(doc, contains('audio/mp4'));

    // Recorder / transcription audio contract: 16 kHz mono 16-bit PCM, <= 60 s.
    expect(VoiceClip.sampleRateHz, 16000);
    expect(VoiceClip.maxDurationMs, 60000);
    expect(VoiceTranscriptionApi.maxBytes, 2 * 1024 * 1024);
    expect(doc, contains('16000'));
    expect(doc, contains('60000'));
    expect(doc, contains('2097152'));
    expect(doc, contains('16 kHz'));
    expect(doc, contains('单声道'));
    expect(doc, contains('16-bit'));

    // A maximum-duration recording still fits the transcription bound:
    // 60 s * 16000 Hz * 2 B + 44 B header = 1,920,044 B <= 2 MiB.
    expect(16000 * 2 * 60 + 44, 1920044);
    expect(1920044, lessThanOrEqualTo(VoiceTranscriptionApi.maxBytes));
    expect(doc, contains('1920044'));
  });
}
