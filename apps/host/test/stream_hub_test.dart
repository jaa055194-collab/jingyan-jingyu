import 'dart:async';
import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// 两条账号的固定 Bearer：a 可见 private-a 与 shared，b 只可见 shared。
Future<Principal?> _authenticate(HostRequest request) async {
  final header = request.headers['authorization'];
  if (header == null || !header.startsWith('Bearer ')) return null;
  switch (header.substring(7).trim()) {
    case 'token-a':
      return const Principal(accountId: 'a', deviceId: 'device-a');
    case 'token-b':
      return const Principal(accountId: 'b', deviceId: 'device-b');
    default:
      return null;
  }
}

Future<bool> _canRead(String accountId, String conversationId) async =>
    conversationId == 'shared' || accountId == 'a';

Map<String, Object?> _messagePayload({
  required String conversationId,
  required int seq,
  String messageId = 'm1',
  String senderId = 'a',
  String text = '你好',
}) =>
    <String, Object?>{
      'conversationId': conversationId,
      'seq': seq,
      'messageId': messageId,
      'senderId': senderId,
      'clientMsgId': 'cmid-$seq',
      'kind': 'text',
      'body': <String, Object?>{'text': text},
      'sentAt': DateTime.utc(2026, 12, 9, 1, 2, 3).toIso8601String(),
    };

/// 已升级的测试客户端：缓存收到的帧，按类型取用。
class _TestClient {
  _TestClient._(this._socket) {
    _subscription = _socket.listen(
      (Object? raw) {
        rawFrames.add(raw);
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

  static Future<_TestClient> connect(int port, {String? token}) async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:$port${Routes.stream}',
      headers: token == null
          ? null
          : <String, String>{'authorization': 'Bearer $token'},
    );
    return _TestClient._(socket);
  }

  final WebSocket _socket;
  late final StreamSubscription<Object?> _subscription;
  final List<Frame> frames = <Frame>[];
  final List<Object?> rawFrames = <Object?>[];
  final Completer<void> closed = Completer<void>();

  void send(Frame frame) => _socket.add(encodeFrame(frame));

  void sendRaw(Object data) => _socket.add(data);

  void hello({required String id, String accountId = 'a', String deviceId = 'device-a'}) =>
      send(HelloFrame(
        id: id,
        at: DateTime.now().toUtc(),
        deviceId: deviceId,
        accountId: accountId,
        lastSeq: const <String, int>{'shared': 3},
      ));

  Future<T> next<T extends Frame>([
    Duration timeout = const Duration(seconds: 5),
  ]) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final index = frames.indexWhere((frame) => frame is T);
      if (index >= 0) return frames.removeAt(index) as T;
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('没有收到 $T 帧；已收到：$frames');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> close() async {
    await _subscription.cancel();
    await _socket.close();
  }
}

void main() {
  late HttpServer server;
  late StreamHub hub;
  late List<String> drops;

  Future<void> start({
    int maxConnections = 64,
    int maxConnectionsPerAccount = 16,
    int maxInboundFrameChars = 64 * 1024,
    Duration helloTimeout = const Duration(seconds: 15),
    Duration heartbeatInterval = const Duration(seconds: 30),
    Duration idleTimeout = const Duration(seconds: 120),
  }) async {
    drops = <String>[];
    hub = StreamHub(
      authenticate: _authenticate,
      canRead: _canRead,
      hostVersion: '9.9.9-test',
      maxConnections: maxConnections,
      maxConnectionsPerAccount: maxConnectionsPerAccount,
      maxInboundFrameChars: maxInboundFrameChars,
      helloTimeout: helloTimeout,
      heartbeatInterval: heartbeatInterval,
      idleTimeout: idleTimeout,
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

  group('升级与认证', () {
    test('缺少 Bearer 的连接返回 401，不升级', () async {
      await start();
      await expectLater(
        WebSocket.connect('ws://127.0.0.1:${server.port}${Routes.stream}'),
        throwsA(isA<WebSocketException>()),
      );
    });

    test('非法 Bearer 的连接返回 401，不升级', () async {
      await start();
      await expectLater(
        _TestClient.connect(server.port, token: 'nope'),
        throwsA(isA<WebSocketException>()),
      );
    });

    test('非流路径的 upgrade 不被事件流接管', () async {
      await start();
      await expectLater(
        WebSocket.connect(
          'ws://127.0.0.1:${server.port}/api/v1/unknown',
          headers: <String, String>{'authorization': 'Bearer token-a'},
        ),
        throwsA(isA<WebSocketException>()),
      );
    });

    test('连接上限：超出后 503，不升级', () async {
      await start(maxConnections: 1);
      final first = await _TestClient.connect(server.port, token: 'token-a');
      first.hello(id: 'h1');
      await first.next<ReadyFrame>();
      await expectLater(
        _TestClient.connect(server.port, token: 'token-b'),
        throwsA(isA<WebSocketException>()),
      );
      await first.close();
    });

    test('单账号连接上限：同账号第二条被拒', () async {
      await start(maxConnectionsPerAccount: 1);
      final first = await _TestClient.connect(server.port, token: 'token-a');
      first.hello(id: 'h1');
      await first.next<ReadyFrame>();
      await expectLater(
        _TestClient.connect(server.port, token: 'token-a'),
        throwsA(isA<WebSocketException>()),
      );
      await first.close();
    });
  });

  group('握手与心跳', () {
    test('hello → ready（回显 hello 的 id，带 serverTime 与 hostVersion）', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'hello-1');
      final ready = await client.next<ReadyFrame>();
      expect(ready.id, 'hello-1');
      expect(ready.hostVersion, '9.9.9-test');
      expect(ready.serverTime.isUtc, isTrue);
      await client.close();
    });

    test('hello 的 accountId 与认证账号不符：forbidden 错误帧后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'hello-x', accountId: 'b');
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'forbidden');
      expect(error.requestId, 'hello-x');
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(client.frames.whereType<ReadyFrame>(), isEmpty);
    });

    test('ping → pong（回显 id）', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      client.send(PingFrame(id: 'ping-7', at: DateTime.now().toUtc()));
      final pong = await client.next<PongFrame>();
      expect(pong.id, 'ping-7');
      await client.close();
    });

