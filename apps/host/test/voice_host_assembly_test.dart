import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// 默认宿主装配契约：本机语音配置（数据目录文件或环境变量）决定是否把真实
/// 豆包 TTS/ASR 适配器接入默认 VoiceModule；缺失时保持既有“只降文字”。
void main() {
  final clock = FakeClock(DateTime.utc(2026, 1, 1));
  const config = HostConfig(dataDir: 'unused-host-data');

  VoiceModule voiceOf(List<HostModule> modules) =>
      modules.whereType<VoiceModule>().single;

  test('unconfigured host keeps the voice adapters unavailable', () {
    final voice = voiceOf(defaultModules(config, clock));
    expect(voice.vendorStatus.fullyConfigured, isFalse);
    expect(voice.vendorStatus.ttsConfigured, isFalse);
    expect(voice.vendorStatus.asrConfigured, isFalse);
    expect(voice.gateway.defaultBinding, isNull);
  });

  test('configured local vendor wires real adapters and a fixed default voice',
      () {
    final voice = voiceOf(
      defaultModules(
        config,
        clock,
        voiceVendor: const DoubaoVoiceVendorConfig(
          apiKey: 'env-only-key',
          defaultSpeaker: 'speaker-1',
          params: {'format': 'mp3', 'sample_rate': 24000},
        ),
      ),
    );
    expect(voice.vendorStatus.provider, 'doubao');
    expect(voice.vendorStatus.ttsConfigured, isTrue);
    expect(voice.vendorStatus.asrConfigured, isTrue);
    expect(voice.vendorStatus.defaultSpeakerConfigured, isTrue);
    final binding = voice.gateway.defaultBinding!;
    expect(binding.provider, 'doubao');
    expect(binding.model, 'seed-tts-2.0-standard');
    expect(binding.voiceId, 'speaker-1');
    expect(binding.consentRef, 'local-owner-doubao-voice');
    expect(binding.params['format'], 'mp3');
  });

  test('api key without a speaker enables ASR but not TTS binding', () {
    final voice = voiceOf(
      defaultModules(
        config,
        clock,
        voiceVendor: const DoubaoVoiceVendorConfig(apiKey: 'env-only-key'),
      ),
    );
    expect(voice.vendorStatus.ttsConfigured, isFalse);
    expect(voice.vendorStatus.asrConfigured, isTrue);
    expect(voice.gateway.defaultBinding, isNull);
  });

  test('malformed local config degrades to unconfigured, never blocks assembly',
      () async {
    final temp = await Directory.systemTemp.createTemp('jingyu-voice-assembly-');
    try {
      await File('${temp.path}${Platform.pathSeparator}'
              '${DoubaoVoiceVendorConfig.fileName}')
          .writeAsString('{bad-json');
      final warnings = <String>[];
      final vendor = await DoubaoVoiceVendorConfig.load(
        dataDir: temp.path,
        environment: const {},
        onWarning: warnings.add,
      );
      expect(vendor, isNull);
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('未配置'));
      final voice = voiceOf(
        defaultModules(
          HostConfig(dataDir: temp.path),
          clock,
          voiceVendor: vendor,
        ),
      );
      expect(voice.vendorStatus.fullyConfigured, isFalse);
      expect(voice.gateway.defaultBinding, isNull);
    } finally {
      await temp.delete(recursive: true);
    }
  });
}
