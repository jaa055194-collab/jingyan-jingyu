import 'package:client_flutter/features/voice/offline_voice_call_config_store.dart';
import 'package:client_flutter/net/direct_doubao_voice_api.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('voice config record round-trips exact explicit settings', () {
    final asr = DirectAsrConfig(
      endpoint: 'https://asr.example/v1/audio/transcriptions',
      model: 'asr-model',
      apiKey: 'asr-key',
    );
    final tts = DirectTtsConfig(
      endpoint: 'https://tts.example/v1/audio/speech',
      model: 'tts-model',
      apiKey: 'tts-key',
      voice: 'fixed-voice',
      responseFormat: 'wav',
      mime: 'audio/wav',
    );

    final decoded = decodeOfflineVoiceRecord(
      encodeOfflineVoiceRecord(asr, tts),
    );

    expect(decoded.asr!.endpoint, asr.endpoint);
    expect(decoded.asr!.model, 'asr-model');
    expect(decoded.asr!.apiKey, 'asr-key');
    expect(decoded.tts!.endpoint, tts.endpoint);
    expect(decoded.tts!.model, 'tts-model');
    expect(decoded.tts!.apiKey, 'tts-key');
    expect(decoded.tts!.voice, 'fixed-voice');
    expect(decoded.tts!.responseFormat, 'wav');
    expect(decoded.tts!.mime, 'audio/wav');
    expect(decoded.doubao, isNull);
  });

  test('Doubao record round-trips explicit WSS settings and fixed voice', () {
    final config = DirectDoubaoVoiceConfig(
      apiKey: 'doubao-key',
      asrEndpoint: 'wss://voice.example/asr',
      asrResourceId: 'asr-resource',
      ttsEndpoint: 'wss://voice.example/tts',
      ttsResourceId: 'tts-resource',
      voice: 'owner-voice',
      model: 'voice-model',
      format: 'wav',
      sampleRate: 16000,
    );

    final decoded = decodeOfflineVoiceRecord(
      encodeOfflineDoubaoVoiceRecord(config),
    );

    expect(decoded.asr, isNull);
    expect(decoded.tts, isNull);
    expect(decoded.doubao!.apiKey, 'doubao-key');
    expect(decoded.doubao!.asrResourceId, 'asr-resource');
    expect(decoded.doubao!.ttsResourceId, 'tts-resource');
    expect(decoded.doubao!.voice, 'owner-voice');
    expect(decoded.doubao!.model, 'voice-model');
    expect(decoded.doubao!.format, 'wav');
    expect(decoded.doubao!.sampleRate, 16000);
  });

  test('missing voice settings fail closed without exposing stored keys', () {
    expect(
      () => decodeOfflineVoiceRecord(const {
        'version': 1,
        'asr': {'endpoint': 'https://asr.example/v1/audio/transcriptions'},
      }),
      throwsA(
        isA<FormatException>().having(
          (error) => error.toString(),
          'safe error',
          allOf(isNot(contains('asr-key')), isNot(contains('tts-key'))),
        ),
      ),
    );
  });
}
