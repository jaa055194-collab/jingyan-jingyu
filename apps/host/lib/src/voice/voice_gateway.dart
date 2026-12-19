/// TTS/ASR 统一入口（M08，FR-30/31、NFR-06、AC-11/13）。
///
/// 客户端永不接触厂商 key：试听与合成都走宿主网关，客户端只拿 5 分钟有效的
/// 会话票据。厂商故障/限流只降文字，**绝不换音色、不跨厂商**。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/usage_recorder.dart';
import 'voice_audio.dart';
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

/// T4 media metering: trusted business identity supplied by the caller that
/// actually knows the owner/AI/turn. `requestId` identifies this provider
/// attempt (unique per owner+AI); `taskId` names the business task.
final class VoiceUsageRequest {
  const VoiceUsageRequest({
    required this.ownerId,
    required this.ai,
    required this.requestId,
    required this.taskId,
    required this.origin,
    required this.budgetLayer,
    this.allowDegradedLayer = false,
    this.rootTaskId,
    this.stepId,
    this.attemptNo,
    this.policyRev,
  });

  final String ownerId;
  final AiId ai;
  final String requestId;
  final String taskId;
  final String origin;
  final BudgetLayer budgetLayer;

  /// Trusted gateway policy: B2 degraded still serves the owner's private chat.
  final bool allowDegradedLayer;
  final String? rootTaskId;
  final String? stepId;
  final int? attemptNo;
  final String? policyRev;
}

/// Resolves the owner/AI-scoped recorder at call time. Composition injects the
/// SQLite-backed implementation; null keeps the legacy, unmetered path.
typedef VoiceUsageRecorderResolver =
    UsageRecorder Function({required String ownerId, required AiId ai});

/// One frozen voice/audio outbound attempt: trusted context, provable bounds
/// and the recorder that owns reserve → dispatch → receipt/uncertainty.
final class VoiceUsagePlan {
  const VoiceUsagePlan({
    required this.recorder,
    required this.context,
    required this.bounds,
    this.audioMs,
  });

  final UsageRecorder recorder;
  final UsageAttemptContext context;
  final List<UsageBound> bounds;

  /// Trusted decoded audio duration (WAV/PCM) for ASR, or null when the
  /// duration cannot be proven. Never guessed from byte size.
  final int? audioMs;
}

/// Adapter that can meter its own outbound request at the transport boundary.
/// Keeping this as a separate interface leaves test/legacy adapters untouched;
/// they simply stay unmetered (and the gateway calls [TtsAdapter.synthesize]).
abstract interface class MeteredTtsAdapter implements TtsAdapter {
  Future<Result<SpeechArtifact>> synthesizeMetered({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
    required VoiceUsagePlan usage,
  });
}

/// Metered ASR sibling of [AsrAdapter].
abstract interface class MeteredAsrAdapter implements AsrAdapter {
  Future<Result<Transcript>> transcribeMetered({
    required List<int> audio,
    required VoiceUsagePlan usage,
  });
}

const String voiceUsageDigestVersion = 't4-media-v1';

/// Canonical JSON (sorted map keys) so the frozen request digest is stable
/// across retries of the same content. Never contains credentials.
String voiceUsageDigest(Object? content) => sha256
    .convert(utf8.encode(jsonEncode(_canonicalUsageJson(content))))
    .toString();

Object? _canonicalUsageJson(Object? value) {
  if (value is Map) {
    final keys = <String>[
      for (final key in value.keys) key.toString(),
    ]..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalUsageJson(value[key]),
    };
  }
  if (value is List) {
    return <Object?>[for (final item in value) _canonicalUsageJson(item)];
  }
  return value;
}

/// `UsageRequestId` suffix for the distinct provider attempts of one task.
String voiceUsageAttemptId(String taskId, String suffix) => '${taskId}_$suffix';

/// Outcome of [acquireVoiceUsage]. `acquired` is always true when returned
/// (otherwise the helper returns an error); `metered` is false for the
/// `usageNotMeteredReason` path, where the caller must send the request
/// without recording anything (never an acquired reservation).
final class VoiceUsagePermit {
  const VoiceUsagePermit.allow() : acquired = true, metered = true;
  const VoiceUsagePermit.unmetered() : acquired = true, metered = false;

  final bool acquired;
  final bool metered;
}

