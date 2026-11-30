import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 本地假宿主：接受 WebSocket 升级，其余请求按 401 回复。
class _FakeHostServer {
  _FakeHostServer._(this.server);

  final HttpServer server;
  final List<WebSocket> _peers = <WebSocket>[];
  final List<Object?> received = <Object?>[];
  final List<Completer<WebSocket>> _connectionWaiters = <Completer<WebSocket>>[];
  final List<WebSocket> _availableConnections = <WebSocket>[];
  final List<Completer<void>> _frameWaiters = <Completer<void>>[];
  Uri? requestUri;
  String? authorization;

  static Future<_FakeHostServer> start() async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _FakeHostServer._(http);
    http.listen(host._handle);
    return host;
  }

  Uri get baseUri => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> _handle(HttpRequest request) async {
    requestUri = request.uri;
    authorization = request.headers.value(HttpHeaders.authorizationHeader);
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.unauthorized;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    _peers.add(socket);
    socket.listen((frame) {
      received.add(frame);
      for (final waiter in List<Completer<void>>.of(_frameWaiters)) {
        if (waiter.isCompleted) continue;
        waiter.complete();
      }
    });
    if (_connectionWaiters.isNotEmpty) {
      _connectionWaiters.removeAt(0).complete(socket);
    } else {
      _availableConnections.add(socket);
    }
  }

  /// 取下一条（尚未认领的）连接；超时即失败。
  Future<WebSocket> connection() async {
    if (_availableConnections.isNotEmpty) {
      return _availableConnections.removeAt(0);
    }
    final completer = Completer<WebSocket>();
    _connectionWaiters.add(completer);
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw StateError('等待 WebSocket 连接超时'),
    );
  }

  /// 等到至少收到 [count] 个帧。
  Future<void> waitForFrames(int count) async {
    while (received.length < count) {
      final completer = Completer<void>();
      _frameWaiters.add(completer);
      await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('等待宿主帧超时'),
      );
    }
  }

  Future<void> close() async {
    for (final peer in _peers) {
      try {
        await peer.close();
      } catch (_) {
        // 已关闭。
      }
    }
    await server.close(force: true);
  }
}

/// 不升级、固定回复一串 HTTP 状态码的假宿主（握手失败分类用）。
Future<HttpServer> _statusOnlyServer(int status) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    await request.drain<void>();
    request.response.statusCode = status;
    request.response.write('{"error":"unauthenticated"}');
    await request.response.close();
  });
  return server;
}

/// 单订阅事件流的有序读取器。
class _EventQueue {
  _EventQueue(Stream<VoiceCallStreamEvent> stream) {
    _subscription = stream.listen((event) {
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(event);
      } else {
        _pending.add(event);
      }
    });
  }

  late final StreamSubscription<VoiceCallStreamEvent> _subscription;
  final List<VoiceCallStreamEvent> _pending = <VoiceCallStreamEvent>[];
  final List<Completer<VoiceCallStreamEvent>> _waiting =
      <Completer<VoiceCallStreamEvent>>[];

  Future<VoiceCallStreamEvent> next() {
    if (_pending.isNotEmpty) {
      return Future<VoiceCallStreamEvent>.value(_pending.removeAt(0));
    }
    final completer = Completer<VoiceCallStreamEvent>();
    _waiting.add(completer);
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => throw StateError('等待会话事件超时'),
    );
  }

  Future<void> cancel() => _subscription.cancel();
}

Uint8List _wavBytes([int samples = 32]) {
  final bytes = Uint8List(44 + samples * 2);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVE'.codeUnits);
  bytes.setAll(12, 'fmt '.codeUnits);
  bytes[20] = 1;
  bytes[22] = 1;
  bytes[24] = 0x80;
  bytes[25] = 0x3E; // 16000
  bytes[28] = 0x80;
  bytes[29] = 0x3E;
  bytes[32] = 2;
  bytes[34] = 16;
  bytes.setAll(36, 'data'.codeUnits);
  final dataSize = samples * 2;
  bytes[40] = dataSize & 0xFF;
  bytes[41] = (dataSize >> 8) & 0xFF;
  return bytes;
}

