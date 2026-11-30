import 'dart:async';
import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/voice/voice_stream.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// 一个最小可用的实时会话处理器：记录收到的帧并回显一条文本。
class _EchoHandler implements VoiceSessionHandler {
  final List<Object?> received = <Object?>[];
  final Completer<void> done = Completer<void>();

  @override
  String get routePattern => Routes.voiceCallStream;

  @override
  Future<bool> authorize({
    required Principal principal,
    required Map<String, String> pathParams,
  }) async => principal.accountId == 'owner' && pathParams['callId'] == 'c1';

  @override
  Future<void> handleSession({
    required VoiceSocket socket,
    required Principal principal,
    required Map<String, String> pathParams,
  }) async {
    await socket.sendText(
      encodeVoiceControlFrame(
        type: VoiceHostFrameType.ready,
        payload: {'callId': pathParams['callId']},
      ),
    );
    await for (final frame in socket.frames) {
      received.add(frame);
      if (frame is String) {
        await socket.sendText('echo:$frame');
      } else if (frame is List<int>) {
        await socket.sendBytes(frame);
      }
      if (received.length >= 2 && !done.isCompleted) done.complete();
    }
  }
}

Future<Principal?> _authenticate(HostRequest request) async {
  final header = request.headers['authorization'];
  if (header != 'Bearer good-token') return null;
  return const Principal(accountId: 'owner', deviceId: 'device-1');
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late HttpServer server;
  late _EchoHandler handler;
  late VoiceStreamServer streams;

  setUp(() async {
    handler = _EchoHandler();
    final hub = VoiceSessionHub()..register(handler);
    streams = VoiceStreamServer(hub: hub, authenticate: _authenticate);
    final router = Router();
    final pipeline = Pipeline(
      router: router,
      authenticate: _authenticate,
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(serve(server, pipeline, voiceStreams: streams));
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('带合法 Bearer 的连接被升级，文本与二进制帧双向可用', () async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}${Routes.voiceCallStream.replaceAll('{callId}', 'c1')}',
      headers: {'authorization': 'Bearer good-token'},
    );
    final messages = <Object?>[];
    final ready = Completer<void>();
    socket.listen((frame) {
      messages.add(frame);
      final value = messages.first;
      if (value is String && value.contains('"type":"ready"') && !ready.isCompleted) {
        ready.complete();
      }
    });
    await ready.future.timeout(const Duration(seconds: 5));
    socket.add('hello');
    socket.add([1, 2, 3, 4]);
    await handler.done.future.timeout(const Duration(seconds: 5));
    // 帧已在服务端排队，但客户端可能还没收到；给网络一点时间再断言。
    await _waitFor(
      () => messages.whereType<String>().any((m) => m == 'echo:hello') &&
          messages.whereType<List<int>>().isNotEmpty,
    );
    expect(
      messages.whereType<String>().any((m) => m == 'echo:hello'),
      isTrue,
    );
    expect(messages.whereType<List<int>>().single, [1, 2, 3, 4]);
    await socket.close();
  });

  test('缺少 Bearer 的连接返回 401，不升级', () async {
    await expectLater(
      WebSocket.connect(
        'ws://127.0.0.1:${server.port}${Routes.voiceCallStream.replaceAll('{callId}', 'c1')}',
      ),
      throwsA(isA<WebSocketException>()),
    );
  });

  test('无权访问的 callId 统一 404，不泄露存在性', () async {
    await expectLater(
      WebSocket.connect(
        'ws://127.0.0.1:${server.port}${Routes.voiceCallStream.replaceAll('{callId}', 'private')}',
        headers: {'authorization': 'Bearer good-token'},
      ),
      throwsA(isA<WebSocketException>()),
    );
  });

  test('非语音路径的 upgrade 按普通 HTTP 404 处理', () async {
    await expectLater(
      WebSocket.connect(
        'ws://127.0.0.1:${server.port}/api/v1/unknown',
        headers: {'authorization': 'Bearer good-token'},
      ),
      throwsA(isA<WebSocketException>()),
    );
  });

  test('hub 路由表只包含已注册的语音路径', () {
    expect(streams.hub.matches('GET', Routes.voiceCallStream.replaceAll('{callId}', 'c1')), isTrue);
    expect(streams.hub.matches('POST', Routes.voiceCallStream.replaceAll('{callId}', 'c1')), isFalse);
    expect(streams.hub.matches('GET', '/api/v1/other'), isFalse);
  });
}