/// Acquires the right to dispatch one metered voice request: reserve in the
/// recorder's write transaction, then conditionally claim dispatch. Returns an
/// error when the request must not leave the host (budget hard stop, unknown
/// hold / unprovable bound, replay, or a refused claim). A reserve/claim
/// result with reason [usageNotMeteredReason] means "not metered": proceed
/// without recording and never treat it as an acquired reservation. This
/// caller is then responsible for either applying a receipt or marking the
/// attempt uncertain only when `metered` is true.
Future<Result<VoiceUsagePermit>> acquireVoiceUsage(VoiceUsagePlan usage) async {
  final requestId = usage.context.requestId;
  final Result<UsageReservation> reserved;
  try {
    reserved = await usage.recorder.reserve(usage.context, usage.bounds);
  } catch (_) {
    return err<VoiceUsagePermit>(
      FailureCode.unavailable,
      'Usage recording unavailable',
    );
  }
  if (reserved case Err<UsageReservation>(:final failure)) {
    // Budget denial / unprovable bound / conflict: the adapter must not send.
    return Err<VoiceUsagePermit>(failure);
  }
  final reservation = reserved.value;
  if (reservation.reason == usageNotMeteredReason) {
    // Not metered (e.g. no complete budget configuration): send without
    // recording; do not claim dispatch or touch receipts.
    return const Ok<VoiceUsagePermit>(VoiceUsagePermit.unmetered());
  }
  if (!reservation.acquired) {
    // Replay or an already-owned attempt: never dispatch a second provider call.
    return err<VoiceUsagePermit>(
      FailureCode.conflict,
      'Usage attempt is ${reservation.state}',
    );
  }
  final Result<UsageReservation> claimed;
  try {
    claimed = await usage.recorder.claimDispatch(
      requestId,
      expectedRevision: reservation.revision,
    );
  } catch (_) {
    await confirmVoiceNoCharge(usage, 'dispatchNotClaimed');
    return err<VoiceUsagePermit>(
      FailureCode.unavailable,
      'Usage dispatch unavailable',
    );
  }
  if (claimed case Err<UsageReservation>(:final failure)) {
    // Nothing was handed off; release the hold with the dispatch-refused proof.
    await confirmVoiceNoCharge(usage, 'dispatchNotClaimed');
    return Err<VoiceUsagePermit>(failure);
  }
  final claim = claimed.value;
  if (claim.reason == usageNotMeteredReason) {
    return const Ok<VoiceUsagePermit>(VoiceUsagePermit.unmetered());
  }
  if (!claim.acquired) {
    // Another claimer owns the attempt; never release its hold or send.
    return err<VoiceUsagePermit>(
      FailureCode.conflict,
      'Usage attempt was not claimed',
    );
  }
  return const Ok<VoiceUsagePermit>(VoiceUsagePermit.allow());
}

/// Best-effort final receipt: the provider already returned content, so a
/// ledger failure must not turn a paid delivery into a vendor failure. The
/// unapplied hold stays on the ledger for reconciliation.
Future<void> applyVoiceReceipt(
  VoiceUsagePlan usage,
  UsageEvidence evidence,
) async {
  try {
    await usage.recorder.applyReceipt(usage.context.requestId, evidence);
  } catch (_) {
    // Keep the hold; never discard delivered provider content.
  }
}

/// Best-effort uncertain marking for a request that may have left the host.
Future<void> markVoiceUsageUncertain(
  VoiceUsagePlan usage,
  String reason,
) async {
  try {
    await usage.recorder.markUncertain(usage.context.requestId, reason: reason);
  } catch (_) {
    // The hold remains; reconciliation will see the attempt.
  }
}

/// Best-effort no-charge confirmation for an attempt that never left the host.
Future<void> confirmVoiceNoCharge(
  VoiceUsagePlan usage,
  String reason,
) async {
  try {
    await usage.recorder.confirmNoCharge(
      usage.context.requestId,
      reason: reason,
    );
  } catch (_) {
    // Nothing was sent; a stranded hold is still safer than a false charge.
  }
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
  const AsrOutcome.success(Transcript this.transcript)
    : degraded = false,
      reason = null;
  const AsrOutcome.degraded({this.reason}) : transcript = null, degraded = true;

  final Transcript? transcript;
  final bool degraded;

  /// Optional safe reason code for a degraded outcome (e.g. a budget or
  /// unknown-usage block); never a vendor message or credential.
  final String? reason;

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
    this.backend = 'cloud',
  });

  final String providerId;
  final String model;
  final TtsAdapter adapter;

  /// `cloud` (vendor endpoint) or `hostLocal` (registered loopback provider).
  final String backend;
}

final class AsrAdapterBinding {
  const AsrAdapterBinding({
    required this.providerId,
    required this.model,
    required this.adapter,
    this.backend = 'cloud',
  });

  final String providerId;
  final String model;
  final AsrAdapter adapter;

