/// 豆包（火山引擎）双向流式 TTS WebSocket 适配器（M08，FR-30/31、NFR-06）。
///
/// 依据官方文档与官方示例端点/帧布局实现；2026-11-29 已用本机密钥静音实测
/// 返回真实 WAV 音频（不播放、不落盘密钥）。实现现有 [TtsAdapter]：
/// * 配置只来自本机 [DoubaoVoiceVendorConfig]（数据目录文件或环境变量）；
/// * 缺配置时 `isConfigured=false`，调用直接返回 modelUnavailable 且不建连；
/// * 失败经 [VoiceGateway] 只降文字，绝不换音色/跨厂商；
/// * `vendorKey` 恒为空；错误文本/日志不包含任何凭据。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/usage_recorder.dart';
import 'doubao_voice_config.dart';
import 'doubao_ws_protocol.dart';
import 'doubao_ws_transport.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';

/// 豆包双向流式 TTS 适配器。
class DoubaoWebSocketTtsAdapter implements TtsAdapter, MeteredTtsAdapter {
  DoubaoWebSocketTtsAdapter({
    required this.config,
    DoubaoWsConnector? connect,
    Duration timeout = const Duration(seconds: 15),
    int maxAudioBytes = 2 * 1024 * 1024,
  }) : _connect = connect ?? defaultDoubaoConnect,
       _timeout = timeout,
       _maxAudioBytes = maxAudioBytes;

  final DoubaoVoiceVendorConfig config;
  final DoubaoWsConnector _connect;
  final Duration _timeout;

  /// 单次合成允许累计的音频上限；超限即失败，避免内存无界增长。
  final int _maxAudioBytes;

  /// 真实适配器不暴露任何密钥。
  @override
  String get vendorKey => '';

  bool get isConfigured => config.ttsConfigured;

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
    if (!config.ttsConfigured) {
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 未配置');
    }
    if (voiceId.trim().isEmpty || text.trim().isEmpty || text.length > 2000) {
      return err<SpeechArtifact>(FailureCode.invalidArgument, '豆包 TTS 参数不完整');
    }
    final endpoint = Uri.tryParse(config.ttsEndpoint);
    if (endpoint == null ||
        (endpoint.scheme != 'ws' && endpoint.scheme != 'wss') ||
        endpoint.host.isEmpty) {
      return err<SpeechArtifact>(FailureCode.forbidden, '豆包 TTS 接入点无效');
    }
    final sessionId = doubaoRandomUuid();
    final headers = <String, String>{
      'X-Api-Key': config.apiKey,
      'X-Api-Resource-Id': config.ttsResourceId,
      'X-Api-Connect-Id': doubaoRandomUuid(),
      'X-Control-Require-Usage-Tokens-Return': '*',
    };
    // T4: config/params/endpoint validation is complete. Reserve and claim
    // immediately before opening the outbound connection; a refused claim
    // never dials the vendor.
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
    Future<void> failUncertain(String reason) async {
      if (submitted && plan != null) {
        await markVoiceUsageUncertain(plan, reason);
      }
    }

