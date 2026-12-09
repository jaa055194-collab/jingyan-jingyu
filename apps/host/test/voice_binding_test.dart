/// 语音网关的模型接入绑定接缝（M05 tts/asr 绑定 → M08 语音消费者）。
///
/// 不触网：用假适配器验证“绑定优先、未绑定保持旧行为、失败不跨厂商 fallback”。
library;

import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_profiles.dart';
import 'package:test/test.dart';

/// 记录每次合成参数的假适配器。
class _RecordingTts implements TtsAdapter {
  _RecordingTts({this.failure});

  final Failure? failure;
  final List<
    ({
      String provider,
      String model,
      String voiceId,
      Map<String, Object?> params,
    })
  >
  calls =
      <
        ({
          String provider,
          String model,
          String voiceId,
          Map<String, Object?> params,
        })
      >[];

  @override
  String get vendorKey => '';

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async {
    calls.add((
      provider: provider,
      model: model,
      voiceId: voiceId,
      params: params,
    ));
    if (failure != null) return Err<SpeechArtifact>(failure!);
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'bound-audio',
        duration: const Duration(milliseconds: 10),
        audio: Uint8List.fromList(const <int>[0xFF, 0xFB, 0x90, 0x00]),
      ),
    );
  }
}

/// 记录转写调用的假适配器。
class _RecordingAsr implements AsrAdapter {
  _RecordingAsr({this.text = 'bound transcript'});

  final String text;
  int calls = 0;

  @override
  Future<Result<Transcript>> transcribe({required List<int> audio}) async {
    calls++;
    return Ok<Transcript>(Transcript(text: text));
  }
}

final _ai = AiId.parse('ai-1');