  /// `cloud` (vendor endpoint) or `hostLocal` (registered loopback provider).
  final String backend;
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
    this.usageRecorderFor,
    this.defaultVendorProvider = 'doubao',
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

  /// T4 media metering: owner/AI-scoped recorder resolver from composition.
  /// Null keeps the legacy, unmetered behavior; callers that pass a
  /// [VoiceUsageRequest] are metered only when the chosen adapter implements
  /// [MeteredTtsAdapter]/[MeteredAsrAdapter].
  final VoiceUsageRecorderResolver? usageRecorderFor;

  /// Provider label for the legacy (non-binding) vendor adapters. TTS takes
  /// provider/model from the AI's voice profile; the legacy ASR adapter has no
  /// profile, so this trusted label is used for attribution only.
  final String defaultVendorProvider;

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

  /// Build the TTS metering plan for this attempt when the caller supplied a
  /// trusted identity and composition injected a recorder resolver. Null keeps
  /// the legacy, unmetered path.
  VoiceUsagePlan? _ttsUsagePlan({
    required VoiceUsageRequest? usage,
    required String provider,
    required String model,
    required String backend,
    required String voiceId,
    required Map<String, Object?> params,
    required String text,
  }) {
    if (usage == null) return null;
    final resolver = usageRecorderFor;
    if (resolver == null) return null;
    final recorder = resolver(ownerId: usage.ownerId, ai: usage.ai);
    final digest = voiceUsageDigest(<String, Object?>{
      'v': 1,
      'capability': 'tts',
      'provider': provider,
      'model': model,
      'voiceId': voiceId,
      'text': text,
      'params': params,
    });
    return VoiceUsagePlan(
      recorder: recorder,
      context: UsageAttemptContext(
        requestId: usage.requestId,
        requestDigest: digest,
        digestVersion: voiceUsageDigestVersion,
        capability: 'tts',
        budgetLayer: usage.budgetLayer.name,
        origin: usage.origin,
        executor: 'host',
        backend: backend,
        startedAtUtc: _clock.now().toUtc().toIso8601String(),
        allowDegradedLayer: usage.allowDegradedLayer,
        taskId: usage.taskId,
        rootTaskId: usage.rootTaskId,
        stepId: usage.stepId,
        attemptNo: usage.attemptNo,
        providerRef: provider,
        modelRef: model.isEmpty ? null : model,
        policyRev: usage.policyRev,
      ),
      bounds: <UsageBound>[
        UsageBound(
          itemKey: 'tts_characters',
          metric: 'characters',
          unit: 'character',
          maxQuantity: BigInt.from(text.runes.length),
          proofKind: 'text_runes',
          proofVersion: 'tts-text-runes-v1',
        ),
      ],
    );
  }