    final WebSocket socket;
    try {
      socket = await _connect(endpoint, headers: headers).timeout(_timeout);
    } catch (_) {
      await failUncertain('connectFailure');
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 连接失败');
    }
    Map<String, Object?>? providerUsage;
    try {
      final result = await _exchange(
        socket,
        sessionId: sessionId,
        voiceId: voiceId.trim(),
        model: model.trim(),
        text: text,
        params: params,
        onUsage: (usage) => providerUsage = usage,
      ).timeout(_timeout);
      if (result.isErr) {
        // Error frames, failed/cancelled sessions, missing audio: the request
        // may have been processed/billed, so keep the hold unknown.
        await failUncertain('providerFailure');
        return result;
      }
      final artifact = result.value;
      if (plan != null && submitted) {
        final textWords = _nonNegativeInt(providerUsage?['text_words']);
        final runes = text.runes.length;
        await applyVoiceReceipt(
          plan,
          UsageEvidence(
            items: <UsageMeasuredItem>[
              UsageMeasuredItem(
                itemKey: 'tts_characters',
                metric: 'characters',
                unit: 'character',
                actual: BigInt.from(runes),
                source: textWords != null && textWords == runes
                    ? 'provider_receipt'
                    : 'request_fact',
                confidence: 'exact',
                status: 'known',
              ),
              // Provider-billed characters (`text_words` includes spaces and
              // punctuation). Record the provider number when it differs from
              // the request rune count, as a measured-only item so the bounded
              // `tts_characters` hold is not exceeded.
              if (textWords != null && textWords != runes)
                UsageMeasuredItem(
                  itemKey: 'tts_provider_text_words',
                  metric: 'characters',
                  unit: 'character',
                  actual: BigInt.from(textWords),
                  source: 'provider_receipt',
                  confidence: 'exact',
                  status: 'known',
                ),
              if (artifact.duration.inMilliseconds > 0)
                UsageMeasuredItem(
                  itemKey: 'tts_audio_ms',
                  metric: 'audio_ms',
                  unit: 'audio_ms',
                  actual: BigInt.from(artifact.duration.inMilliseconds),
                  source: 'provider_receipt',
                  confidence: 'derived',
                  status: 'known',
                ),
            ],
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: sessionId,
            providerRequestRef: sessionId,
          ),
        );
      }
      return Ok<SpeechArtifact>(artifact);
    } on TimeoutException {
      await failUncertain('timeout');
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 超时');
    } catch (_) {
      await failUncertain('adapterException');
      return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 失败');
    } finally {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  Future<Result<SpeechArtifact>> _exchange(
    WebSocket socket, {
    required String sessionId,
    required String voiceId,
    required String model,
    required String text,
    required Map<String, Object?> params,
    void Function(Map<String, Object?> usage)? onUsage,
  }) async {
    final iterator = StreamIterator<dynamic>(socket);
    final audio = BytesBuilder(copy: false);
    final audioParams = _audioParams(params);
    final format = audioParams['format']! as String;
    try {
      socket.add(
        DoubaoBinaryProtocol.encodeEvent(
          event: DoubaoEventType.startConnection,
          payload: const {},
        ),
      );
      if (!await _awaitEvent(
        iterator,
        expected: DoubaoEventType.connectionStarted,
        failed: const {
          DoubaoEventType.connectionFailed,
        },
      )) {
        return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 建连失败');
      }
      socket.add(
        DoubaoBinaryProtocol.encodeEvent(
          event: DoubaoEventType.startSession,
          sessionId: sessionId,
          payload: {
            'event': DoubaoEventType.startSession,
            'req_params': {
              'speaker': voiceId,
              if (model.isNotEmpty) 'model': model,
              'audio_params': audioParams,
            },
          },
        ),
      );
      if (!await _awaitEvent(
        iterator,
        expected: DoubaoEventType.sessionStarted,
        failed: const {
          DoubaoEventType.sessionFailed,
          DoubaoEventType.sessionCanceled,
          DoubaoEventType.connectionFailed,
        },
      )) {
        return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 会话失败');
      }
      socket.add(
        DoubaoBinaryProtocol.encodeEvent(
          event: DoubaoEventType.taskRequest,
          sessionId: sessionId,
          payload: {
            'event': DoubaoEventType.taskRequest,
            'req_params': {'text': text},
          },
        ),
      );
      socket.add(
        DoubaoBinaryProtocol.encodeEvent(
          event: DoubaoEventType.finishSession,
          sessionId: sessionId,
          payload: const {},
        ),
      );
      var finished = false;
      while (await iterator.moveNext()) {
        final frame = _frame(iterator.current);
        if (frame == null) continue;
        if (frame.isError) {
          return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 失败');
        }
        if (frame.isAudio) {
          if (frame.payload.isEmpty) continue;
          if (audio.length + frame.payload.length > _maxAudioBytes) {
            return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 音频过大');
          }
          audio.add(frame.payload);
          continue;
        }
        if (!frame.isFullResponse) continue;
        // T4: the provider returns billed usage (`text_words`) with
        // SessionFinish (event 152) and/or UsageResponse (event 154) when the
        // request header asks for it. Keep it for the usage receipt.
        final usage = _usageFromFrame(frame);
        if (usage != null) onUsage?.call(usage);
        final event = frame.event;
        if (event == DoubaoEventType.sessionFinished) {
          finished = true;
          break;
        }
        if (event == DoubaoEventType.sessionFailed ||
            event == DoubaoEventType.sessionCanceled ||
            event == DoubaoEventType.connectionFailed) {
          return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 失败');
        }
      }
      if (!finished) {
        return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 失败');
      }
      _fireAndForget(
        socket,
        DoubaoBinaryProtocol.encodeEvent(
          event: DoubaoEventType.finishConnection,
          payload: const {},
        ),
      );
      final bytes = audio.takeBytes();
      if (bytes.isEmpty) {
        return err<SpeechArtifact>(FailureCode.modelUnavailable, '豆包 TTS 无音频');
      }
      final digest = sha256.convert(bytes).toString();
      return Ok<SpeechArtifact>(
        SpeechArtifact(
          ref: 'doubao-tts:${digest.substring(0, 24)}',
          duration: _durationOf(bytes, format, audioParams),
          audio: bytes,
          mimeType: VoiceAudioFormats.mimeForTtsFormat(format),
        ),
      );
    } finally {
      await iterator.cancel();
    }
  }

  /// 等待指定事件；遇到失败事件/错误帧/流结束都返回 false。
  Future<bool> _awaitEvent(
    StreamIterator<dynamic> iterator, {
    required int expected,
    required Set<int> failed,
  }) async {
    while (await iterator.moveNext()) {
      final frame = _frame(iterator.current);
      if (frame == null) continue;
      if (frame.isError) return false;
      if (frame.isAudio) continue;
      if (!frame.isFullResponse) continue;
      final event = frame.event;
      if (event == expected) return true;
      if (event != null && failed.contains(event)) return false;
    }
    return false;
  }

  void _fireAndForget(WebSocket socket, Uint8List frame) {
    try {
      socket.add(frame);
    } catch (_) {}
  }

  DoubaoFrame? _frame(dynamic raw) {
    if (raw is! List<int>) return null;
    try {
      return DoubaoBinaryProtocol.decodeFrame(Uint8List.fromList(raw));
    } on FormatException {
      return null;
    }
  }

  /// Extract `payload.usage` when a full server frame carries usage data.
  /// Malformed payloads are ignored (the audio/session result still decides).
  Map<String, Object?>? _usageFromFrame(DoubaoFrame frame) {
    try {
      final payload = frame.payloadJson();
      final usage = payload['usage'];
      if (usage is Map) return usage.cast<String, Object?>();
    } on FormatException {
      // Ignore malformed usage payloads.
    }
    return null;
  }

  static int? _nonNegativeInt(Object? value) {
    if (value is int && value >= 0) return value;
    if (value is num && value >= 0 && value == value.roundToDouble()) {
      return value.toInt();
    }
    return null;
  }

  /// 仅保留文档允许的参数；未知键忽略，避免把任意 profile 参数直送厂商。
  Map<String, Object?> _audioParams(Map<String, Object?> params) {
    final formatValue = params['format'];
    final format =
        formatValue is String && VoiceAudioFormats.ttsFormats.contains(formatValue)
        ? formatValue
        : 'mp3';
    final sampleRateValue = params['sample_rate'];
    final sampleRate =
        sampleRateValue is int &&
            VoiceAudioFormats.ttsSampleRates.contains(sampleRateValue)
        ? sampleRateValue
        : 24000;
    final result = <String, Object?>{'format': format, 'sample_rate': sampleRate};
    if (format == 'mp3' || format == 'ogg_opus') {
      final bitRate = params['bit_rate'];
      if (bitRate is int && (bitRate == 64000 || bitRate == 160000)) {
        result['bit_rate'] = bitRate;
      }
    }
    for (final key in const ['speech_rate', 'loudness_rate']) {
      final value = params[key];
      if (value is int && value >= -50 && value <= 100) {
        result[key] = value;
      }
    }
    final pitch = params['pitch'];
    if (pitch is int && pitch >= -12 && pitch <= 12) {
      result['post_process'] = {'pitch': pitch};
    }
    return result;
  }

  Duration _durationOf(
    Uint8List bytes,
    String format,
    Map<String, Object?> audioParams,
  ) {
    if (format == 'wav') {
      final parsed = PcmAudio.fromWav(bytes);
      if (parsed != null) return parsed.duration;
    }
    if (format == 'pcm') {
      final rate = audioParams['sample_rate'];
      final sampleRate = rate is int ? rate : 24000;
      final frames = bytes.length ~/ 2; // 16-bit mono
      if (sampleRate > 0) {
        return Duration(microseconds: (frames * 1000000) ~/ sampleRate);
      }
    }
    return Duration.zero;
  }
}