void main() {
  late InMemoryVoiceProfiles profiles;

  setUp(() async {
    profiles = InMemoryVoiceProfiles(
      clock: FakeClock(DateTime.utc(2026, 1, 1)),
    );
    final created = await profiles.create(
      ai: _ai,
      provider: 'doubao',
      model: 'profile-model',
      voiceId: 'voice-fixed',
      consentRef: 'consent-1',
      grantedBy: 'owner',
      params: const <String, Object?>{'response_format': 'mp3'},
    );
    expect(created.isOk, isTrue, reason: created.failureOrNull?.message);
  });

  group('TTS binding seam', () {
    test('bound tts wins over the local default adapter', () async {
      final defaultTts = _RecordingTts();
      final boundTts = _RecordingTts();
      final gateway = VoiceGateway(
        profiles: profiles,
        tts: defaultTts,
        asr: _RecordingAsr(),
        clock: FakeClock(DateTime.utc(2026, 1, 1)),
        ttsBindingResolver: (ai) async => Ok<TtsAdapterBinding?>(
          TtsAdapterBinding(
            providerId: 'provider-bound',
            model: 'bound-tts-model',
            adapter: boundTts,
          ),
        ),
      );
      final result = await gateway.speak(ai: _ai, text: '你好');

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value.spoken, isTrue);
      expect(defaultTts.calls, isEmpty);
      final call = boundTts.calls.single;
      expect(call.provider, 'provider-bound');
      expect(call.model, 'bound-tts-model');
      expect(call.voiceId, 'voice-fixed');
      expect(call.params['response_format'], 'mp3');
    });

    test(
      'no tts binding keeps the existing profile/default behavior',
      () async {
        final defaultTts = _RecordingTts();
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: defaultTts,
          asr: _RecordingAsr(),
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          ttsBindingResolver: (_) async => const Ok<TtsAdapterBinding?>(null),
        );
        final result = await gateway.speak(ai: _ai, text: '你好');
        expect(result.isOk, isTrue);
        final call = defaultTts.calls.single;
        expect(call.provider, 'doubao');
        expect(call.model, 'profile-model');
        expect(call.voiceId, 'voice-fixed');
      },
    );

    test(
      'binding resolution failure does not fall back to another vendor',
      () async {
        final defaultTts = _RecordingTts();
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: defaultTts,
          asr: _RecordingAsr(),
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          ttsBindingResolver: (_) async => err<TtsAdapterBinding?>(
            FailureCode.modelUnavailable,
            'Provider disabled',
          ),
        );
        final result = await gateway.speak(ai: _ai, text: '你好');
        expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
        expect(defaultTts.calls, isEmpty);
      },
    );

    test(
      'explicit binding supplies provider/model while profile keeps voice_id/params',
      () async {
        // 旧档案 provider 是厂商标签（doubao），绑定是注册表 ID（p_...）：
        // 显式绑定优先，不要求二者字符串相等（否则既有档案永远无法使用绑定）。
        final boundTts = _RecordingTts();
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: _RecordingTts(),
          asr: _RecordingAsr(),
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          ttsBindingResolver: (_) async => Ok<TtsAdapterBinding?>(
            TtsAdapterBinding(
              providerId: 'p_bound',
              model: 'other-model',
              adapter: boundTts,
            ),
          ),
        );
        final result = await gateway.speak(ai: _ai, text: '你好');
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        final call = boundTts.calls.single;
        expect(call.provider, 'p_bound');
        expect(call.model, 'other-model');
        expect(call.voiceId, 'voice-fixed');
        expect(call.params, {'response_format': 'mp3'});
      },
    );

    test(
      'bound vendor failure only degrades to text and keeps the binding',
      () async {
        final boundTts = _RecordingTts(
          failure: const Failure(FailureCode.rateLimited, 'busy'),
        );
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: _RecordingTts(),
          asr: _RecordingAsr(),
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          ttsBindingResolver: (_) async => Ok<TtsAdapterBinding?>(
            TtsAdapterBinding(
              providerId: 'provider-bound',
              model: 'bound-tts-model',
              adapter: boundTts,
            ),
          ),
        );
        final result = await gateway.speak(ai: _ai, text: '你好');
        expect(result.isOk, isTrue);
        expect(result.value.spoken, isFalse);
        expect(result.value.degraded, isTrue);
        expect(result.value.provider, 'provider-bound');
        expect(result.value.voiceId, 'voice-fixed');
        expect(result.value.downgradeReason, FailureCode.rateLimited.name);
      },
    );

    test(
      'bound tts without a voice profile stays honest (no invented voice)',
      () async {
        final emptyProfiles = InMemoryVoiceProfiles(
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
        );
        final boundTts = _RecordingTts();
        final gateway = VoiceGateway(
          profiles: emptyProfiles,
          tts: _RecordingTts(),
          asr: _RecordingAsr(),
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          ttsBindingResolver: (_) async => Ok<TtsAdapterBinding?>(
            TtsAdapterBinding(
              providerId: 'provider-bound',
              model: 'bound-tts-model',
              adapter: boundTts,
            ),
          ),
        );
        final result = await gateway.speak(ai: _ai, text: '你好');
        expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
        expect(boundTts.calls, isEmpty);
      },
    );
  });

  group('ASR binding seam', () {
    test(
      'bound asr wins for the AI, generic transcription keeps the default',
      () async {
        final defaultAsr = _RecordingAsr(text: 'default transcript');
        final boundAsr = _RecordingAsr(text: 'bound transcript');
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: _RecordingTts(),
          asr: defaultAsr,
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          asrBindingResolver: (ai) async => Ok<AsrAdapterBinding?>(
            AsrAdapterBinding(
              providerId: 'provider-bound',
              model: 'bound-asr-model',
              adapter: boundAsr,
            ),
          ),
        );
        final bound = await gateway.transcribe(
          ai: _ai,
          audio: const <int>[1, 2, 3],
        );
        expect(bound.isOk, isTrue);
        expect(bound.value.transcript!.text, 'bound transcript');
        expect(boundAsr.calls, 1);
        expect(defaultAsr.calls, 0);

        // 无 AI 上下文的通用转写（如语音房旁听）保持使用默认适配器。
        final generic = await gateway.transcribeAudio(
          audio: const <int>[1, 2, 3],
        );
        expect(generic.value.transcript!.text, 'default transcript');
        expect(defaultAsr.calls, 1);
      },
    );

    test('no asr binding keeps the default adapter', () async {
      final defaultAsr = _RecordingAsr();
      final gateway = VoiceGateway(
        profiles: profiles,
        tts: _RecordingTts(),
        asr: defaultAsr,
        clock: FakeClock(DateTime.utc(2026, 1, 1)),
        asrBindingResolver: (_) async => const Ok<AsrAdapterBinding?>(null),
      );
      final result = await gateway.transcribe(
        ai: _ai,
        audio: const <int>[1, 2, 3],
      );
      expect(result.value.transcript, isNotNull);
      expect(defaultAsr.calls, 1);
    });

    test(
      'binding resolution failure degrades without another vendor',
      () async {
        final defaultAsr = _RecordingAsr();
        final gateway = VoiceGateway(
          profiles: profiles,
          tts: _RecordingTts(),
          asr: defaultAsr,
          clock: FakeClock(DateTime.utc(2026, 1, 1)),
          asrBindingResolver: (_) async => err<AsrAdapterBinding?>(
            FailureCode.modelUnavailable,
            'Provider disabled',
          ),
        );
        final result = await gateway.transcribe(
          ai: _ai,
          audio: const <int>[1, 2, 3],
        );
        expect(result.isOk, isTrue);
        expect(result.value.degraded, isTrue);
        expect(defaultAsr.calls, 0);
      },
    );
  });

  test('gateway without binding resolvers keeps legacy behavior', () async {
    final defaultTts = _RecordingTts();
    final defaultAsr = _RecordingAsr();
    final gateway = VoiceGateway(
      profiles: profiles,
      tts: defaultTts,
      asr: defaultAsr,
      clock: FakeClock(DateTime.utc(2026, 1, 1)),
    );
    expect((await gateway.speak(ai: _ai, text: 'hi')).isOk, isTrue);
    expect(defaultTts.calls.single.provider, 'doubao');
    expect(
      (await gateway.transcribe(ai: _ai, audio: const <int>[1, 2])).isOk,
      isTrue,
    );
    expect(defaultAsr.calls, 1);
  });
}
