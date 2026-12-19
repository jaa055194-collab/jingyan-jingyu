/// T4 PR1: media adapter outbound-boundary metering.
///
/// Every adapter reserves + claims dispatch after local validation and before
/// the first send, applies a real receipt on success, marks a sent-but-uncertain
/// outcome as pending, and never turns a budget denial into a vendor failure.
/// No real network or credentials: fake transports / loopback fake vendor only.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/models/openai_embedding_adapter.dart';
import 'package:jingyu_host/src/models/openai_vision_adapter.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:jingyu_host/src/voice/doubao_asr_adapter.dart';
import 'package:jingyu_host/src/voice/doubao_tts_adapter.dart';
import 'package:jingyu_host/src/voice/doubao_voice_config.dart';
import 'package:jingyu_host/src/voice/doubao_ws_protocol.dart';
import 'package:jingyu_host/src/voice/openai_voice_adapter.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:test/test.dart';

final class _FakeRecorder implements UsageRecorder {
  _FakeRecorder({this.reserveResult, this.claimResult});

  Result<UsageReservation>? reserveResult;
  Result<UsageReservation>? claimResult;

  final List<({UsageAttemptContext context, List<UsageBound> bounds})> reserves =
      <({UsageAttemptContext context, List<UsageBound> bounds})>[];
  final List<({String requestId, int expectedRevision})> claims =
      <({String requestId, int expectedRevision})>[];
  final List<({String requestId, UsageEvidence evidence})> receipts =
      <({String requestId, UsageEvidence evidence})>[];
  final List<({String requestId, String reason})> uncertain =
      <({String requestId, String reason})>[];
  final List<({String requestId, String reason})> noCharge =
      <({String requestId, String reason})>[];

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) async {
    reserves.add((context: context, bounds: bounds));
    return reserveResult ??
        Ok<UsageReservation>(
          UsageReservation(
            requestId: context.requestId,
            revision: 1,
            acquired: true,
            state: 'reserved',
          ),
        );
  }

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) async {
    claims.add((requestId: requestId, expectedRevision: expectedRevision));
    return claimResult ??
        Ok<UsageReservation>(
          UsageReservation(
            requestId: requestId,
            revision: 2,
            acquired: true,
            state: 'reserved',
          ),
        );
  }

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) async {
    receipts.add((requestId: requestId, evidence: evidence));
    return const Ok(null);
  }

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) async {
    uncertain.add((requestId: requestId, reason: reason));
    return const Ok(null);
  }

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) async {
    noCharge.add((requestId: requestId, reason: reason));
    return const Ok(null);
  }
}

final class _CapturedHttp {
  _CapturedHttp(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? body;
}

final class _FakeHttp {
  _FakeHttp(this.handler);
  final Future<Result<GuardedResponse>> Function(_CapturedHttp request) handler;
  final List<_CapturedHttp> calls = <_CapturedHttp>[];

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    final captured = _CapturedHttp(method, uri, headers, body);
    calls.add(captured);
    return handler(captured);
  }
}

Future<Result<GuardedResponse>> _jsonResponse(
  Object? json, {
  int status = 200,
  Map<String, List<String>> headers = const <String, List<String>>{},
}) async => Ok<GuardedResponse>(
  GuardedResponse(
    statusCode: status,
    headers: <String, List<String>>{
      'content-type': <String>['application/json'],
      ...headers,
    },
    body: utf8.encode(jsonEncode(json)),
  ),
);

Future<Result<GuardedResponse>> _bytesResponse(
  List<int> bytes, {
  int status = 200,
  Map<String, List<String>> headers = const <String, List<String>>{},
}) async => Ok<GuardedResponse>(
  GuardedResponse(statusCode: status, headers: headers, body: bytes),
);

const _jpeg = <int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46];
const _secret = 'sk-media-synthetic-secret';

Uri get _base => Uri.parse('https://vendor.example/v1');

Future<Result<VoiceVendorConfig>> _resolveVoice(String _) async =>
    Ok<VoiceVendorConfig>(
      VoiceVendorConfig(baseUrl: '$_base', apiKey: _secret),
    );

Uint8List _le16(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
]);

Uint8List _le32(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
]);

/// 16 kHz mono 16-bit WAV with [ms] of silence.
Uint8List _wav({int ms = 100, int sampleRate = 16000}) {
  final frames = sampleRate * ms ~/ 1000;
  final dataSize = frames * 2;
  final builder = BytesBuilder()
    ..add(utf8.encode('RIFF'))
    ..add(_le32(36 + dataSize))
    ..add(utf8.encode('WAVE'))
    ..add(utf8.encode('fmt '))
    ..add(_le32(16))
    ..add(_le16(1))
    ..add(_le16(1))
    ..add(_le32(sampleRate))
    ..add(_le32(sampleRate * 2))
    ..add(_le16(2))
    ..add(_le16(16))
    ..add(utf8.encode('data'))
    ..add(_le32(dataSize))
    ..add(Uint8List(dataSize));
  return builder.takeBytes();
}

