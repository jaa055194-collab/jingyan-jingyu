/// OpenAI 兼容的真实 TTS/ASR 厂商适配器（M08，FR-30/31、NFR-06、AC-11/13）。
///
/// 只依赖注入的受控 HTTP 传输（生产为 `GuardedHttpTransport.request`）与按
/// provider 解析的凭据；**不写死任何 key**。客户端永不见 key：适配器不经任何
/// 响应/日志/错误暴露凭据，`vendorKey` 恒为空串。
///
/// 语义（由 [VoiceGateway] 兜底）：不做本地 TTS；失败只降文字，绝不换音色、
/// 不跨厂商。本切片不落盘音频、不做音频处理。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../security/guarded_http.dart';
import '../storage/usage_recorder.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';

/// 与 [GuardedHttpTransport.request] 完全同形的受控传输回调。
///
/// 生产直接注入 `GuardedHttpTransport(...).request`；测试注入 loopback 假传输。
typedef VoiceGuardedRequest =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

/// 按 provider 解析出的厂商接入点。key 只在宿主内存里存在。
class VoiceVendorConfig {
  const VoiceVendorConfig({required this.baseUrl, required this.apiKey});
  final String baseUrl;
  final String apiKey;
}

/// 按 provider 解析厂商配置；失败返回 Err 且不会发起请求。
typedef VoiceVendorConfigResolver =
    Future<Result<VoiceVendorConfig>> Function(String provider);

Uri? _endpoint(String baseUrl, String suffix) {
  final Uri base;
  try {
    base = Uri.parse(baseUrl);
  } on FormatException {
    return null;
  }
  if ((base.scheme != 'http' && base.scheme != 'https') ||
      base.host.isEmpty ||
      base.hasQuery ||
      base.hasFragment ||
      base.userInfo.isNotEmpty ||
      base.authority.contains('@')) {
    return null;
  }
  final trimmed = base.path.replaceFirst(RegExp(r'/+$'), '');
  return base.replace(path: '$trimmed$suffix');
}

/// OpenAI 兼容 `/v1/audio/speech` 合成适配器。
class OpenAiCompatibleTtsAdapter implements TtsAdapter, MeteredTtsAdapter {
  OpenAiCompatibleTtsAdapter({
    required VoiceGuardedRequest request,
    required VoiceVendorConfigResolver resolveConfig,
  }) : _request = request,
       _resolveConfig = resolveConfig;

  final VoiceGuardedRequest _request;
  final VoiceVendorConfigResolver _resolveConfig;

  /// 客户端可播放的 TTS 输出格式 → MIME。播放链只承诺 mp3/wav；其它格式
  /// （opus/pcm/flac/aac）在出站前拒绝，避免把不可播放内容标成“已合成”。
  static const Map<String, String> playableFormats = {
    'mp3': 'audio/mpeg',
    'wav': 'audio/wav',
  };

  /// 真实适配器不暴露任何 key；客户端票据因此不可能带上厂商凭据。
  @override
  String get vendorKey => '';

