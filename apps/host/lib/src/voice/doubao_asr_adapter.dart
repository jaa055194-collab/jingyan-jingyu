/// 豆包（火山引擎）大模型流式 ASR WebSocket 适配器（M08，FR-30、NFR-06）。
///
/// 端点/鉴权/帧布局按官方文档与官方示例实现；2026-11-29 已用本机密钥静默
/// 实测：同一段合成 WAV（16 kHz/单声道/16-bit）可回读中文文本。
///
/// 生产使用 `bigmodel_nostream`（流式输入、末包返回，适合整段语音转写）；
/// 原始音频只在内存中传给厂商，不落盘、不记录；`vendorKey` 恒为空。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/usage_recorder.dart';
import 'doubao_voice_config.dart';
import 'doubao_ws_protocol.dart';
import 'doubao_ws_transport.dart';
import 'voice_audio.dart';
import 'voice_gateway.dart';

/// 豆包流式 ASR 适配器。
class DoubaoWebSocketAsrAdapter implements AsrAdapter, MeteredAsrAdapter {
  DoubaoWebSocketAsrAdapter({
    required this.config,
    DoubaoWsConnector? connect,
    Duration timeout = const Duration(seconds: 30),
    int maxAudioMs = 60000,
  }) : _connect = connect ?? defaultDoubaoConnect,
       _timeout = timeout,
       _maxAudioMs = maxAudioMs;

  final DoubaoVoiceVendorConfig config;
  final DoubaoWsConnector _connect;
  final Duration _timeout;
  final int _maxAudioMs;