    test('宿主心跳：空闲连接收到 ping，客户端回 pong 后保持连接', () async {
      await start(heartbeatInterval: const Duration(milliseconds: 120));
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      final ping = await client.next<PingFrame>();
      client.send(PongFrame(id: ping.id, at: DateTime.now().toUtc()));
      // 再等一个心跳周期：连接仍在，且没有错误帧。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(client.closed.isCompleted, isFalse);
      expect(client.frames.whereType<ErrorFrame>(), isEmpty);
      await client.close();
    });

    test('未握手先发其它帧：invalid_argument 错误帧后关闭（只回一帧）', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.send(PingFrame(id: 'early', at: DateTime.now().toUtc()));
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      expect(error.requestId, 'early');
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(client.frames.whereType<ErrorFrame>(), isEmpty);
    });

    test('握手超时：未发 hello 的连接被关闭', () async {
      await start(helloTimeout: const Duration(milliseconds: 150));
      final client = await _TestClient.connect(server.port, token: 'token-a');
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(client.frames.whereType<ReadyFrame>(), isEmpty);
    });

    test('重复 hello：invalid_argument 错误帧后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      client.hello(id: 'h2');
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      expect(error.requestId, 'h2');
      await client.closed.future.timeout(const Duration(seconds: 5));
    });
  });

  group('坏帧', () {
    test('非法 JSON：一帧 invalid_argument 后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.sendRaw('{not json');
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(client.frames.whereType<ErrorFrame>(), isEmpty);
    });

    test('未知帧类型：一帧 invalid_argument（带出错帧 id）后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.sendRaw('{"v":1,"type":"nope","id":"bad-1","at":"2026-12-09T00:00:00Z","payload":{}}');
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      expect(error.requestId, 'bad-1');
      await client.closed.future.timeout(const Duration(seconds: 5));
    });

    test('二进制帧：一帧 invalid_argument 后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.sendRaw(<int>[1, 2, 3, 4]);
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      await client.closed.future.timeout(const Duration(seconds: 5));
    });

    test('超长帧：一帧 invalid_argument 后关闭', () async {
      await start(maxInboundFrameChars: 32);
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.sendRaw(List<String>.filled(200, 'x').join());
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(drops, contains('oversized_frame'));
    });

    test('本通道不受理的帧（message.ack）：错误帧后关闭', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      client.send(AckFrame(
        id: 'ack-1',
        at: DateTime.now().toUtc(),
        conversationId: 'shared',
        seq: 1,
      ));
      final error = await client.next<ErrorFrame>();
      expect(error.code, 'invalid_argument');
      expect(error.requestId, 'ack-1');
      await client.closed.future.timeout(const Duration(seconds: 5));
    });
  });

  group('事件投递', () {
    test('只有可见账号收到 message.event，载荷形状与 StoredMessage.toPayload 一致',
        () async {
      await start();
      final a = await _TestClient.connect(server.port, token: 'token-a');
      final b = await _TestClient.connect(server.port, token: 'token-b');
      a.hello(id: 'ha');
      b.hello(id: 'hb', accountId: 'b', deviceId: 'device-b');
      await a.next<ReadyFrame>();
      await b.next<ReadyFrame>();

      hub.publishMessageEvent(_messagePayload(
        conversationId: 'private-a',
        seq: 7,
        messageId: 'm-private',
      ));

      final event = await a.next<MessageEventFrame>();
      expect(event.id, 'm-private');
      expect(event.conversationId, 'private-a');
      expect(event.seq, 7);
      expect(event.messageId, 'm-private');
      expect(event.senderId, 'a');
      expect(event.kind, MessageKind.text);
      expect(event.body['text'], '你好');
      expect(event.sentAt, DateTime.utc(2026, 12, 9, 1, 2, 3));

      // 共享会话：两边都收到。
      hub.publishMessageEvent(_messagePayload(
        conversationId: 'shared',
        seq: 8,
        messageId: 'm-shared',
      ));
      expect((await a.next<MessageEventFrame>()).messageId, 'm-shared');
      expect((await b.next<MessageEventFrame>()).messageId, 'm-shared');

      // b 从未收到 private-a 的事件。
      expect(
        b.frames.whereType<MessageEventFrame>().map((f) => f.conversationId),
        isNot(contains('private-a')),
      );
      await a.close();
      await b.close();
    });

    test('同一连接按发布顺序收到事件', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      for (var seq = 1; seq <= 5; seq++) {
        hub.publishMessageEvent(_messagePayload(
          conversationId: 'private-a',
          seq: seq,
          messageId: 'm$seq',
        ));
      }
      final seen = <int>[
        for (var i = 0; i < 5; i++) (await client.next<MessageEventFrame>()).seq,
      ];
      expect(seen, [1, 2, 3, 4, 5]);
      await client.close();
    });

    test('修订事件只发给可见账号，非法或闪照载荷被丢弃', () async {
      await start();
      final a = await _TestClient.connect(server.port, token: 'token-a');
      final b = await _TestClient.connect(server.port, token: 'token-b');
      a.hello(id: 'ha');
      b.hello(id: 'hb', accountId: 'b', deviceId: 'device-b');
      await a.next<ReadyFrame>();
      await b.next<ReadyFrame>();

      hub.publishMessageRevision({
        ..._messagePayload(
          conversationId: 'shared',
          seq: 2,
          messageId: 'm2',
        ),
        'body': <String, Object?>{'recalled': true},
        'revision': 3,
      });
      final revision = await a.next<MessageRevisionFrame>();
      expect(revision.type, FrameType.messageRevision);
      expect(revision.revision, 3);
      expect(revision.seq, 2);
      expect(revision.messageId, 'm2');
      expect(revision.body, {'recalled': true});
      expect((await b.next<MessageRevisionFrame>()).revision, 3);

      // 非法修订号与闪照正文都不进入广播面（C-2）。
      hub.publishMessageRevision({
        ..._messagePayload(conversationId: 'shared', seq: 3),
        'revision': 0,
      });
      hub.publishMessageRevision({
        ..._messagePayload(conversationId: 'shared', seq: 4),
        'revision': 1,
        'kind': 'flash',
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.frames.whereType<MessageRevisionFrame>(), isEmpty);
      await a.close();
      await b.close();
    });

    test('已读上界事件只发给同账号且可读的连接，非法值被丢弃', () async {
      await start();
      final a1 = await _TestClient.connect(server.port, token: 'token-a');
      final a2 = await _TestClient.connect(server.port, token: 'token-a');
      final b = await _TestClient.connect(server.port, token: 'token-b');
      a1.hello(id: 'ha1');
      a2.hello(id: 'ha2');
      b.hello(id: 'hb', accountId: 'b', deviceId: 'device-b');
      await a1.next<ReadyFrame>();
      await a2.next<ReadyFrame>();
      await b.next<ReadyFrame>();

      hub.publishMessageRead(
        conversationId: 'shared',
        accountId: 'a',
        accountReadSeq: 4,
      );
      final first = await a1.next<MessageReadFrame>();
      final second = await a2.next<MessageReadFrame>();
      expect(first.type, FrameType.messageRead);
      expect(first.payload(), {
        'conversationId': 'shared',
        'accountReadSeq': 4,
      });
      expect(second.accountReadSeq, 4);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(b.frames.whereType<MessageReadFrame>(), isEmpty);

      // 账号 b 的已读进度只给 b，不泄漏给同群里的 a。
      hub.publishMessageRead(
        conversationId: 'shared',
        accountId: 'b',
        accountReadSeq: 2,
      );
      expect((await b.next<MessageReadFrame>()).accountReadSeq, 2);
      // 同账号但不可读的会话不投递（该夹具里 b 只可读 shared）。
      hub.publishMessageRead(
        conversationId: 'private-a',
        accountId: 'b',
        accountReadSeq: 1,
      );
      // 非法载荷被丢弃：空会话、非正上界。
      hub.publishMessageRead(
        conversationId: '',
        accountId: 'a',
        accountReadSeq: 1,
      );
      hub.publishMessageRead(
        conversationId: 'shared',
        accountId: 'a',
        accountReadSeq: 0,
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(a1.frames.whereType<MessageReadFrame>(), isEmpty);
      expect(a2.frames.whereType<MessageReadFrame>(), isEmpty);
      expect(b.frames.whereType<MessageReadFrame>(), isEmpty);
      await a1.close();
      await a2.close();
      await b.close();
    });

    test('未握手的连接不收事件', () async {
      await start();
      final ready = await _TestClient.connect(server.port, token: 'token-a');
      final idle = await _TestClient.connect(server.port, token: 'token-a');
      ready.hello(id: 'h1');
      await ready.next<ReadyFrame>();
      hub.publishMessageEvent(_messagePayload(
        conversationId: 'private-a',
        seq: 1,
        messageId: 'm1',
      ));
      await ready.next<MessageEventFrame>();
      expect(idle.frames.whereType<MessageEventFrame>(), isEmpty);
      await ready.close();
      await idle.close();
    });

    test('AI 增量帧形状：增量片与终止帧', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();

      hub.publishAiReplyDelta(
        conversationId: 'private-a',
        requestId: 'req-1',
        senderId: 'ai-1',
        delta: '你好',
        done: false,
      );
      final first = await client.next<AiReplyDeltaFrame>();
      expect(first.type, FrameType.aiReplyDelta);
      expect(first.id, 'req-1');
      expect(first.requestId, 'req-1');
      expect(first.conversationId, 'private-a');
      expect(first.senderId, 'ai-1');
      expect(first.delta, '你好');
      expect(first.done, isFalse);
      expect(first.errorCode, isNull);

      hub.publishAiReplyDelta(
        conversationId: 'private-a',
        requestId: 'req-1',
        senderId: 'ai-1',
        delta: '',
        done: true,
        errorCode: 'model_unavailable',
      );
      final last = await client.next<AiReplyDeltaFrame>();
      expect(last.done, isTrue);
      expect(last.delta, isEmpty);
      expect(last.errorCode, 'model_unavailable');
      await client.close();
    });

    test('增量只发给可见账号', () async {
      await start();
      final a = await _TestClient.connect(server.port, token: 'token-a');
      final b = await _TestClient.connect(server.port, token: 'token-b');
      a.hello(id: 'ha');
      b.hello(id: 'hb', accountId: 'b', deviceId: 'device-b');
      await a.next<ReadyFrame>();
      await b.next<ReadyFrame>();
      hub.publishAiReplyDelta(
        conversationId: 'private-a',
        requestId: 'req-9',
        senderId: 'ai-1',
        delta: 'x',
        done: false,
      );
      await a.next<AiReplyDeltaFrame>();
      expect(b.frames.whereType<AiReplyDeltaFrame>(), isEmpty);
      await a.close();
      await b.close();
    });

    test('非法载荷被丢弃：不上线、不抛错、诊断不含正文', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();

      const secret = '这段正文不应出现在任何诊断里';
      hub.publishMessageEvent(<String, Object?>{
        'conversationId': 'private-a',
        'seq': 1,
        'messageId': 'm-bad',
        'senderId': 'a',
        'kind': 'not-a-kind',
        'body': <String, Object?>{'text': secret},
        'sentAt': DateTime.utc(2026, 12, 9).toIso8601String(),
      });
      hub.publishMessageEvent(<String, Object?>{'body': <String, Object?>{'text': secret}});
      hub.publishAiReplyDelta(
        conversationId: 'private-a',
        requestId: List<String>.filled(200, 'r').join(),
        senderId: 'ai-1',
        delta: secret,
        done: false,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(client.frames, isEmpty);
      expect(drops, contains('invalid_message_payload'));
      expect(drops, contains('invalid_delta_payload'));
      expect(drops.join('|').contains(secret), isFalse);
      await client.close();
    });
  });

  group('关闭', () {
    test('宿主关闭后连接被关闭，且不再接收新连接', () async {
      await start();
      final client = await _TestClient.connect(server.port, token: 'token-a');
      client.hello(id: 'h1');
      await client.next<ReadyFrame>();
      await hub.close();
      await client.closed.future.timeout(const Duration(seconds: 5));
      expect(hub.isClosed, isTrue);
      expect(hub.connectionCount, 0);
      await expectLater(
        _TestClient.connect(server.port, token: 'token-a'),
        throwsA(isA<WebSocketException>()),
      );
    });
  });
}
