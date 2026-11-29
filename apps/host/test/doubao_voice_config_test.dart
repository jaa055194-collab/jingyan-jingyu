import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/voice/doubao_voice_config.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('jingyu-voice-config-');
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test('missing local file and env resolves to unconfigured (null)', () async {
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {},
    );
    expect(config, isNull);
  });

  test('reads local data-dir file and never includes key in toString', () async {
    final file = File(
      '${temp.path}${Platform.pathSeparator}${DoubaoVoiceVendorConfig.fileName}',
    );
    await file.writeAsString(
      jsonEncode({
        'apiKey': 'local-secret-key-value',
        'defaultSpeaker': 'speaker-1',
        'params': {'format': 'wav', 'sample_rate': 16000},
      }),
    );
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {},
    );
    expect(config, isNotNull);
    expect(config!.isConfigured, isTrue);
    expect(config.ttsConfigured, isTrue);
    expect(config.asrConfigured, isTrue);
    expect(config.defaultSpeaker, 'speaker-1');
    expect(config.params['format'], 'wav');
    expect(config.toString(), isNot(contains('local-secret-key-value')));
  });

  test('environment overrides the local file', () async {
    final file = File(
      '${temp.path}${Platform.pathSeparator}${DoubaoVoiceVendorConfig.fileName}',
    );
    await file.writeAsString(
      jsonEncode({'apiKey': 'file-key', 'defaultSpeaker': 'speaker-file'}),
    );
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {
        'JINGYU_VOICE_API_KEY': 'env-key',
        'JINGYU_VOICE_DEFAULT_SPEAKER': 'speaker-env',
        'JINGYU_VOICE_TTS_RESOURCE_ID': 'seed-tts-2.0',
      },
    );
    expect(config!.apiKey, 'env-key');
    expect(config.defaultSpeaker, 'speaker-env');
  });

  test('environment alone can configure without any file', () async {
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {
        'JINGYU_VOICE_API_KEY': 'env-only-key',
        'JINGYU_VOICE_DEFAULT_SPEAKER': 'speaker-env',
      },
    );
    expect(config, isNotNull);
    expect(config!.apiKey, 'env-only-key');
  });

  test('malformed JSON reports a generic warning and stays unconfigured',
      () async {
    final file = File(
      '${temp.path}${Platform.pathSeparator}${DoubaoVoiceVendorConfig.fileName}',
    );
    await file.writeAsString('{not-json');
    final warnings = <String>[];
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {},
      onWarning: warnings.add,
    );
    expect(config, isNull);
    expect(warnings, hasLength(1));
    expect(warnings.single, isNot(contains('not-json')));
  });

  test('api key alone configures asr but not tts without a speaker', () async {
    final config = await DoubaoVoiceVendorConfig.load(
      dataDir: temp.path,
      environment: const {'JINGYU_VOICE_API_KEY': 'env-key'},
    );
    expect(config, isNotNull);
    expect(config!.isConfigured, isTrue);
    expect(config.ttsConfigured, isFalse);
    expect(config.asrConfigured, isTrue);
  });
}