Uint8List _jpegBytes([int length = 64]) {
  final bytes = Uint8List(length);
  bytes[0] = 0xFF;
  bytes[1] = 0xD8;
  bytes[2] = 0xFF;
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VoiceCallStream', () {
    late _FakeHostServer server;
    final streams = <VoiceCallStream>[];
    final queues = <_EventQueue>[];

    setUp(() async {
      server = await _FakeHostServer.start();
      streams.clear();
      queues.clear();
    });

    tearDown(() async {
      for (final queue in queues) {
        await queue.cancel();
      }
      for (final stream in streams) {
        try {
          await stream.close(1000, 'test cleanup');
        } catch (_) {
          // 已关闭。
        }
      }
      await server.close();
    });

    VoiceCallStream newStream({
      String callId = 'call-1',
      String token = 'token-1',
      Duration connectTimeout = const Duration(seconds: 10),
      VoiceCallWebSocketConnector? connector,
    }) {
      final stream = VoiceCallStream(
        baseUri: server.baseUri,
        token: token,
        callId: callId,
        connectTimeout: connectTimeout,
        connector: connector,
      );
      streams.add(stream);
      return stream;
    }

    _EventQueue listen(VoiceCallStream stream) {
      final queue = _EventQueue(stream.events);
      queues.add(queue);
      return queue;
    }

    test('connects with bearer to the call stream and parses ready', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      expect(
        server.requestUri!.path,
        Routes.voiceCallStream.replaceAll('{callId}', 'call-1'),
      );
      expect(stream.endpointUri.scheme, 'ws');
      expect(server.authorization, 'Bearer token-1');

      socket.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.ready,
          payload: {
            'callId': 'call-1',
            'conversationId': 'conv-1',
            'aiId': 'ai-1',
            'state': 'ringing',
            'voice': {'provider': 'doubao', 'revision': 7},
          },
        ),
      );
      final event = await queue.next();
      expect(event, isA<VoiceCallReadyEvent>());
      final ready = event as VoiceCallReadyEvent;
      expect(ready.callId, 'call-1');
      expect(ready.conversationId, 'conv-1');
      expect(ready.state, 'ringing');
      expect(ready.provider, 'doubao');
      expect(ready.revision, '7');
    });

    test('pairs speech control frame with its audio bytes', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      final audio = Uint8List.fromList(List<int>.generate(64, (i) => i));
      socket.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.speech,
          payload: {
            'seq': 3,
            'mime': 'audio/mpeg',
            'durationMs': 900,
            'text': '你好呀',
            'mouth': [0.2, 0.8, 0.4],
          },
        ),
      );
      socket.add(audio);
      final event = await queue.next();
      expect(event, isA<VoiceCallSpeechEvent>());
      final speech = event as VoiceCallSpeechEvent;
      expect(speech.seq, 3);
      expect(speech.mime, 'audio/mpeg');
      expect(speech.durationMs, 900);
      expect(speech.text, '你好呀');
      expect(speech.mouth, [0.2, 0.8, 0.4]);
      expect(speech.bytes, audio);
    });

    test('parses the remaining control frames strictly', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();

      final frames = <(String, Map<String, Object?>)>[
        (VoiceHostFrameType.state, {'state': 'active'}),
        (
          VoiceHostFrameType.transcript,
          {'role': 'user', 'text': '我说的话', 'seq': 1, 'final': true},
        ),
        (
          VoiceHostFrameType.interrupted,
          {'seq': 2, 'marker': '中途被打断'},
        ),
        (
          VoiceHostFrameType.vision,
          {
            'enabled': true,
            'summary': '桌面上有一杯水',
            'evidence': 'visual_unverified',
          },
        ),
        (
          VoiceHostFrameType.summary,
          {
            'messageId': 'msg-1',
            'durationMs': 65000,
            'topic': '桌面',
            'visionEvidence': 'visual_unverified',
            'voiceRevision': 2,
          },
        ),
        (VoiceHostFrameType.error, {'code': 'unavailable'}),
        (VoiceHostFrameType.pong, <String, Object?>{}),
      ];
      for (final frame in frames) {
        socket.add(
          encodeVoiceControlFrame(type: frame.$1, payload: frame.$2),
        );
      }

      final state = await queue.next();
      expect(state, isA<VoiceCallStateEvent>());
      expect((state as VoiceCallStateEvent).state, 'active');
      final transcript = await queue.next();
      expect(transcript, isA<VoiceCallTranscriptEvent>());
      expect(
        (transcript as VoiceCallTranscriptEvent).role,
        VoiceCallTranscriptRole.user,
      );
      expect(transcript.text, '我说的话');
      final interrupted = await queue.next();
      expect(interrupted, isA<VoiceCallInterruptedEvent>());
      expect((interrupted as VoiceCallInterruptedEvent).marker, '中途被打断');
      final vision = await queue.next();
      expect(vision, isA<VoiceCallVisionEvent>());
      expect((vision as VoiceCallVisionEvent).evidence, 'visual_unverified');
      final summary = await queue.next();
      expect(summary, isA<VoiceCallSummaryEvent>());
      final card = summary as VoiceCallSummaryEvent;
      expect(card.messageId, 'msg-1');
      expect(card.durationMs, 65000);
      expect(card.voiceRevision, '2');
      final error = await queue.next();
      expect(error, isA<VoiceCallErrorEvent>());
      expect((error as VoiceCallErrorEvent).code, 'unavailable');
      expect(await queue.next(), isA<VoiceCallPongEvent>());
    });

    test('sends utterance and vision with exact pairing payloads', () async {
      final stream = newStream();
      expect(await stream.connect(), isNull);
      await server.connection();

      final wav = _wavBytes();
      await stream.sendUtterance(wav);
      await stream.sendVision(_jpegBytes(), longEdge: 1280);
      await stream.sendVisionDisabled();
      await server.waitForFrames(5);

      final frames = server.received;
      final utterance = decodeVoiceControlFrame(
        frames[0],
        allowedTypes: VoiceClientFrameType.all,
      );
      expect(utterance.isOk, isTrue);
      expect(utterance.value.type, VoiceClientFrameType.callUtterance);
      expect(utterance.value.payload['mime'], 'audio/wav');
      expect(utterance.value.payload['size'], wav.length);
      expect(frames[1], wav);
      final vision = decodeVoiceControlFrame(
        frames[2],
        allowedTypes: VoiceClientFrameType.all,
      );
      expect(vision.value.type, VoiceClientFrameType.callVision);
      expect(vision.value.payload['longEdge'], 1280);
      expect(frames[3], _jpegBytes());
      // 关闭视觉：无数据体的 call.vision 控制帧。
      final disabled = decodeVoiceControlFrame(
        frames[4],
        allowedTypes: VoiceClientFrameType.all,
      );
      expect(disabled.value.type, VoiceClientFrameType.callVision);
      expect(disabled.value.payload, {'enabled': false});
    });

    test('summary accepts an empty topic and numeric revision', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      socket.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.summary,
          payload: {
            'messageId': 'msg-1',
            'durationMs': 0,
            'topic': '',
            'visionEvidence': 'unavailable',
            'voiceRevision': 0,
          },
        ),
      );
      final event = await queue.next();
      expect(event, isA<VoiceCallSummaryEvent>());
      final summary = event as VoiceCallSummaryEvent;
      expect(summary.topic, '');
      expect(summary.visionEvidence, 'unavailable');
      expect(summary.voiceRevision, '0');
    });

    test('rejects bad local payloads before sending', () async {
      final stream = newStream();
      expect(await stream.connect(), isNull);
      await server.connection();
      expect(
        () => stream.sendControl('call.not.a.type', const {}),
        throwsArgumentError,
      );
      expect(
        () => stream.sendUtterance(Uint8List.fromList([1, 2, 3])),
        throwsArgumentError,
      );
      expect(
        () => stream.sendVision(
          _jpegBytes(),
          mime: 'image/png',
          longEdge: 1280,
        ),
        throwsArgumentError,
      );
      expect(
        () => stream.sendVision(_jpegBytes(), longEdge: 1281),
        throwsArgumentError,
      );
    });

    test('oversize control frames close 1008 and report protocol error', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      socket.add('x' * (maxVoiceControlFrameBytes + 1));
      final closed = await queue.next();
      expect(closed, isA<VoiceCallStreamClosedEvent>());
      final event = closed as VoiceCallStreamClosedEvent;
      expect(event.protocolError, isTrue);
      expect(event.code, 1008);
      expect(stream.status, VoiceCallStreamStatus.failed);
    });

    test('declared binary size mismatch closes 1008', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      socket.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.speech,
          payload: {
            'seq': 1,
            'mime': 'audio/mpeg',
            'durationMs': 10,
            'text': '嗨',
            'size': 99,
          },
        ),
      );
      socket.add(Uint8List.fromList([1, 2, 3, 4]));
      final closed = await queue.next();
      expect(closed, isA<VoiceCallStreamClosedEvent>());
      expect((closed as VoiceCallStreamClosedEvent).protocolError, isTrue);
    });

    test('unexpected binary and oversize binary are protocol errors', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      socket.add(Uint8List.fromList([1, 2, 3]));
      final closed = await queue.next();
      expect((closed as VoiceCallStreamClosedEvent).protocolError, isTrue);
      await stream.close(1000, 'after first');
      await queue.cancel();

      final second = newStream();
      final secondQueue = listen(second);
      expect(await second.connect(), isNull);
      final secondSocket = await server.connection();
      secondSocket.add(
        encodeVoiceControlFrame(
          type: VoiceHostFrameType.speech,
          payload: {
            'seq': 1,
            'mime': 'audio/mpeg',
            'durationMs': 10,
            'text': '嗨',
          },
        ),
      );
      secondSocket.add(Uint8List(maxVoiceUtteranceBytes + 1));
      final secondClosed = await secondQueue.next();
      expect(
        (secondClosed as VoiceCallStreamClosedEvent).protocolError,
        isTrue,
      );
    });

    test('peer close maps to a closed event without reconnecting', () async {
      final stream = newStream();
      final queue = listen(stream);
      expect(await stream.connect(), isNull);
      final socket = await server.connection();
      await socket.close(1000, 'bye');
      final closed = await queue.next();
      expect(closed, isA<VoiceCallStreamClosedEvent>());
      final event = closed as VoiceCallStreamClosedEvent;
      expect(event.byPeer, isTrue);
      expect(event.protocolError, isFalse);
      expect(stream.isConnected, isFalse);
      // 不自动重连：状态保持 closed，事件流随后结束。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(stream.status, VoiceCallStreamStatus.closed);
    });

    test('handshake rejection is an honest unavailable failure', () async {
      final rejected = await _statusOnlyServer(HttpStatus.unauthorized);
      final stream = VoiceCallStream(
        baseUri: Uri.parse('http://127.0.0.1:${rejected.port}'),
        token: 'stale',
        callId: 'call-1',
      );
      addTearDown(() => rejected.close(force: true));
      final failure = await stream.connect();
      expect(failure, isNotNull);
      expect(failure!.kind, VoiceCallStreamFailureKind.unavailable);
      expect(failure.message, contains('不会自动重试'));
      expect(stream.status, VoiceCallStreamStatus.failed);
    });

    test('connect timeout closes without leaking a socket', () async {
      final stream = newStream(
        connectTimeout: const Duration(milliseconds: 100),
        connector: (uri, headers) => Completer<WebSocket>().future,
      );
      final failure = await stream.connect();
      expect(failure, isNotNull);
      expect(failure!.kind, VoiceCallStreamFailureKind.unavailable);
      expect(failure.message, contains('超时'));
    });

    test('sending before connect fails honestly', () async {
      final stream = newStream();
      await expectLater(stream.sendAnswer(), throwsStateError);
    });
  });
}