  @override
  Future<Result<SpeechArtifact>> synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
  }) => _synthesize(
    provider: provider,
    model: model,
    voiceId: voiceId,
    text: text,
    params: params,
  );

  @override
  Future<Result<SpeechArtifact>> synthesizeMetered({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
    required VoiceUsagePlan usage,
  }) => _synthesize(
    provider: provider,
    model: model,
    voiceId: voiceId,
    text: text,
    params: params,
    usage: usage,
  );

  Future<Result<SpeechArtifact>> _synthesize({
    required String provider,
    required String model,
    required String voiceId,
    required String text,
    required Map<String, Object?> params,
    VoiceUsagePlan? usage,
  }) async {
    if (provider.trim().isEmpty ||
        model.trim().isEmpty ||
        voiceId.trim().isEmpty ||
        text.trim().isEmpty) {
      return err<SpeechArtifact>(FailureCode.invalidArgument, 'TTS 参数不完整');
    }
    final rawFormat = params['response_format'];
    final format = rawFormat is String && rawFormat.trim().isNotEmpty
        ? rawFormat.trim().toLowerCase()
        : 'mp3';
    final mimeType = playableFormats[format];
    if (mimeType == null) {
      return err<SpeechArtifact>(
        FailureCode.invalidArgument,
        'TTS 仅支持 mp3/wav 输出',
      );
    }
    final resolved = await _resolveConfig(provider);
    if (resolved.isErr) {
      final failure = resolved.failureOrNull!;
      return err<SpeechArtifact>(failure.code, failure.message);
    }
    final config = resolved.value;
    final endpoint = _endpoint(config.baseUrl, '/audio/speech');
    if (endpoint == null) {
      return err<SpeechArtifact>(FailureCode.forbidden, 'TTS 接入点无效');
    }
    final payload = <String, Object?>{
      'model': model,
      'input': text,
      'voice': voiceId,
      'response_format': format,
    };
    final speed = params['speed'];
    if (speed is num && speed > 0) payload['speed'] = speed;
    final instructions = params['instructions'];
    if (instructions is String && instructions.trim().isNotEmpty) {
      payload['instructions'] = instructions;
    }

    // T4: local validation, credentials and endpoint checks are complete. The
    // reservation/claim runs immediately before the first outbound byte; a
    // refused claim means the provider is never called.
    var submitted = false;
    final plan = usage;
    if (plan != null) {
      final acquired = await acquireVoiceUsage(plan);
      if (acquired case Err<VoiceUsagePermit>(:final failure)) {
        return Err<SpeechArtifact>(failure);
      }
      // `notMetered` means: send without recording; never claim receipts.
      submitted = acquired.value.metered;
    }
    try {
      final response = await _request(
        'POST',
        endpoint,
        headers: {
          'content-type': 'application/json',
          'authorization': 'Bearer ${config.apiKey}',
        },
        body: utf8.encode(jsonEncode(payload)),
      );
      if (response.isErr) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'transportFailure');
        }
        final code = response.failureOrNull!.code == FailureCode.forbidden
            ? FailureCode.forbidden
            : FailureCode.modelUnavailable;
        return err<SpeechArtifact>(code, 'TTS 厂商请求失败');
      }
      final value = response.value;
      if (value.statusCode == 401 || value.statusCode == 403) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'providerAuthFailure');
        }
        return err<SpeechArtifact>(FailureCode.forbidden, 'TTS 厂商授权失败');
      }
      if (value.statusCode == 429) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'providerRateLimited');
        }
        return err<SpeechArtifact>(FailureCode.rateLimited, 'TTS 厂商限流');
      }
      if (value.statusCode != 200 || value.body.isEmpty) {
        // A successful status with an empty body may still have been billed;
        // never treat it as a known zero.
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(
            plan,
            value.statusCode != 200
                ? 'providerHttp${value.statusCode}'
                : 'providerEmptyBody',
          );
        }
        return err<SpeechArtifact>(FailureCode.modelUnavailable, 'TTS 厂商不可用');
      }
      // 真实响应字节原样交给播放链；音频不落盘，只用内容哈希做 opaque 句柄。
      // 时长只在厂商返回可解析的 WAV 时本地计算，其它格式未知如实记 0。
      final bytes = Uint8List.fromList(value.body);
      final digest = sha256.convert(bytes).toString();
      final duration = format == 'wav'
          ? (PcmAudio.fromWav(bytes)?.duration ?? Duration.zero)
          : Duration.zero;
      if (plan != null && submitted) {
        final providerRef = _providerRequestRef(value.headers);
        await applyVoiceReceipt(
          plan,
          UsageEvidence(
            items: <UsageMeasuredItem>[
              UsageMeasuredItem(
                itemKey: 'tts_characters',
                metric: 'characters',
                unit: 'character',
                actual: BigInt.from(text.runes.length),
                source: 'request_fact',
                confidence: 'exact',
                status: 'known',
              ),
              if (duration.inMilliseconds > 0)
                UsageMeasuredItem(
                  itemKey: 'tts_audio_ms',
                  metric: 'audio_ms',
                  unit: 'audio_ms',
                  actual: BigInt.from(duration.inMilliseconds),
                  source: 'provider_receipt',
                  confidence: 'derived',
                  status: 'known',
                ),
            ],
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: providerRef ?? 'adapter-final',
            providerRequestRef: providerRef,
          ),
        );
      }
      return Ok<SpeechArtifact>(
        SpeechArtifact(
          ref: 'vendor-tts:${digest.substring(0, 24)}',
          duration: duration,
          audio: bytes,
          mimeType: mimeType,
        ),
      );
    } catch (_) {
      if (submitted && plan != null) {
        await markVoiceUsageUncertain(plan, 'adapterException');
      }
      rethrow;
    }
  }
}

