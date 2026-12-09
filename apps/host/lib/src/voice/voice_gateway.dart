/// TTS/ASR 统一入口（M08，FR-30/31、NFR-06、AC-11/13）。
///
/// 客户端永不接触厂商 key：试听与合成都走宿主网关，客户端只拿 5 分钟有效的
/// 会话票据。厂商故障/限流只降文字，**绝不换音色、不跨厂商**。
library;

import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import 'voice_profiles.dart';

/// 合成出的音频引用。原始音频不落盘，仅在内存中随结果返回给宿主路由。
class SpeechArtifact {
  const SpeechArtifact({
    required this.ref,
    required this.duration,
    this.audio,
    this.mimeType = 'audio/mpeg',
  });

  final String ref;
  final Duration duration;

  /// 真实厂商返回的音频字节；未配置/假适配器可为空。
  final Uint8List? audio;

  /// 音频 MIME（仅 mp3/wav 对客户端可见）。
  final String mimeType;

  Map<String, Object?> toJson() => {
        'ref': ref,
        'durationMs': duration.inMilliseconds,
      };
}

/// 厂商 TTS 适配器。真实厂商接入不在本切片范围，用可控假适配器测试。
abstract interface class TtsAdapter {
  /// 厂商凭据；客户端票据绝不能包含它。
  String get vendorKey;

  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  });
}

/// 转写结果。
class Transcript {
  const Transcript({required this.text, this.confidence});

  final String text;
  final double? confidence;

  Map<String, Object?> toJson() => {
        'text': text,
        if (confidence != null) 'confidence': confidence,
      };
}

/// 厂商 ASR 适配器。
abstract interface class AsrAdapter {
  Future<Result<Transcript>> transcribe({required List<int> audio});
}

/// 可控 TTS 假适配器：测试通过 [available] 模拟厂商故障。
class FakeTtsAdapter implements TtsAdapter {
  FakeTtsAdapter({this.available = true, this.vendorKey = 'vendor-secret'});

  /// false 时模拟厂商故障/限流。
  bool available;

  @override
  final String vendorKey;

  int calls = 0;

  /// 每次合成请求的实际参数，用于断言 voice_id 从未改变。
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async {
    calls++;
    requests.add(<String, Object?>{
      'provider': provider,
      'model': model,
      'voiceId': voiceId,
      'text': text,
      'params': params,
    });
    if (!available) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '厂商 TTS 不可用');
    }
    return Ok<SpeechArtifact>(
      SpeechArtifact(
        ref: 'audio-$calls',
        duration: Duration(milliseconds: text.length * 60),
      ),
    );
  }
}

/// 未配置真实 TTS 时的兜底：始终降级为文字，绝不悄悄换音色。
class UnavailableTtsAdapter implements TtsAdapter {
  const UnavailableTtsAdapter();

  @override
  String get vendorKey => '';

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) async => err<SpeechArtifact>(FailureCode.modelUnavailable, 'TTS 适配器未配置');
}

/// 可控 ASR 假适配器。
class FakeAsrAdapter implements AsrAdapter {
  FakeAsrAdapter({this.available = true, this.text = 'hello'});

  bool available;
  String text;
  int calls = 0;

  @override
  Future<Result<Transcript>> transcribe({required List<int> audio}) async {
    calls++;
    if (!available) {
      return err<Transcript>(FailureCode.unavailable, 'ASR 不可用');
    }
    return Ok<Transcript>(Transcript(text: text));
  }
}

/// 未配置真实 ASR 时的兜底：转写降级但不阻塞播放。
class UnavailableAsrAdapter implements AsrAdapter {
  const UnavailableAsrAdapter();

  @override
  Future<Result<Transcript>> transcribe({required List<int> audio}) async =>
      err<Transcript>(FailureCode.unavailable, 'ASR 适配器未配置');
}

/// 一次语音回复的结果。
///
/// [spoken] 为 false 时表示厂商故障，已降级为文字；此时 [voiceId]/[provider]
/// 仍是档案原值，绝不改变。
class SpeechOutcome {
  const SpeechOutcome._({
    required this.text,
    required this.provider,
    required this.voiceId,
    this.audioRef,
    this.audio,
    this.mimeType = 'audio/mpeg',
    this.duration = Duration.zero,
    this.downgradeReason,
  });

  factory SpeechOutcome.spoken({
    required String text,
    required String provider,
    required String voiceId,
    required String audioRef,
    Uint8List? audio,
    String mimeType = 'audio/mpeg',
    Duration duration = Duration.zero,
  }) => SpeechOutcome._(
        text: text,
        provider: provider,
        voiceId: voiceId,
        audioRef: audioRef,
        audio: audio,
        mimeType: mimeType,
        duration: duration,
      );

