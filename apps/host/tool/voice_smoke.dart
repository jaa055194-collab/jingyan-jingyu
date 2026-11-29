/// 豆包 TTS/ASR 静音冒烟：只用本机配置合成一段 WAV，再把该 WAV 喂给 ASR
/// 回读文本；**不播放任何声音、不写密钥、不把音频写入仓库**。
///
/// 用法（在 apps/host 下）：
///   dart run tool/voice_smoke.dart --data-dir %LOCALAPPDATA%\Jingyu\host-data
/// 或在仓库根：
///   dart run apps/host/tool/voice_smoke.dart --data-dir ...
///
/// 数据目录 = 宿主数据目录；配置见 `docs/host-setup.md` 与
/// `apps/host/lib/src/voice/doubao_voice_config.dart`。退出码：0 成功，
/// 2 未配置，1 厂商调用失败（输出只有脱敏摘要）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/voice/voice_audio.dart';

Future<void> main(List<String> args) async {
  String? option(String name) {
    for (var i = 0; i < args.length - 1; i++) {
      if (args[i] == name) return args[i + 1];
    }
    return null;
  }

  final dataDir =
      option('--data-dir') ??
      Platform.environment['JINGYU_DATA_DIR'] ??
      '${Platform.environment['LOCALAPPDATA'] ?? '.'}'
          '${Platform.pathSeparator}Jingyu'
          '${Platform.pathSeparator}host-data';
  final text = option('--text') ?? '你好，我是鲸言鲸语的测试语音。';
  final vendor = await DoubaoVoiceVendorConfig.load(
    dataDir: dataDir,
    environment: Platform.environment,
    onWarning: (reason) => stderr.writeln('配置警告：$reason'),
  );
  if (vendor == null) {
    stdout.writeln(
      jsonEncode({'ok': false, 'stage': 'config', 'message': '本机语音厂商未配置'}),
    );
    exitCode = 2;
    return;
  }

  final tts = DoubaoWebSocketTtsAdapter(config: vendor);
  final synthesized = await tts.synthesize(
    provider: 'doubao',
    model: vendor.voiceModel,
    voiceId: vendor.defaultSpeaker,
    text: text,
    params: {...vendor.params, 'format': 'wav', 'sample_rate': 16000},
  );
  if (synthesized.isErr) {
    stdout.writeln(jsonEncode({
      'ok': false,
      'stage': 'tts',
      'failure': synthesized.failureOrNull!.code.name,
      'silent': true,
    }));
    exitCode = 1;
    return;
  }
  final artifact = synthesized.value;
  final audio = artifact.audio ?? Uint8List(0);
  final wav = PcmAudio.fromWav(audio);
  final ttsReport = {
    'audioBytes': audio.length,
    'wav': VoiceAudioFormats.looksLikeWav(audio),
    'durationMs': artifact.duration.inMilliseconds,
    'sha256': audio.isEmpty ? null : sha256.convert(audio).toString(),
    'mimeType': artifact.mimeType,
  };
  if (audio.isEmpty || wav == null) {
    stdout.writeln(
      jsonEncode({'ok': false, 'stage': 'tts-audio', 'silent': true, 'tts': ttsReport}),
    );
    exitCode = 1;
    return;
  }

  final asr = DoubaoWebSocketAsrAdapter(config: vendor);
  final transcribed = await asr.transcribe(audio: audio);
  final asrReport = transcribed.isErr
      ? {'ok': false, 'failure': transcribed.failureOrNull!.code.name}
      : {
          'ok': true,
          'transcript': transcribed.value.text,
          'matched': transcribed.value.text.contains('鲸言鲸语') ||
              transcribed.value.text.contains('测试'),
        };
  final ok = transcribed.isOk;
  stdout.writeln(jsonEncode({
    'ok': ok,
    'silent': true,
    'note': 'no audio playback; bytes stay in memory',
    'config': {
      'ttsResourceId': vendor.ttsResourceId,
      'asrResourceId': vendor.asrResourceId,
      'defaultSpeaker': vendor.defaultSpeaker,
    },
    'tts': ttsReport,
    'asr': asrReport,
  }));
  exitCode = ok ? 0 : 1;
}