/// OpenAI 兼容 `/v1/audio/transcriptions` 转写适配器。
class OpenAiCompatibleAsrAdapter implements AsrAdapter, MeteredAsrAdapter {
  OpenAiCompatibleAsrAdapter({
    required VoiceGuardedRequest request,
    required VoiceVendorConfigResolver resolveConfig,
    required String provider,
    required String model,
  }) : _request = request,
       _resolveConfig = resolveConfig,
       _provider = provider,
       _model = model;

  final VoiceGuardedRequest _request;
  final VoiceVendorConfigResolver _resolveConfig;
  final String _provider;
  final String _model;
  static final _random = Random.secure();

  @override
  Future<Result<Transcript>> transcribe({required List<int> audio}) =>
      _transcribe(audio: audio);

  @override
  Future<Result<Transcript>> transcribeMetered({
    required List<int> audio,
    required VoiceUsagePlan usage,
  }) => _transcribe(audio: audio, usage: usage);

  Future<Result<Transcript>> _transcribe({
    required List<int> audio,
    VoiceUsagePlan? usage,
  }) async {
    if (audio.isEmpty) {
      return err<Transcript>(FailureCode.invalidArgument, '音频为空');
    }
    final format = _asrUploadFormat(audio);
    if (format == null) {
      // 不把未知字节标成 m4a 发给厂商：宁可诚实失败，也不让厂商拒收/误解析。
      return err<Transcript>(FailureCode.invalidArgument, 'ASR 音频格式不受支持');
    }
    final resolved = await _resolveConfig(_provider);
    if (resolved.isErr) {
      final failure = resolved.failureOrNull!;
      return err<Transcript>(failure.code, failure.message);
    }
    final config = resolved.value;
    final endpoint = _endpoint(config.baseUrl, '/audio/transcriptions');
    if (endpoint == null) {
      return err<Transcript>(FailureCode.forbidden, 'ASR 接入点无效');
    }
    final boundary =
        '----jingyu${_random.nextInt(1 << 32).toRadixString(16)}${_random.nextInt(1 << 32).toRadixString(16)}';
    final head = utf8.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="model"\r\n\r\n'
      '$_model\r\n'
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="file"; '
      'filename="${format.fileName}"\r\n'
      'Content-Type: ${format.mimeType}\r\n\r\n',
    );
    final tail = utf8.encode('\r\n--$boundary--\r\n');
    final body = <int>[...head, ...audio, ...tail];