  factory SpeechOutcome.textOnly({
    required String text,
    required String provider,
    required String voiceId,
    required String downgradeReason,
  }) => SpeechOutcome._(
        text: text,
        provider: provider,
        voiceId: voiceId,
        downgradeReason: downgradeReason,
      );

  final String text;
  final String provider;
  final String voiceId;
  final String? audioRef;
  final Uint8List? audio;
  final String mimeType;
  final Duration duration;
  final String? downgradeReason;

  bool get spoken => audioRef != null;
  bool get degraded => downgradeReason != null;

  /// 客户端可直接播放的有界音频（仅真实厂商合成时非空）。
  bool get hasPlayableAudio => spoken && audio != null && audio!.isNotEmpty;

  Map<String, Object?> toJson() => {
        'text': text,
        'provider': provider,
        'voiceId': voiceId,
        'spoken': spoken,
        'mimeType': mimeType,
        if (audioRef != null) 'audioRef': audioRef,
        if (downgradeReason != null) 'downgradeReason': downgradeReason,
      };
}

/// 一次转写结果。[degraded] 为 true 时不阻塞音频播放。
class AsrOutcome {
  const AsrOutcome.success(Transcript this.transcript) : degraded = false;
  const AsrOutcome.degraded() : transcript = null, degraded = true;

  final Transcript? transcript;
  final bool degraded;

  Map<String, Object?> toJson() => {
        'degraded': degraded,
        if (transcript != null) 'transcript': transcript!.toJson(),
      };
}

/// 客户端短期会话票据，5 分钟有效。不含任何厂商 key。
class VoiceTicket {
  const VoiceTicket({
    required this.token,
    required this.aiId,
    required this.expiresAt,
  });

  final String token;
  final AiId aiId;
  final DateTime expiresAt;

  Map<String, Object?> toJson() => {
        'token': token,
        'aiId': aiId.value,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      };
}

/// 本机默认音色绑定：当某 AI 还没有音色档案时，用本机配置的固定
/// `provider + model + voice_id + params` 创建一个（仅一次，之后按档案解析，
/// 不会因为后续配置变化而静默换音色）。
class VoiceProfileDefaults {
  const VoiceProfileDefaults({
    required this.provider,
    required this.model,
    required this.voiceId,
    required this.consentRef,
    this.grantedBy = 'local-config',
    this.params = const <String, Object?>{},
  });

  final String provider;
  final String model;
  final String voiceId;
  final String consentRef;
  final String grantedBy;
  final Map<String, Object?> params;
}

/// 语音厂商适配器绑定接缝：composition 解析该 AI 的 `tts`/`asr` 绑定与凭据后
/// 注入；未注入时保持旧的音色档案 + 本机默认厂商行为。
///
/// 语义：绑定存在即以绑定为准（provider/model 来自绑定矩阵）；绑定缺失返回
/// `Ok(null)` 走旧路径；解析失败返回 `Err`，语音**不跨厂商 fallback**。
final class TtsAdapterBinding {
  const TtsAdapterBinding({
    required this.providerId,
    required this.model,
    required this.adapter,
  });

  final String providerId;
  final String model;
  final TtsAdapter adapter;
}

final class AsrAdapterBinding {
  const AsrAdapterBinding({
    required this.providerId,
    required this.model,
    required this.adapter,
  });

  final String providerId;
  final String model;
  final AsrAdapter adapter;
}

typedef TtsBindingResolver =
    Future<Result<TtsAdapterBinding?>> Function(AiId ai);
typedef AsrBindingResolver =
    Future<Result<AsrAdapterBinding?>> Function(AiId ai);

/// 语音网关：统一 TTS/ASR 入口 + 客户端短期票据 + 本机默认音色绑定。
class VoiceGateway {
  VoiceGateway({
    required VoiceProfiles profiles,
    required TtsAdapter tts,
    required AsrAdapter asr,
    Clock clock = const SystemClock(),
    Duration ticketTtl = const Duration(minutes: 5),
    this.defaultBinding,
    this.ttsBindingResolver,
    this.asrBindingResolver,
  })  : _profiles = profiles,
        _tts = tts,
        _asr = asr,
        _clock = clock,
        _ticketTtl = ticketTtl;

  final VoiceProfiles _profiles;
  final TtsAdapter _tts;
  final AsrAdapter _asr;
  final Clock _clock;
  final Duration _ticketTtl;