  /// Build the ASR metering plan. The audio duration is derived only from
  /// trusted decoding of the WAV container (`pcm_frames`); otherwise the bound
  /// is explicitly unbounded (never guessed from byte size).
  VoiceUsagePlan? _asrUsagePlan({
    required VoiceUsageRequest? usage,
    required String provider,
    required String? model,
    required String backend,
    required List<int> audio,
  }) {
    if (usage == null) return null;
    final resolver = usageRecorderFor;
    if (resolver == null) return null;
    final recorder = resolver(ownerId: usage.ownerId, ai: usage.ai);
    final bytes = audio is Uint8List ? audio : Uint8List.fromList(audio);
    final audioMs = PcmAudio.fromWav(bytes)?.duration.inMilliseconds;
    final digest = voiceUsageDigest(<String, Object?>{
      'v': 1,
      'capability': 'asr',
      'provider': provider,
      'model': model,
      'audioSha256': sha256.convert(bytes).toString(),
    });
    return VoiceUsagePlan(
      recorder: recorder,
      audioMs: audioMs,
      context: UsageAttemptContext(
        requestId: usage.requestId,
        requestDigest: digest,
        digestVersion: voiceUsageDigestVersion,
        capability: 'asr',
        budgetLayer: usage.budgetLayer.name,
        origin: usage.origin,
        executor: 'host',
        backend: backend,
        startedAtUtc: _clock.now().toUtc().toIso8601String(),
        allowDegradedLayer: usage.allowDegradedLayer,
        taskId: usage.taskId,
        rootTaskId: usage.rootTaskId,
        stepId: usage.stepId,
        attemptNo: usage.attemptNo,
        providerRef: provider,
        modelRef: model,
        policyRev: usage.policyRev,
      ),
      bounds: <UsageBound>[
        if (audioMs != null)
          UsageBound(
            itemKey: 'audio_ms',
            metric: 'audio_ms',
            unit: 'audio_ms',
            maxQuantity: BigInt.from(audioMs),
            proofKind: 'pcm_frames',
            proofVersion: 'asr-pcm-frames-v1',
          )
        else
          const UsageBound(
            itemKey: 'audio_ms',
            metric: 'audio_ms',
            unit: 'audio_ms',
            proofKind: 'unbounded',
            proofVersion: 'asr-duration-unbounded-v1',
          ),
      ],
    );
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
    VoiceUsageRequest? usage,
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
    final adapter = binding?.adapter ?? _tts;
    final provider = binding?.providerId ?? profile.provider;
    final model = binding?.model ?? profile.model;
    final plan = _ttsUsagePlan(
      usage: usage,
      provider: provider,
      model: model,
      backend: binding?.backend ?? 'cloud',
      voiceId: profile.voiceId,
      params: profile.params,
      text: text,
    );
    return _synthesize(
      adapter: adapter,
      provider: provider,
      model: model,
      voiceId: profile.voiceId,
      params: profile.params,
      text: text,
      usage: plan,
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
    VoiceUsageRequest? usage,
  }) async {
    if (text.trim().isEmpty) {
      return err<SpeechOutcome>(FailureCode.invalidArgument, 'text 不能为空');
    }
    final plan = _ttsUsagePlan(
      usage: usage,
      provider: profile.provider,
      model: profile.model,
      // The explicit-profile preview always uses the injected default vendor
      // adapter; the per-AI binding adapter is not consulted on this path.
      backend: 'cloud',
      voiceId: profile.voiceId,
      params: profile.params,
      text: text,
    );
    return _synthesize(
      adapter: _tts,
      provider: profile.provider,
      model: profile.model,
      voiceId: profile.voiceId,
      params: profile.params,
      text: text,
      usage: plan,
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
    VoiceUsagePlan? usage,
  }) async {
    try {
      final synthesized = usage != null && adapter is MeteredTtsAdapter
          ? await adapter.synthesizeMetered(
              provider: provider,
              model: model,
              voiceId: voiceId,
              text: text,
              params: params,
              usage: usage,
            )
          : await adapter.synthesize(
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
  /// 传入 [usage] 时，绑定路径与默认厂商路径都会计量（仅当适配器支持
  /// [MeteredAsrAdapter]）；无 AI 归属的 [transcribeAudio] 本轮不计量。
  Future<Result<AsrOutcome>> transcribe({
    required AiId ai,
    required List<int> audio,
    VoiceUsageRequest? usage,
  }) async {
    final resolver = asrBindingResolver;
    if (resolver == null) {
      return _transcribeWith(
        adapter: _asr,
        audio: audio,
        usage: _asrUsagePlan(
          usage: usage,
          provider: defaultVendorProvider,
          model: null,
          backend: 'cloud',
          audio: audio,
        ),
      );
    }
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
    if (binding == null) {
      return _transcribeWith(
        adapter: _asr,
        audio: audio,
        usage: _asrUsagePlan(
          usage: usage,
          provider: defaultVendorProvider,
          model: null,
          backend: 'cloud',
          audio: audio,
        ),
      );
    }
    return _transcribeWith(
      adapter: binding.adapter,
      audio: audio,
      usage: _asrUsagePlan(
        usage: usage,
        provider: binding.providerId,
        model: binding.model,
        backend: binding.backend,
        audio: audio,
      ),
    );
  }

  /// 不绑定具体 AI 的音色无关转写（音色只影响 TTS；ASR 用本机厂商配置）。
  /// T4 本轮不计量（无 AI 归属；`/voice/transcription` 与语音房旁听保持原样）。
  Future<Result<AsrOutcome>> transcribeAudio({required List<int> audio}) =>
      _transcribeWith(adapter: _asr, audio: audio);

  Future<Result<AsrOutcome>> _transcribeWith({
    required AsrAdapter adapter,
    required List<int> audio,
    VoiceUsagePlan? usage,
  }) async {
    try {
      final result = usage != null && adapter is MeteredAsrAdapter
          ? await adapter.transcribeMetered(
              audio: audio,
              usage: usage,
            )
          : await adapter.transcribe(audio: audio);
      if (result.isErr) {
        return Ok<AsrOutcome>(
          AsrOutcome.degraded(reason: result.failureOrNull!.code.name),
        );
      }
      return Ok<AsrOutcome>(AsrOutcome.success(result.value));
    } catch (_) {
      return Ok<AsrOutcome>(
        AsrOutcome.degraded(reason: FailureCode.modelUnavailable.name),
      );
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