  /// 每包 200ms（16 kHz 单声道 16-bit = 6400 字节/秒）。
  static const int _chunkBytes = 3200;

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
    if (!config.asrConfigured) {
      return err<Transcript>(FailureCode.unavailable, '豆包 ASR 未配置');
    }
    final input = audio is Uint8List ? audio : Uint8List.fromList(audio);
    final pcm = _pcmOf(input);
    if (pcm == null) {
      return err<Transcript>(
        FailureCode.invalidArgument,
        'ASR 仅支持 16kHz 单声道 16-bit PCM/WAV',
      );
    }
    if (pcm.duration.inMilliseconds > _maxAudioMs) {
      return err<Transcript>(FailureCode.invalidArgument, 'ASR 音频过长');
    }
    if (pcm.pcm.isEmpty) {
      return err<Transcript>(FailureCode.invalidArgument, 'ASR 音频为空');
    }
    final endpoint = Uri.tryParse(config.asrEndpoint);
    if (endpoint == null ||
        (endpoint.scheme != 'ws' && endpoint.scheme != 'wss') ||
        endpoint.host.isEmpty) {
      return err<Transcript>(FailureCode.forbidden, '豆包 ASR 接入点无效');
    }
    final requestId = doubaoRandomUuid();
    final headers = <String, String>{
      'X-Api-Key': config.apiKey,
      'X-Api-Resource-Id': config.asrResourceId,
      'X-Api-Request-Id': requestId,
      'X-Api-Connect-Id': doubaoRandomUuid(),
    };
    // T4: local decoding/validation/endpoint checks are complete. Reserve and
    // claim immediately before opening the outbound connection.
    var submitted = false;
    final plan = usage;
    if (plan != null) {
      final acquired = await acquireVoiceUsage(plan);
      if (acquired case Err<VoiceUsagePermit>(:final failure)) {
        return Err<Transcript>(failure);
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
      return err<Transcript>(FailureCode.unavailable, '豆包 ASR 连接失败');
    }
    try {
      final result = await _exchange(socket, pcm).timeout(_timeout);
      if (result.isErr) {
        await failUncertain('providerFailure');
        return result;
      }
      if (plan != null && submitted) {
        // `pcm` was decoded by this adapter; its duration is the trusted
        // audio_ms measure. No byte-size guessing.
        await applyVoiceReceipt(
          plan,
          UsageEvidence(
            items: <UsageMeasuredItem>[
              UsageMeasuredItem(
                itemKey: 'audio_ms',
                metric: 'audio_ms',
                unit: 'audio_ms',
                actual: BigInt.from(pcm.duration.inMilliseconds),
                source: 'request_fact',
                confidence: 'exact',
                status: 'known',
              ),
            ],
            finality: 'final',
            evidenceSource: 'adapter',
            eventId: requestId,
            providerRequestRef: requestId,
          ),
        );
      }
      return result;
    } on TimeoutException {
      await failUncertain('timeout');
      return err<Transcript>(FailureCode.unavailable, '豆包 ASR 超时');
    } catch (_) {
      await failUncertain('adapterException');
      return err<Transcript>(FailureCode.unavailable, '豆包 ASR 失败');
    } finally {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  PcmAudio? _pcmOf(Uint8List input) {
    final isWav = input.length >= 4 &&
        input[0] == 0x52 &&
        input[1] == 0x49 &&
        input[2] == 0x46 &&
        input[3] == 0x46;
    if (isWav) {
      // 声称是 WAV 但无法按 16k/单声道/16-bit 解析：拒绝，不能当裸 PCM 猜。
      final wav = PcmAudio.fromWav(input);
      if (wav == null ||
          wav.sampleRate != 16000 ||
          wav.channels != 1 ||
          wav.bitsPerSample != 16) {
        return null;
      }
      return wav;
    }
    // 裸 PCM：按宿主约定 16 kHz / 单声道 / 16-bit 处理。
    if (input.length < 2 || input.length.isOdd) return null;
    return PcmAudio(
      pcm: input,
      sampleRate: 16000,
      channels: 1,
      bitsPerSample: 16,
    );
  }

  Future<Result<Transcript>> _exchange(WebSocket socket, PcmAudio pcm) async {
    final iterator = StreamIterator<dynamic>(socket);
    try {
      final metadata = jsonEncode({
        'user': {'uid': 'jingyu-host'},
        'audio': {
          'format': 'pcm',
          'codec': 'raw',
          'rate': 16000,
          'bits': 16,
          'channel': 1,
        },
        'request': {
          'model_name': 'bigmodel',
          'enable_itn': true,
          'enable_punc': true,
          'show_utterances': true,
          'enable_nonstream': false,
        },
      });
      socket.add(
        DoubaoBinaryProtocol.encodeJsonRequest(
          payload: Uint8List.fromList(utf8.encode(metadata)),
          sequence: 1,
          compressed: true,
        ),
      );
      final chunks = <Uint8List>[];
      for (var offset = 0; offset < pcm.pcm.length; offset += _chunkBytes) {
        final end = offset + _chunkBytes > pcm.pcm.length
            ? pcm.pcm.length
            : offset + _chunkBytes;
        chunks.add(Uint8List.sublistView(pcm.pcm, offset, end));
      }
      var sequence = 2;
      for (var index = 0; index < chunks.length; index++) {
        socket.add(
          DoubaoBinaryProtocol.encodeAudio(
            payload: chunks[index],
            sequence: sequence,
            last: index == chunks.length - 1,
            compressed: true,
          ),
        );
        sequence++;
        // 让出事件循环，模拟流式节奏并避免单帧过大。
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      String? transcript;
      while (await iterator.moveNext()) {
        final frame = _frame(iterator.current);
        if (frame == null) continue;
        if (frame.isError) {
          return err<Transcript>(FailureCode.unavailable, '豆包 ASR 失败');
        }
        if (!frame.isFullResponse) continue;
        final data = _payloadJson(frame);
        final result = data?['result'];
        if (result is Map) {
          final text = result['text'];
          if (text is String && text.trim().isNotEmpty) {
            transcript = text.trim();
          }
        }
        if (frame.isLast) break;
      }
      if (transcript == null) {
        return err<Transcript>(FailureCode.unavailable, '豆包 ASR 无结果');
      }
      return Ok<Transcript>(Transcript(text: transcript));
    } finally {
      await iterator.cancel();
    }
  }

  DoubaoFrame? _frame(dynamic raw) {
    if (raw is! List<int>) return null;
    try {
      return DoubaoBinaryProtocol.decodeFrame(Uint8List.fromList(raw));
    } on FormatException {
      return null;
    }
  }

  Map<String, Object?>? _payloadJson(DoubaoFrame frame) {
    if (frame.payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(utf8.decode(frame.payload));
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }
}