  /// 仅本机显式配置时提供；否则为 null（保持既有"无档案即失败"语义）。
  final VoiceProfileDefaults? defaultBinding;

  /// 可选模型接入绑定接缝；null = 完全保持旧行为（测试/旧装配）。
  final TtsBindingResolver? ttsBindingResolver;
  final AsrBindingResolver? asrBindingResolver;

  final Map<String, VoiceTicket> _tickets = <String, VoiceTicket>{};
  int _ticketSeq = 0;

  /// 读取某 AI 的音色档案；缺失且已配置本机默认时创建一次。
  Future<Result<VoiceProfile>> _profileFor(AiId ai) async {
    final existing = await _profiles.get(ai: ai);
    if (existing.isOk) return existing;
    final defaults = defaultBinding;
    if (defaults == null ||
        existing.failureOrNull?.code != FailureCode.notFound) {
      return existing;
    }
    final created = await _profiles.create(
      ai: ai,
      provider: defaults.provider,
      model: defaults.model,
      voiceId: defaults.voiceId,
      consentRef: defaults.consentRef,
      grantedBy: defaults.grantedBy,
      params: defaults.params,
    );
    if (created.isOk) return created;
    // 并发下的唯一约束冲突：重新读取已建立的档案，绝不覆盖。
    return _profiles.get(ai: ai);
  }

  /// 用某 AI 的音色档案合成一句话。
  ///
  /// 若 composition 注入了 TTS 绑定接缝且该 AI 已绑定模型接入 Provider：
  /// provider/model 以显式绑定为准（FR-58 用户显式选择，不是 fallback），
  /// voice_id/params 仍来自该 AI 的固定音色档案。未绑定（`Ok(null)`）时保持
  /// 旧行为：档案 provider/model + 本机默认适配器。
  ///
  /// 任何厂商故障/限流只降文字（[SpeechOutcome.textOnly]，仍为 Ok），
  /// `voice_id` 与 `provider` 保持本次选择，绝不静默换音色或跨厂商 fallback。
  Future<Result<SpeechOutcome>> speak({
    required AiId ai,
    required String text,
  }) async {
    final resolvedBinding = ttsBindingResolver == null
        ? const Ok<TtsAdapterBinding?>(null)
        : await ttsBindingResolver!(ai);
    if (resolvedBinding case Err<TtsAdapterBinding?>(:final failure)) {
      // 绑定存在但 Provider 停用/不可用：不跨厂商 fallback。
      return Err<SpeechOutcome>(failure);
    }
    final binding = resolvedBinding.valueOrNull;
    final profileResult = await _profileFor(ai);
    if (profileResult.isErr) {
      final failure = profileResult.failureOrNull!;
      if (binding != null && failure.code == FailureCode.notFound) {
        // 有绑定但没有音色档案：没有可用的固定 voice_id，不凭空发明。
        return err<SpeechOutcome>(FailureCode.modelUnavailable, '音色未配置');
      }
      return err<SpeechOutcome>(failure.code, failure.message);
    }
    final profile = profileResult.value;
    if (text.trim().isEmpty) {
      return err<SpeechOutcome>(FailureCode.invalidArgument, 'text 不能为空');
    }
    return _synthesize(
      adapter: binding?.adapter ?? _tts,
      provider: binding?.providerId ?? profile.provider,
      model: binding?.model ?? profile.model,
        voiceId: profile.voiceId,
        params: profile.params,
          text: text,
      );
    }

  /// 用调用方显式给定的档案合成（工作台 A/B 预览用）。
  ///
  /// 与 [speak] 不同：不读取、不写持久化档案，参数与音色完全来自 [profile]
  /// （pending revision 预览即传入带 pendingParams 的临时档案）。失败语义与
  /// [speak] 一致：厂商故障降级为 textOnly，绝不换音色。
  Future<Result<SpeechOutcome>> speakWithProfile({
    required VoiceProfile profile,
    required String text,
  }) async {
    if (text.trim().isEmpty) {
      return err<SpeechOutcome>(FailureCode.invalidArgument, 'text 不能为空');
    }
    return _synthesize(
      adapter: _tts,
        provider: profile.provider,
        model: profile.model,
        voiceId: profile.voiceId,
        params: profile.params,
      text: text,
    );
  }