    // T4: reserve/claim at the outbound boundary, after local validation and
    // credential/endpoint checks and immediately before the provider request.
    var submitted = false;
    final plan = usage;
    if (plan != null) {
      final acquired = await acquireVoiceUsage(plan);
      if (acquired case Err<VoiceUsagePermit>(:final failure)) {
        return Err<Transcript>(failure);
      }
      submitted = acquired.value.metered;
    }
    try {
      final response = await _request(
        'POST',
        endpoint,
        headers: {
          'content-type': 'multipart/form-data; boundary=$boundary',
          'authorization': 'Bearer ${config.apiKey}',
        },
        body: body,
      );
      if (response.isErr) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'transportFailure');
        }
        final code = response.failureOrNull!.code == FailureCode.forbidden
            ? FailureCode.forbidden
            : FailureCode.unavailable;
        return err<Transcript>(code, 'ASR 厂商请求失败');
      }
      final value = response.value;
      if (value.statusCode == 401 || value.statusCode == 403) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'providerAuthFailure');
        }
        return err<Transcript>(FailureCode.forbidden, 'ASR 厂商授权失败');
      }
      if (value.statusCode == 429) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'providerRateLimited');
        }
        return err<Transcript>(FailureCode.rateLimited, 'ASR 厂商限流');
      }
      if (value.statusCode != 200) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'providerHttp${value.statusCode}');
        }
        return err<Transcript>(FailureCode.unavailable, 'ASR 厂商不可用');
      }
      String? text;
      try {
        final decoded = jsonDecode(utf8.decode(value.body));
        if (decoded is Map<String, dynamic> && decoded['text'] is String) {
          text = decoded['text'] as String;
        }
      } catch (_) {
        // Fall through to a safe unavailable result below.
      }
      if (text == null) {
        if (submitted && plan != null) {
          await markVoiceUsageUncertain(plan, 'malformedResponse');
        }
        return err<Transcript>(FailureCode.unavailable, 'ASR 响应无效');
      }
      if (plan != null && submitted) {
        final providerRef = _providerRequestRef(value.headers);
        final audioMs = plan.audioMs;
        await applyVoiceReceipt(
          plan,
          UsageEvidence(
            items: <UsageMeasuredItem>[
              UsageMeasuredItem(
                itemKey: 'audio_ms',
                metric: 'audio_ms',
                unit: 'audio_ms',
                // When the decoded duration cannot be proven, the item is
                // recorded as unknown (NULL), never as zero.
                actual: audioMs == null ? null : BigInt.from(audioMs),
                source: audioMs == null ? null : 'request_fact',
                confidence: audioMs == null ? 'unknown' : 'exact',
                status: audioMs == null ? 'unknown' : 'known',
              ),
            ],
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: providerRef ?? 'adapter-final',
            providerRequestRef: providerRef,
          ),
        );
      }
      return Ok<Transcript>(Transcript(text: text));
    } catch (_) {
      if (submitted && plan != null) {
        await markVoiceUsageUncertain(plan, 'adapterException');
      }
      rethrow;
    }
  }
}

/// Provider-side request reference from the response headers, when present.
/// Used only for reconciliation; never includes credentials or request bodies.
String? _providerRequestRef(Map<String, List<String>> headers) {
  const names = <String>{
    'x-request-id',
    'openai-request-id',
    'x-trace-id',
    'request-id',
  };
  for (final entry in headers.entries) {
    if (!names.contains(entry.key.toLowerCase())) continue;
    if (entry.value.isEmpty) continue;
    final value = entry.value.first.trim();
    if (value.isNotEmpty &&
        value.length <= 256 &&
        !RegExp(r'[\x00-\x20\x7f]').hasMatch(value)) {
      return value;
    }
  }
  return null;
}

typedef _AsrUploadFormat = ({String fileName, String mimeType});

/// 按真实字节签名决定 multipart 的文件名/Content-Type：通话链传 WAV
/// （RIFF/WAVE），直连/历史配置可能传 M4A 或 MP3。无法识别时不猜测格式。
_AsrUploadFormat? _asrUploadFormat(List<int> audio) {
  final bytes = audio is Uint8List ? audio : Uint8List.fromList(audio);
  if (VoiceAudioFormats.looksLikeWav(bytes)) {
    return (fileName: 'audio.wav', mimeType: 'audio/wav');
  }
  if (VoiceAudioFormats.looksLikeMp3(bytes)) {
    return (fileName: 'audio.mp3', mimeType: 'audio/mpeg');
  }
  if (_looksLikeM4a(bytes)) {
    return (fileName: 'audio.m4a', mimeType: 'audio/m4a');
  }
  return null;
}

/// ISO BMFF：`size(4) + 'ftyp'` 是 M4A/MP4 的稳定签名。
bool _looksLikeM4a(Uint8List bytes) =>
    bytes.length >= 12 &&
    bytes[4] == 0x66 &&
    bytes[5] == 0x74 &&
    bytes[6] == 0x79 &&
    bytes[7] == 0x70;