UsageAttemptContext _context(String requestId, String capability) =>
    UsageAttemptContext(
      requestId: requestId,
      requestDigest: 'digest-$requestId',
      digestVersion: 't4-media-v1',
      capability: capability,
      budgetLayer: 'b2DeepChat',
      origin: capability == 'vision' ? 'call' : 'call',
      executor: 'host',
      backend: 'cloud',
      startedAtUtc: '2026-01-01T00:00:00.000Z',
      taskId: 'task-1',
      providerRef: 'provider-1',
      modelRef: 'model-1',
    );

VoiceUsagePlan _ttsPlan(
  _FakeRecorder recorder, {
  String text = '你好😀',
  String requestId = 'tts-attempt-1',
}) => VoiceUsagePlan(
  recorder: recorder,
  context: _context(requestId, 'tts'),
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

VoiceUsagePlan _asrPlan(
  _FakeRecorder recorder, {
  int? audioMs = 100,
  String requestId = 'asr-attempt-1',
}) => VoiceUsagePlan(
  recorder: recorder,
  context: _context(requestId, 'asr'),
  audioMs: audioMs,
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

MediaCallMeter _visionMeter(
  _FakeRecorder recorder, {
  String requestId = 'vision-attempt-1',
}) => MediaCallMeter(
  recorder: recorder,
  context: _context(requestId, 'vision'),
  bounds: <UsageBound>[
    UsageBound(
      itemKey: 'images',
      metric: 'images',
      unit: 'image',
      maxQuantity: BigInt.one,
      proofKind: 'provider_cap',
      proofVersion: 'vision-one-image-v1',
    ),
  ],
);

MediaCallMeter _embeddingMeter(
  _FakeRecorder recorder, {
  String requestId = 'embedding-attempt-1',
  int byteBound = 64,
}) => MediaCallMeter(
  recorder: recorder,
  context: _context(requestId, 'embedding'),
  bounds: <UsageBound>[
    UsageBound(
      itemKey: 'total_tokens',
      metric: 'tokens',
      unit: 'token',
      maxQuantity: BigInt.from(byteBound),
      proofKind: 'request_bytes',
      proofVersion: 'embedding-utf8-bytes-v1',
    ),
  ],
);

UsageMeasuredItem? _item(UsageEvidence evidence, String key) {
  for (final item in evidence.items) {
    if (item.itemKey == key) return item;
  }
  return null;
}

// ---- Doubao loopback fake vendor (no real provider, static key only) ----

Uint8List _i32(int value) {
  final data = ByteData(4)..setInt32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _u32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _serverEvent(
  int eventType, {
  String sessionId = '',
  Map<String, Object?> payload = const <String, Object?>{},
}) {
  final body = utf8.encode(jsonEncode(payload));
  final sid = utf8.encode(sessionId);
  final buffer = BytesBuilder()
    ..addByte(0x11)
    ..addByte((DoubaoMessageType.fullServerResponse << 4) | 0x4)
    ..addByte(0x10)
    ..addByte(0)
    ..add(_i32(eventType))
    ..add(_u32(sid.length))
    ..add(sid)
    ..add(_u32(body.length))
    ..add(body);
  return buffer.takeBytes();
}

Uint8List _serverAudio(List<int> audio, {String sessionId = 'session-1'}) {
  final sid = utf8.encode(sessionId);
  final buffer = BytesBuilder()
    ..addByte(0x11)
    ..addByte((DoubaoMessageType.audioOnlyServer << 4) | 0x4)
    ..addByte(0x10)
    ..addByte(0)
    ..add(_i32(DoubaoEventType.ttsResponse))
    ..add(_u32(sid.length))
    ..add(sid)
    ..add(_u32(audio.length))
    ..add(audio);
  return buffer.takeBytes();
}

Uint8List _asrResponse({
  required int flags,
  required int sequence,
  required Map<String, Object?> payload,
}) {
  final body = gzip.encode(utf8.encode(jsonEncode(payload)));
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte((DoubaoMessageType.fullServerResponse << 4) | flags)
        ..addByte(0x11)
        ..addByte(0)
        ..add(_i32(sequence))
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

Uint8List _serverError(int code, String message) {
  final body = utf8.encode(message);
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte((DoubaoMessageType.error << 4) | 0)
        ..addByte(0x10)
        ..addByte(0)
        ..add(_u32(code))
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

final class _FakeDoubaoServer {
  HttpServer? _server;
  final List<Map<String, String>> handshakes = <Map<String, String>>[];
  final List<DoubaoFrame> received = <DoubaoFrame>[];
  int connections = 0;
  bool failTtsSession = false;
  bool failAsrWithError = false;
  int ttsUsageTextWords = 4;
  bool sendTtsUsage = true;

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((request) async {
      final headers = <String, String>{};
      request.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(','),
      );
      final socket = await WebSocketTransformer.upgrade(request);
      connections++;
      handshakes.add(headers);
      final isTts = request.uri.path.contains('/tts/');
      socket.listen((data) {
        if (data is! List<int>) return;
        final frame = DoubaoBinaryProtocol.decodeFrame(
          Uint8List.fromList(data),
        );
        received.add(frame);
        if (isTts) {
          _onTtsFrame(socket, frame);
        } else {
          _onAsrFrame(socket, frame);
        }
      });
    });
  }

  void _onTtsFrame(WebSocket socket, DoubaoFrame frame) {
    switch (frame.event) {
      case DoubaoEventType.startConnection:
        socket.add(
          _serverEvent(
            DoubaoEventType.connectionStarted,
            payload: const <String, Object?>{},
          ),
        );
      case DoubaoEventType.startSession:
        socket.add(
          _serverEvent(
            failTtsSession
                ? DoubaoEventType.sessionFailed
                : DoubaoEventType.sessionStarted,
            sessionId: frame.sessionId ?? '',
            payload: const <String, Object?>{},
          ),
        );
      case DoubaoEventType.taskRequest:
        socket
          ..add(
            _serverEvent(
              DoubaoEventType.ttsSentenceStart,
              sessionId: frame.sessionId ?? '',
              payload: const <String, Object?>{},
            ),
          )
          ..add(_serverAudio(const <int>[1, 2, 3, 4], sessionId: frame.sessionId ?? ''))
          ..add(
            _serverEvent(
              DoubaoEventType.ttsSentenceEnd,
              sessionId: frame.sessionId ?? '',
              payload: const <String, Object?>{},
            ),
          )
          ..add(
            _serverEvent(
              DoubaoEventType.sessionFinished,
              sessionId: frame.sessionId ?? '',
              payload: <String, Object?>{
                if (sendTtsUsage)
                  'usage': <String, Object?>{'text_words': ttsUsageTextWords},
              },
            ),
          );
      case DoubaoEventType.finishConnection:
        socket.add(
          _serverEvent(
            DoubaoEventType.connectionFinished,
            payload: const <String, Object?>{},
          ),
        );
    }
  }

  void _onAsrFrame(WebSocket socket, DoubaoFrame frame) {
    if (!frame.isLast) return;
    if (failAsrWithError) {
      socket.add(_serverError(45000151, 'audio format invalid'));
      return;
    }
    socket
      ..add(
        _asrResponse(
          flags: DoubaoMessageFlags.positiveSequence,
          sequence: 2,
          payload: const <String, Object?>{
            'result': <String, Object?>{'text': '你好，'},
          },
        ),
      )
      ..add(
        _asrResponse(
          flags: DoubaoMessageFlags.negativeSequence,
          sequence: -3,
          payload: const <String, Object?>{
            'result': <String, Object?>{'text': '你好，世界。'},
          },
        ),
      );
  }

  String get ttsEndpoint => 'ws://127.0.0.1:${_server!.port}/api/v3/tts/bidirection';
  String get asrEndpoint =>
      'ws://127.0.0.1:${_server!.port}/api/v3/sauc/bigmodel_nostream';

  DoubaoVoiceVendorConfig get config => DoubaoVoiceVendorConfig(
    apiKey: 'local-secret-token',
    asrResourceId: 'volc.seedasr.sauc.duration',
    asrEndpoint: asrEndpoint,
    ttsResourceId: 'seed-tts-2.0',
    ttsEndpoint: ttsEndpoint,
    defaultSpeaker: 'speaker-1',
  );

  Future<void> close() async => _server?.close(force: true);
}

void main() {
  group('OpenAI-compatible TTS metering', () {
    test('success reserves with rune bound and settles real characters', () async {
      final rec = _FakeRecorder();
      final http = _FakeHttp(
        (_) => _bytesResponse(
          const <int>[0xFF, 0xFB, 0x90, 0x00],
          headers: const <String, List<String>>{
            'x-request-id': <String>['req-tts-1'],
          },
        ),
      );
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final plan = _ttsPlan(rec, text: '你好😀');
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好😀',
        params: const <String, Object?>{'response_format': 'mp3'},
        usage: plan,
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(http.calls, hasLength(1));
      expect(rec.reserves, hasLength(1));
      expect(rec.reserves.single.context.requestId, 'tts-attempt-1');
      expect(rec.reserves.single.context.capability, 'tts');
      expect(rec.reserves.single.context.executor, 'host');
      expect(rec.reserves.single.bounds.single.itemKey, 'tts_characters');
      expect(rec.reserves.single.bounds.single.maxQuantity, BigInt.from(3));
      expect(rec.claims.single.requestId, 'tts-attempt-1');
      expect(rec.claims.single.expectedRevision, 1);
      final receipt = rec.receipts.single;
      expect(receipt.requestId, 'tts-attempt-1');
      expect(receipt.evidence.finality, 'final');
      expect(receipt.evidence.eventId, 'req-tts-1');
      expect(receipt.evidence.providerRequestRef, 'req-tts-1');
      expect(_item(receipt.evidence, 'tts_characters')?.actual, BigInt.from(3));
      expect(
        _item(receipt.evidence, 'tts_characters')?.source,
        'request_fact',
      );
      expect(_item(receipt.evidence, 'tts_audio_ms'), isNull);
      expect(rec.uncertain, isEmpty);
      expect(rec.noCharge, isEmpty);
      // The secret never enters recorded usage content.
      expect(receipt.evidence.items.toString().contains(_secret), isFalse);
    });

    test('WAV output also records the parsed audio duration', () async {
      final rec = _FakeRecorder();
      final wav = _wav(ms: 100);
      final http = _FakeHttp((_) => _bytesResponse(wav));
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{'response_format': 'wav'},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value.duration.inMilliseconds, closeTo(100, 1));
      final receipt = rec.receipts.single;
      expect(_item(receipt.evidence, 'tts_characters')?.actual, BigInt.from(2));
      expect(
        _item(receipt.evidence, 'tts_audio_ms')?.actual,
        BigInt.from(100),
      );
      expect(_item(receipt.evidence, 'tts_audio_ms')?.source, 'provider_receipt');
    });

    test('budget denial sends nothing and keeps the ledger code', () async {
      final rec = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'Recorded daily or capability budget exhausted',
          {'scope': 'capability'},
        ),
      );
      final http = _FakeHttp((_) => _bytesResponse(const <int>[1, 2, 3]));
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(http.calls, isEmpty);
      expect(rec.claims, isEmpty);
      expect(rec.receipts, isEmpty);
      expect(rec.uncertain, isEmpty);
      expect(rec.noCharge, isEmpty);
    });

    test('reserve reason notMetered sends without any recording', () async {
      final rec = _FakeRecorder(
        reserveResult: Ok<UsageReservation>(
          const UsageReservation(
            requestId: 'tts-attempt-1',
            revision: 0,
            acquired: true,
            state: 'reserved',
            reason: usageNotMeteredReason,
          ),
        ),
      );
      final http = _FakeHttp((_) => _bytesResponse(const <int>[1, 2, 3]));
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(http.calls, hasLength(1));
      expect(rec.reserves, hasLength(1));
      expect(rec.claims, isEmpty);
      expect(rec.receipts, isEmpty);
      expect(rec.uncertain, isEmpty);
      expect(rec.noCharge, isEmpty);
    });

    test('a refused claim never sends and confirms no charge', () async {
      final rec = _FakeRecorder(
        claimResult: err<UsageReservation>(
          FailureCode.unavailable,
          'claim unavailable',
        ),
      );
      final http = _FakeHttp((_) => _bytesResponse(const <int>[1, 2, 3]));
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.failureOrNull?.code, FailureCode.unavailable);
      expect(http.calls, isEmpty);
      expect(rec.noCharge.single.reason, 'dispatchNotClaimed');
      expect(rec.receipts, isEmpty);
      expect(rec.uncertain, isEmpty);
    });

    test('an unacquired claim never sends and never releases the row', () async {
      final rec = _FakeRecorder(
        claimResult: Ok<UsageReservation>(
          const UsageReservation(
            requestId: 'tts-attempt-1',
            revision: 2,
            acquired: false,
            state: 'reserved',
          ),
        ),
      );
      final http = _FakeHttp((_) => _bytesResponse(const <int>[1, 2, 3]));
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.failureOrNull?.code, FailureCode.conflict);
      expect(http.calls, isEmpty);
      expect(rec.noCharge, isEmpty);
      expect(rec.receipts, isEmpty);
    });

    test('timeout after send marks uncertain, never zero or receipt', () async {
      final rec = _FakeRecorder();
      final http = _FakeHttp(
        (_) async => err<GuardedResponse>(FailureCode.unavailable, 'timeout'),
      );
      final adapter = OpenAiCompatibleTtsAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
      );
      final result = await adapter.synthesizeMetered(
        provider: 'provider-1',
        model: 'tts-model',
        voiceId: 'voice-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.isErr, isTrue);
      expect(http.calls, hasLength(1));
      expect(rec.uncertain.single.reason, 'transportFailure');
      expect(rec.receipts, isEmpty);
      expect(rec.noCharge, isEmpty);
    });

    test('empty 200 and 5xx after send are uncertain, not settled', () async {
      for (final (response, reason) in <
        (Future<Result<GuardedResponse>> Function(), String)
      >[
        (() => _bytesResponse(const <int>[]), 'providerEmptyBody'),
        (() => _bytesResponse(const <int>[1], status: 500), 'providerHttp500'),
      ]) {
        final rec = _FakeRecorder();
        final http = _FakeHttp((_) => response());
        final adapter = OpenAiCompatibleTtsAdapter(
          request: http.request,
          resolveConfig: _resolveVoice,
        );
        final result = await adapter.synthesizeMetered(
          provider: 'provider-1',
          model: 'tts-model',
          voiceId: 'voice-1',
          text: '你好',
          params: const <String, Object?>{},
          usage: _ttsPlan(rec, text: '你好'),
        );
        expect(result.isErr, isTrue);
        expect(rec.uncertain.single.reason, reason);
        expect(rec.receipts, isEmpty);
      }
    });
  });

  group('OpenAI-compatible ASR metering', () {
    test('success settles trusted decoded audio milliseconds', () async {
      final rec = _FakeRecorder();
      final wav = _wav(ms: 100);
      final http = _FakeHttp(
        (_) => _jsonResponse(
          <String, Object?>{'text': '你好，世界'},
          headers: const <String, List<String>>{
            'x-request-id': <String>['req-asr-1'],
          },
        ),
      );
      final adapter = OpenAiCompatibleAsrAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
        provider: 'provider-1',
        model: 'whisper-1',
      );
      final result = await adapter.transcribeMetered(
        audio: wav,
        usage: _asrPlan(rec, audioMs: 100),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value.text, '你好，世界');
      expect(http.calls, hasLength(1));
      expect(rec.claims, hasLength(1));
      final receipt = rec.receipts.single;
      expect(receipt.evidence.finality, 'final');
      expect(receipt.evidence.providerRequestRef, 'req-asr-1');
      expect(_item(receipt.evidence, 'audio_ms')?.actual, BigInt.from(100));
      expect(_item(receipt.evidence, 'audio_ms')?.source, 'request_fact');
      expect(rec.uncertain, isEmpty);
    });

    test('an unprovable duration is recorded unknown, never zero', () async {
      final rec = _FakeRecorder();
      final http = _FakeHttp(
        (_) => _jsonResponse(<String, Object?>{'text': 'hi'}),
      );
      final adapter = OpenAiCompatibleAsrAdapter(
        request: http.request,
        resolveConfig: _resolveVoice,
        provider: 'provider-1',
        model: 'whisper-1',
      );
      final result = await adapter.transcribeMetered(
        audio: _wav(ms: 50),
        usage: _asrPlan(rec, audioMs: null),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      final receipt = rec.receipts.single;
      final audio = _item(receipt.evidence, 'audio_ms');
      expect(audio, isNotNull);
      expect(audio!.actual, isNull);
      expect(audio.status, 'unknown');
      expect(receipt.evidence.finality, 'final');
      expect(rec.uncertain, isEmpty);
      expect(_item(receipt.evidence, 'audio_ms')?.actual, isNot(BigInt.zero));
    });

    test('budget denial sends nothing; timeout after send is uncertain', () async {
      final denied = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'capability limit',
        ),
      );
      final noSend = _FakeHttp(
        (_) => _jsonResponse(<String, Object?>{'text': 'x'}),
      );
      final adapter = OpenAiCompatibleAsrAdapter(
        request: noSend.request,
        resolveConfig: _resolveVoice,
        provider: 'provider-1',
        model: 'whisper-1',
      );
      final rejected = await adapter.transcribeMetered(
        audio: _wav(ms: 50),
        usage: _asrPlan(denied, audioMs: 50),
      );
      expect(rejected.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(noSend.calls, isEmpty);
      expect(denied.uncertain, isEmpty);

      final uncertain = _FakeRecorder();
      final timeout = _FakeHttp(
        (_) async => err<GuardedResponse>(FailureCode.unavailable, 'timeout'),
      );
      final timedOut = await OpenAiCompatibleAsrAdapter(
        request: timeout.request,
        resolveConfig: _resolveVoice,
        provider: 'provider-1',
        model: 'whisper-1',
      ).transcribeMetered(
        audio: _wav(ms: 50),
        usage: _asrPlan(uncertain, audioMs: 50),
      );
      expect(timedOut.isErr, isTrue);
      expect(uncertain.uncertain.single.reason, 'transportFailure');
      expect(uncertain.receipts, isEmpty);
    });
  });

  group('OpenAI-compatible vision metering', () {
    Map<String, Object?> chatBody({
      Map<String, Object?>? usage,
    }) => <String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'message': <String, Object?>{'content': '一张木桌。'},
        },
      ],
      'usage': ?usage,
    };

    test('success reserves only the image bound and records provider tokens', () async {
      final rec = _FakeRecorder();
      final http = _FakeHttp(
        (_) => _jsonResponse(
          chatBody(
            usage: <String, Object?>{
              'prompt_tokens': 10,
              'completion_tokens': 5,
              'total_tokens': 15,
            },
          ),
          headers: const <String, List<String>>{
            'x-request-id': <String>['req-vision-1'],
          },
        ),
      );
      final adapter = OpenAiCompatibleVisionAdapter.withRequest(http.request);
      final result = await adapter.describe(
        baseUrl: _base,
        apiKey: _secret,
        model: 'vision-model',
        imageBytes: _jpeg,
        mime: 'image/jpeg',
        usage: _visionMeter(rec),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(rec.reserves.single.bounds.map((b) => b.itemKey), <String>['images']);
      expect(rec.claims, hasLength(1));
      final receipt = rec.receipts.single;
      expect(receipt.evidence.finality, 'final');
      expect(receipt.evidence.providerRequestRef, 'req-vision-1');
      expect(_item(receipt.evidence, 'images')?.actual, BigInt.one);
      expect(_item(receipt.evidence, 'input_tokens')?.actual, BigInt.from(10));
      expect(_item(receipt.evidence, 'output_tokens')?.actual, BigInt.from(5));
      // No duplicate total when input/output are reported.
      expect(_item(receipt.evidence, 'total_tokens'), isNull);
      expect(_item(receipt.evidence, 'input_tokens')?.source, 'provider_receipt');
      expect(rec.uncertain, isEmpty);
    });

    test('total-only usage records total_tokens; absent usage records images only', () async {
      final totalRec = _FakeRecorder();
      final totalAdapter = OpenAiCompatibleVisionAdapter.withRequest(
        _FakeHttp(
          (_) => _jsonResponse(
            chatBody(
              usage: <String, Object?>{'total_tokens': 15},
            ),
          ),
        ).request,
      );
      expect(
        (await totalAdapter.describe(
          baseUrl: _base,
          apiKey: _secret,
          model: 'vision-model',
          imageBytes: _jpeg,
          mime: 'image/jpeg',
          usage: _visionMeter(totalRec, requestId: 'vision-total'),
        )).isOk,
        isTrue,
      );
      final totalReceipt = totalRec.receipts.single;
      expect(_item(totalReceipt.evidence, 'images')?.actual, BigInt.one);
      expect(_item(totalReceipt.evidence, 'total_tokens')?.actual, BigInt.from(15));
      expect(_item(totalReceipt.evidence, 'input_tokens'), isNull);
      expect(_item(totalReceipt.evidence, 'output_tokens'), isNull);
      expect(totalReceipt.evidence.finality, 'final');

      final bareRec = _FakeRecorder();
      final bareAdapter = OpenAiCompatibleVisionAdapter.withRequest(
        _FakeHttp((_) => _jsonResponse(chatBody())).request,
      );
      expect(
        (await bareAdapter.describe(
          baseUrl: _base,
          apiKey: _secret,
          model: 'vision-model',
          imageBytes: _jpeg,
          mime: 'image/jpeg',
          usage: _visionMeter(bareRec, requestId: 'vision-bare'),
        )).isOk,
        isTrue,
      );
      final bareReceipt = bareRec.receipts.single;
      expect(bareReceipt.evidence.finality, 'final');
      expect(bareReceipt.evidence.items.map((i) => i.itemKey), <String>['images']);
      expect(totalRec.uncertain, isEmpty);
      expect(bareRec.uncertain, isEmpty);
    });

    test('budget denial sends nothing; malformed/transport outcomes are uncertain', () async {
      final denied = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'capability limit',
        ),
      );
      final noSend = _FakeHttp((_) => _jsonResponse(chatBody()));
      final rejected = await OpenAiCompatibleVisionAdapter.withRequest(
        noSend.request,
      ).describe(
        baseUrl: _base,
        apiKey: _secret,
        model: 'vision-model',
        imageBytes: _jpeg,
        mime: 'image/jpeg',
        usage: _visionMeter(denied),
      );
      expect(rejected.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(noSend.calls, isEmpty);
      expect(denied.receipts, isEmpty);

      for (final (response, reason) in <
        (Future<Result<GuardedResponse>> Function(), String)
      >[
        (() => _bytesResponse(utf8.encode('not json')), 'malformedResponse'),
        (
          () async => err<GuardedResponse>(FailureCode.unavailable, 'timeout'),
          'transportFailure',
        ),
      ]) {
        final rec = _FakeRecorder();
        final adapter = OpenAiCompatibleVisionAdapter.withRequest(
          _FakeHttp((_) => response()).request,
        );
        final result = await adapter.describe(
          baseUrl: _base,
          apiKey: _secret,
          model: 'vision-model',
          imageBytes: _jpeg,
          mime: 'image/jpeg',
          usage: _visionMeter(rec),
        );
        expect(result.isErr, isTrue);
        expect(rec.uncertain.single.reason, reason);
        expect(rec.receipts, isEmpty);
        expect(rec.noCharge, isEmpty);
      }
    });
  });

  group('OpenAI-compatible embedding metering', () {
    Map<String, Object?> embeddingBody({
      Map<String, Object?>? usage,
    }) => <String, Object?>{
      'data': <Object?>[
        <String, Object?>{
          'index': 0,
          'embedding': <double>[1.0, 0.0],
        },
        <String, Object?>{
          'index': 1,
          'embedding': <double>[0.0, 1.0],
        },
      ],
      'usage': ?usage,
    };

    test('success records input count and provider input tokens', () async {
      final rec = _FakeRecorder();
      final http = _FakeHttp(
        (_) => _jsonResponse(
          embeddingBody(
            usage: <String, Object?>{'prompt_tokens': 5, 'total_tokens': 5},
          ),
          headers: const <String, List<String>>{
            'x-request-id': <String>['req-emb-1'],
          },
        ),
      );
      final adapter = OpenAiCompatibleEmbeddingAdapter.withRequest(http.request);
      final result = await adapter.embed(
        baseUrl: _base,
        apiKey: _secret,
        model: 'embed-model',
        texts: const <String>['桂花', '猫'],
        usage: _embeddingMeter(rec),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(rec.reserves.single.bounds.single.itemKey, 'total_tokens');
      expect(rec.reserves.single.bounds.single.unit, 'token');
      final receipt = rec.receipts.single;
      expect(receipt.evidence.finality, 'final');
      expect(receipt.evidence.providerRequestRef, 'req-emb-1');
      expect(_item(receipt.evidence, 'inputs')?.actual, BigInt.from(2));
      expect(_item(receipt.evidence, 'input_tokens')?.actual, BigInt.from(5));
      expect(_item(receipt.evidence, 'output_tokens'), isNull);
      expect(_item(receipt.evidence, 'total_tokens'), isNull);
      expect(rec.uncertain, isEmpty);
    });

    test('total-only usage records total_tokens; absent usage records inputs only', () async {
      final totalRec = _FakeRecorder();
      final totalAdapter = OpenAiCompatibleEmbeddingAdapter.withRequest(
        _FakeHttp(
          (_) => _jsonResponse(
            embeddingBody(
              usage: <String, Object?>{'total_tokens': 7},
            ),
          ),
        ).request,
      );
      expect(
        (await totalAdapter.embed(
          baseUrl: _base,
          apiKey: _secret,
          model: 'embed-model',
          texts: const <String>['桂花', '猫'],
          usage: _embeddingMeter(totalRec, requestId: 'emb-total'),
        )).isOk,
        isTrue,
      );
      final totalReceipt = totalRec.receipts.single;
      expect(_item(totalReceipt.evidence, 'inputs')?.actual, BigInt.from(2));
      expect(_item(totalReceipt.evidence, 'total_tokens')?.actual, BigInt.from(7));
      expect(_item(totalReceipt.evidence, 'input_tokens'), isNull);
      expect(totalReceipt.evidence.finality, 'final');

      final bareRec = _FakeRecorder();
      final bareAdapter = OpenAiCompatibleEmbeddingAdapter.withRequest(
        _FakeHttp((_) => _jsonResponse(embeddingBody())).request,
      );
      expect(
        (await bareAdapter.embed(
          baseUrl: _base,
          apiKey: _secret,
          model: 'embed-model',
          texts: const <String>['桂花', '猫'],
          usage: _embeddingMeter(bareRec, requestId: 'emb-bare'),
        )).isOk,
        isTrue,
      );
      final bareReceipt = bareRec.receipts.single;
      expect(bareReceipt.evidence.items.map((i) => i.itemKey), <String>['inputs']);
      expect(bareReceipt.evidence.finality, 'final');
    });

    test('budget denial sends nothing; timeout after send is uncertain', () async {
      final denied = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'capability limit',
        ),
      );
      final noSend = _FakeHttp((_) => _jsonResponse(embeddingBody()));
      final rejected = await OpenAiCompatibleEmbeddingAdapter.withRequest(
        noSend.request,
      ).embed(
        baseUrl: _base,
        apiKey: _secret,
        model: 'embed-model',
        texts: const <String>['桂花', '猫'],
        usage: _embeddingMeter(denied),
      );
      expect(rejected.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(noSend.calls, isEmpty);
      expect(denied.receipts, isEmpty);

      final rec = _FakeRecorder();
      final timedOut = await OpenAiCompatibleEmbeddingAdapter.withRequest(
        _FakeHttp(
          (_) async => err<GuardedResponse>(FailureCode.unavailable, 'timeout'),
        ).request,
      ).embed(
        baseUrl: _base,
        apiKey: _secret,
        model: 'embed-model',
        texts: const <String>['桂花', '猫'],
        usage: _embeddingMeter(rec),
      );
      expect(timedOut.isErr, isTrue);
      expect(rec.uncertain.single.reason, 'transportFailure');
      expect(rec.receipts, isEmpty);
    });
  });

  group('Doubao WebSocket TTS metering', () {
    late _FakeDoubaoServer server;

    setUp(() async {
      server = _FakeDoubaoServer();
      await server.start();
    });
    tearDown(() => server.close());

    test('success settles characters and provider text_words', () async {
      final rec = _FakeRecorder();
      server.ttsUsageTextWords = 5;
      final adapter = DoubaoWebSocketTtsAdapter(config: server.config);
      final result = await adapter.synthesizeMetered(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        text: '你好世界',
        params: const <String, Object?>{'format': 'mp3'},
        usage: _ttsPlan(rec, text: '你好世界'),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(server.connections, 1);
      expect(rec.claims, hasLength(1));
      final receipt = rec.receipts.single;
      expect(receipt.evidence.finality, 'final');
      expect(
        _item(receipt.evidence, 'tts_characters')?.actual,
        BigInt.from(4),
      );
      expect(
        _item(receipt.evidence, 'tts_characters')?.source,
        'request_fact',
      );
      final providerItem = _item(receipt.evidence, 'tts_provider_text_words');
      expect(providerItem?.actual, BigInt.from(5));
      expect(providerItem?.source, 'provider_receipt');
      // The captured Doubao session id is kept as the provider reference.
      expect(receipt.evidence.providerRequestRef, isNotNull);
      expect(receipt.evidence.providerRequestRef, isNotEmpty);
      expect(rec.uncertain, isEmpty);
    });

    test('matching provider text_words upgrades the character source', () async {
      final rec = _FakeRecorder();
      server.ttsUsageTextWords = 4;
      final adapter = DoubaoWebSocketTtsAdapter(config: server.config);
      final result = await adapter.synthesizeMetered(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        text: '你好世界',
        params: const <String, Object?>{'format': 'mp3'},
        usage: _ttsPlan(rec, text: '你好世界'),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      final receipt = rec.receipts.single;
      expect(
        _item(receipt.evidence, 'tts_characters')?.source,
        'provider_receipt',
      );
      expect(_item(receipt.evidence, 'tts_provider_text_words'), isNull);
    });

    test('budget denial connects to nobody', () async {
      final rec = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'capability limit',
        ),
      );
      final adapter = DoubaoWebSocketTtsAdapter(config: server.config);
      final result = await adapter.synthesizeMetered(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(server.connections, 0);
      expect(rec.claims, isEmpty);
      expect(rec.receipts, isEmpty);
    });

    test('session failure after send marks uncertain', () async {
      final rec = _FakeRecorder();
      server.failTtsSession = true;
      final adapter = DoubaoWebSocketTtsAdapter(config: server.config);
      final result = await adapter.synthesizeMetered(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        text: '你好',
        params: const <String, Object?>{},
        usage: _ttsPlan(rec, text: '你好'),
      );

      expect(result.isErr, isTrue);
      expect(server.connections, 1);
      expect(rec.uncertain.single.reason, 'providerFailure');
      expect(rec.receipts, isEmpty);
      expect(rec.noCharge, isEmpty);
    });
  });

  group('Doubao WebSocket ASR metering', () {
    late _FakeDoubaoServer server;

    setUp(() async {
      server = _FakeDoubaoServer();
      await server.start();
    });
    tearDown(() => server.close());

    test('success settles decoded WAV ms and keeps the request id', () async {
      final rec = _FakeRecorder();
      final adapter = DoubaoWebSocketAsrAdapter(config: server.config);
      final result = await adapter.transcribeMetered(
        audio: _wav(ms: 100),
        usage: _asrPlan(rec, audioMs: 100),
      );

      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value.text, '你好，世界。');
      expect(server.connections, 1);
      final receipt = rec.receipts.single;
      expect(receipt.evidence.finality, 'final');
      final audio = _item(receipt.evidence, 'audio_ms');
      expect(audio?.actual, BigInt.from(100));
      expect(audio?.source, 'request_fact');
      final requestHeader = server.handshakes.single['x-api-request-id'];
      expect(requestHeader, isNotNull);
      expect(receipt.evidence.providerRequestRef, requestHeader);
      expect(receipt.evidence.eventId, requestHeader);
      expect(rec.uncertain, isEmpty);
    });

    test('budget denial connects to nobody', () async {
      final rec = _FakeRecorder(
        reserveResult: err<UsageReservation>(
          FailureCode.budgetExhausted,
          'capability limit',
        ),
      );
      final adapter = DoubaoWebSocketAsrAdapter(config: server.config);
      final result = await adapter.transcribeMetered(
        audio: _wav(ms: 100),
        usage: _asrPlan(rec, audioMs: 100),
      );

      expect(result.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(server.connections, 0);
      expect(rec.claims, isEmpty);
      expect(rec.receipts, isEmpty);
    });

    test('provider error frame after send marks uncertain', () async {
      final rec = _FakeRecorder();
      server.failAsrWithError = true;
      final adapter = DoubaoWebSocketAsrAdapter(config: server.config);
      final result = await adapter.transcribeMetered(
        audio: _wav(ms: 100),
        usage: _asrPlan(rec, audioMs: 100),
      );

      expect(result.isErr, isTrue);
      expect(server.connections, 1);
      expect(rec.uncertain.single.reason, 'providerFailure');
      expect(rec.receipts, isEmpty);
    });
  });
}
