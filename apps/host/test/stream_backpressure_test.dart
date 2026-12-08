import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Future<Principal?> _authenticate(HostRequest request) async {
  final header = request.headers['authorization'];
  if (header != 'Bearer good-token') return null;
  return const Principal(accountId: 'a', deviceId: 'device-a');
}

Future<bool> _allowAll(String accountId, String conversationId) async => true;

Map<String, Object?> _messagePayload({
  required int seq,
  String text = '你好',
}) =>
    <String, Object?>{
      'conversationId': 'c1',
      'seq': seq,
      'messageId': 'm$seq',
      'senderId': 'a',
      'clientMsgId': 'cmid-$seq',
      'kind': 'text',
      'body': <String, Object?>{'text': text},
      'sentAt': DateTime.utc(2026, 12, 9).toIso8601String(),
    };

/// 传输层卡住的连接：sendText 永不完成，模拟读不动的客户端。
class _StalledSocket implements StreamSocket {
  _StalledSocket(this._inner);

  final StreamSocket _inner;
  final Completer<void> _gate = Completer<void>();
  int attempts = 0;

  @override
  Stream<Object?> get frames => _inner.frames;

  @override
  Future<void> sendText(String text) {
    attempts++;
    return _gate.future;
  }

  @override
  Future<void> close([int code = 1000, String reason = '']) =>
      _inner.close(code, reason);
}

class _Client {
  _Client._(this._socket) {
    _socket.listen(
      (Object? raw) {
        if (raw is! String) return;
        final decoded = decodeFrame(raw);
        if (decoded.isOk) frames.add(decoded.valueOrNull!);
      },
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
      onError: (Object _) {
        if (!closed.isCompleted) closed.complete();
      },
    );
  }

  static Future<_Client> connect(int port) async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:$port${Routes.stream}',
      headers: <String, String>{'authorization': 'Bearer good-token'},
    );
    return _Client._(socket);
  }

  final WebSocket _socket;
  final List<Frame> frames = <Frame>[];
  final Completer<void> closed = Completer<void>();

  void hello() => _socket.add(encodeFrame(HelloFrame(
        id: 'h1',
        at: DateTime.now().toUtc(),
        deviceId: 'device-a',
        accountId: 'a',
      )));

  Future<void> close() async => _socket.close();
}

void main() {
  late HttpServer server;
  late StreamHub hub;
  late List<String> drops;

  Future<void> start({
    int maxQueuedFrames = 256,
    int maxOutboundBytesPerWindow = 16 << 20,
    Duration outboundWindow = const Duration(minutes: 1),
    Duration accessCacheTtl = const Duration(seconds: 30),
    Clock clock = const SystemClock(),
    ConversationAccessCheck canRead = _allowAll,
    StreamSocket Function(WebSocket socket)? socketFactory,
  }) async {
    drops = <String>[];
    hub = StreamHub(
      authenticate: _authenticate,
      canRead: canRead,
      hostVersion: '9.9.9-test',
      clock: clock,
      maxQueuedFrames: maxQueuedFrames,
      maxOutboundBytesPerWindow: maxOutboundBytesPerWindow,
      outboundWindow: outboundWindow,
      accessCacheTtl: accessCacheTtl,
      socketFactory: socketFactory,
      onDrop: drops.add,
    );
    final pipeline = Pipeline(router: Router(), authenticate: _authenticate);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(serve(server, pipeline, streams: hub));
  }

  tearDown(() async {
    await hub.close();
    await server.close(force: true);
  });

  test('慢客户端：出站队列有界，超限即关闭（1008）且不无限缓冲', () async {
    _StalledSocket? stalled;
    await start(
      maxQueuedFrames: 2,
      socketFactory: (WebSocket raw) =>
          stalled = _StalledSocket(WebSocketStreamSocket(raw)),
    );
    final client = await _Client.connect(server.port);
    client.hello();
    // 等待握手被处理：ready 帧会卡在传输层，队列从空开始累积。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while ((stalled?.attempts ?? 0) == 0) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('握手未被处理');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    for (var seq = 1; seq <= 6; seq++) {
      hub.publishMessageEvent(_messagePayload(seq: seq));
    }
    await client.closed.future.timeout(const Duration(seconds: 5));
    expect(drops, contains('queue_overflow'));
    while (hub.connectionCount != 0) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('连接未被回收');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });

  test('出站字节预算：窗口内超限即关闭', () async {
    await start(
      maxOutboundBytesPerWindow: 400,
      outboundWindow: const Duration(minutes: 5),
    );
    final client = await _Client.connect(server.port);
    client.hello();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (var seq = 1; seq <= 6; seq++) {
      hub.publishMessageEvent(_messagePayload(
        seq: seq,
        text: List<String>.filled(300, '字').join(),
      ));
    }
    await client.closed.future.timeout(const Duration(seconds: 5));
    expect(drops, contains('outbound_budget'));
  });

  test('可见性判定按连接缓存，TTL 到期后重新判定', () async {
    final clock = FakeClock(DateTime.utc(2026, 12, 9));
    var calls = 0;
    await start(
      clock: clock,
      accessCacheTtl: const Duration(seconds: 30),
      canRead: (String accountId, String conversationId) async {
        calls++;
        return true;
      },
    );
    final client = await _Client.connect(server.port);
    client.hello();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    hub.publishMessageEvent(_messagePayload(seq: 1));
    hub.publishMessageEvent(_messagePayload(seq: 2));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(calls, 1);

    clock.advance(const Duration(seconds: 31));
    hub.publishMessageEvent(_messagePayload(seq: 3));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(calls, 2);
    await client.close();
  });

  test('可见性判定抛错时按不可见处理，连接不断开', () async {
    await start(
      canRead: (String accountId, String conversationId) async =>
          throw StateError('membership unavailable'),
    );
    final client = await _Client.connect(server.port);
    client.hello();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    hub.publishMessageEvent(_messagePayload(seq: 1));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(client.frames.whereType<MessageEventFrame>(), isEmpty);
    expect(client.closed.isCompleted, isFalse);
    await client.close();
  });

  test('启动后补登记 MessageEventPublisher：maybeGet 可取，重复登记抛错', () {
    final services = HostServices();
    final streamHub = StreamHub(
      authenticate: _authenticate,
      canRead: _allowAll,
      hostVersion: '9.9.9-test',
    );
    expect(services.maybeGet<MessageEventPublisher>(), isNull);
    services.provide<MessageEventPublisher>(streamHub, owner: 'stream');
    expect(services.maybeGet<MessageEventPublisher>(), same(streamHub));
    expect(
      () => services.provide<MessageEventPublisher>(streamHub, owner: 'other'),
      throwsStateError,
    );
  });
}