  /// 合成 + 失败降级的唯一实现，保证两条路径语义一致。
  Future<Result<SpeechOutcome>> _synthesize({
    required TtsAdapter adapter,
    required String provider,
    required String model,
    required String voiceId,
    required Map<String, Object?> params,
    required String text,
  }) async {
    try {
      final synthesized = await adapter.synthesize(
        provider: provider,
        model: model,
        voiceId: voiceId,
        text: text,
        params: params,
      );
      if (synthesized.isErr) {
        return Ok<SpeechOutcome>(
          SpeechOutcome.textOnly(
            text: text,
            provider: provider,
            voiceId: voiceId,
            downgradeReason: synthesized.failureOrNull!.code.name,
          ),
        );
      }
      return Ok<SpeechOutcome>(
        SpeechOutcome.spoken(
          text: text,
          provider: provider,
          voiceId: voiceId,
          audioRef: synthesized.value.ref,
          audio: synthesized.value.audio,
          mimeType: synthesized.value.mimeType,
          duration: synthesized.value.duration,
        ),
      );
    } catch (_) {
      // 适配器抛错也按降级处理：只降文字，不换音色。
      return Ok<SpeechOutcome>(
        SpeechOutcome.textOnly(
          text: text,
          provider: provider,
          voiceId: voiceId,
          downgradeReason: FailureCode.modelUnavailable.name,
        ),
      );
    }
  }

  /// 转写一段音频。转写失败不阻塞通话/播放，返回降级结果（仍为 Ok）。
  ///
  /// 若注入了 ASR 绑定接缝且该 AI 已绑定 Provider：使用绑定的适配器；
  /// `Ok(null)` 时保持默认（本机厂商）适配器；解析失败只降级，不跨厂商 fallback。
  Future<Result<AsrOutcome>> transcribe({
    required AiId ai,
    required List<int> audio,
  }) async {
    final resolver = asrBindingResolver;
    if (resolver == null) return transcribeAudio(audio: audio);
    final Result<AsrAdapterBinding?> resolved;
    try {
      resolved = await resolver(ai);
    } catch (_) {
      return const Ok<AsrOutcome>(AsrOutcome.degraded());
    }
    if (resolved.isErr) {
      // 绑定存在但解析失败（Provider 停用/配置损坏）：只降级，不换厂商。
      return const Ok<AsrOutcome>(AsrOutcome.degraded());
    }
    final binding = resolved.valueOrNull;
    if (binding == null) return transcribeAudio(audio: audio);
    return _transcribeWith(adapter: binding.adapter, audio: audio);
  }

  /// 不绑定具体 AI 的音色无关转写（音色只影响 TTS；ASR 用本机厂商配置）。
  Future<Result<AsrOutcome>> transcribeAudio({required List<int> audio}) =>
      _transcribeWith(adapter: _asr, audio: audio);

  Future<Result<AsrOutcome>> _transcribeWith({
    required AsrAdapter adapter,
    required List<int> audio,
  }) async {
    try {
      final result = await adapter.transcribe(audio: audio);
      if (result.isErr) {
        return Ok<AsrOutcome>(const AsrOutcome.degraded());
      }
      return Ok<AsrOutcome>(AsrOutcome.success(result.value));
    } catch (_) {
      return Ok<AsrOutcome>(const AsrOutcome.degraded());
    }
  }

  /// 为客户端签发短期会话票据；客户端凭票据试听/合成，永不接触厂商 key。
  Future<Result<VoiceTicket>> issueTicket({
    required AiId ai,
    required String ownerAccountId,
  }) async {
    final profileResult = await _profiles.get(ai: ai);
    if (profileResult.isErr) {
      final failure = profileResult.failureOrNull!;
      return err<VoiceTicket>(failure.code, failure.message);
    }
    final expiresAt = _clock.now().add(_ticketTtl);
    final token = 'vt_${ownerAccountId}_${ai.value}_${_ticketSeq++}';
    final ticket = VoiceTicket(token: token, aiId: ai, expiresAt: expiresAt);
    _tickets[token] = ticket;
    return Ok<VoiceTicket>(ticket);
  }

  /// 校验票据：无效、错配或过期都返回 unauthenticated。
  Future<Result<VoiceTicket>> redeemTicket({
    required String token,
    required AiId ai,
  }) async {
    final ticket = _tickets[token];
    if (ticket == null || ticket.aiId != ai) {
      return err<VoiceTicket>(FailureCode.unauthenticated, '票据无效');
    }
    if (!_clock.now().isBefore(ticket.expiresAt)) {
      return err<VoiceTicket>(FailureCode.unauthenticated, '票据已过期');
    }
    return Ok<VoiceTicket>(ticket);
  }
}
