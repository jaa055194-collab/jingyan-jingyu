/// P2-01：客户端已读位置多端一致（运行时 + loopback 假宿主）。
///
/// 场景：同一宿主同一账号，另一台设备阅读后由差集/事件下发账号合并读位点；
/// 本机离线阅读、失败回执和断线重连后按最大值补送；仅同步未打开的会话仍
/// 显示未读，旧宿主不返回 `accountReadSeq` 时回退本机读位点。
library;

import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _read = 'read-group';
const _unread = 'unread-group';

/// Loopback host: keeps per-device ACKs and the merged account read position,
/// serves the conversation list and sync pages, and accepts the event stream.
/// Another device is driven with a real HTTP ACK carrying `x-test-device`.
class _ReadHost {
  _ReadHost(this.fixture, this.pages, {this.sendAccountReadState = true});

  final Fixture fixture;
  final Map<String, List<Map<String, Object?>>> pages;
  bool sendAccountReadState;
  bool online = true;
  bool failAck = false;

  final Map<String, int> accountRead = {};
  final Map<String, int> deviceRead = {};
  final ackAttempts = <(String, Map<String, Object?>)>[];
  final acks = <(String, Map<String, Object?>)>[];
  final syncReadState = <Map<String, String>>[];
  final hellos = <Map<String, Object?>>[];
  final _sockets = <WebSocket>[];

  static Future<_ReadHost> start(
    Map<String, List<Map<String, Object?>>> pages, {
    bool sendAccountReadState = true,
  }) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    fixture.secure = jsonEncode(fixture.session());
    final host = _ReadHost(
      fixture,
      pages,
      sendAccountReadState: sendAccountReadState,
    );
    fixture.serve = host.serve;
    addTearDown(host.closeStreams);
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    return runtime;
  }

  void closeStreams() {
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
  }

  /// Drives the other device: a real ACK against the same loopback host.
  Future<void> ackAs(String device, String conversation, int seq) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('${fixture.origin}/api/v1/conversations/$conversation/ack'),
      );
      request.headers.set('x-test-device', device);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'seq': seq}));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 200);
    } finally {
      client.close(force: true);
    }
  }

  void sendRead(String conversation, int accountReadSeq) {
    final raw = jsonEncode({
      'v': protocolVersion,
      'type': 'message.read',
      'id': 'read-$accountReadSeq',
      'at': '2026-12-15T00:00:00.000Z',
      'payload': {
        'conversationId': conversation,
        'accountReadSeq': accountReadSeq,
      },
    });
    for (final socket in _sockets) {
      socket.add(raw);
    }
  }

  Future<void> serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((Object? raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        if (frame['type'] == 'hello') {
          hellos.add(Map<String, Object?>.from(frame['payload'] as Map));
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 15),
                serverTime: DateTime.utc(2026, 12, 15),
                hostVersion: 'test',
              ),
            ),
          );
        }
      });
      return;
    }
    if (!online) {
      await request.drain<void>();
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    final path = request.uri.path;
    if (request.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      if (path.endsWith('/ack')) {
        final conversation = path.split('/')[4];
        final seq = (body as Map)['seq'] as int;
        final device = request.headers.value('x-test-device');
        if (device == null) {
          ackAttempts.add((path, {'seq': seq}));
        }
        if (failAck && device == null) {
          return fixture.reply(request, {'error': 'unavailable'}, status: 503);
        }
        final effectiveDevice = device ?? 'phone';
        final head = pages[conversation]?.length ?? 0;
        final clamped = seq < 0 ? 0 : (seq > head ? head : seq);
        final previousDevice = deviceRead[effectiveDevice] ?? 0;
        final nextDevice = clamped > previousDevice ? clamped : previousDevice;
        deviceRead[effectiveDevice] = nextDevice;
        final previousAccount = accountRead[conversation] ?? 0;
        if (nextDevice > previousAccount) {
          accountRead[conversation] = nextDevice;
        }
        if (device == null) {
          acks.add((path, {'seq': seq}));
        }
        return fixture.reply(request, {'acknowledgedSeq': seq});
      }
      return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
    await request.drain<void>();
    switch (path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {
          'conversations': [
            {'id': _read, 'name': 'A Read'},
            {'id': _unread, 'name': 'B Unread'},
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
    }
    if (path.startsWith('/api/v1/conversations/') && path.endsWith('/sync')) {
      final conversation = path.split('/')[4];
      final query = request.uri.queryParameters;
      if (query['readState'] != null) {
        syncReadState.add(Map<String, String>.of(query));
      }
      final after = int.parse(query['afterSeq']!);
      final rows = pages[conversation] ?? const <Map<String, Object?>>[];
      return fixture.reply(request, {
        'messages': [
          for (final row in rows)
            if ((row['seq']! as int) > after) row,
        ],
        'hasMore': false,
        if (sendAccountReadState)
          'accountReadSeq': accountRead[conversation] ?? 0,
      });
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

Map<String, Object?> _message(String conversation, int seq) => {
  'conversationId': conversation,
  'seq': seq,
  'messageId': '$conversation-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': {'text': 'Synthetic $conversation message $seq'},
  'sentAt': '2026-11-19T00:00:00Z',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  Future<void> waitFor(bool Function() condition, {String? reason}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 250));

  int unreadOf(ClientRuntime runtime, String id) => runtime.conversations
      .firstWhere((conversation) => conversation.id == id)
      .unread;

  test('账号合并已读上界使仅同步的未读收敛且不倒退；仅同步不发送 ACK', () async {
    final host = await _ReadHost.start({
      _read: [_message(_read, 1), _message(_read, 2)],
      _unread: [
        _message(_unread, 1),
        _message(_unread, 2),
        _message(_unread, 3),
      ],
    });
    final runtime = await host.open();
    expect(runtime.conversations.first.unread, 2);
    expect(runtime.conversations.last.unread, 3, reason: '仅同步未打开的会话仍显示未读');
    expect(host.ackAttempts, isEmpty);
    expect(
      host.syncReadState.every((query) => query['readState'] == '1'),
      isTrue,
      reason: '新客户端在差集中声明 readState 能力',
    );

    // 同一账号的另一台设备读完 unread 的前两条。
    await host.ackAs('peer-device', _unread, 2);
    await runtime.refreshConversations();
    expect(runtime.conversations.last.unread, 1);
    expect(runtime.shell.readSeqFor(_unread), 0, reason: '别处设备阅读不改本机游标');
    expect(runtime.conversations.first.unread, 2, reason: '别的会话不受影响');
    expect(host.ackAttempts, isEmpty, reason: '仅同步不发送回执');

    // 过期/乱序的更低合并位点不能让未读倒退。
    host.accountRead[_unread] = 1;
    await runtime.refreshConversations();
    expect(runtime.conversations.last.unread, 1);
  });

  test('离线打开会话也落本地读位点并登记待补送，重连刷新补送一次', () async {
    final host = await _ReadHost.start({
      _read: [_message(_read, 1), _message(_read, 2)],
    });
    final runtime = await host.open();

    host.online = false;
    await runtime.refreshConversations();
    expect(runtime.online, isFalse);
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(
      () => runtime.shell.readSeqFor(_read) == 2,
      reason: '离线本地读位点',
    );
    await settle();
    expect(unreadOf(runtime, _read), 0);
    expect(host.ackAttempts, isEmpty, reason: '离线不发回执');

    host.online = true;
    await runtime.refreshConversations();
    await waitFor(() => host.acks.length == 1, reason: '重连补送');
    expect(host.acks.single.$1, '/api/v1/conversations/$_read/ack');
    expect(host.acks.single.$2, {'seq': 2});

    await runtime.refreshConversations();
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await settle();
    expect(host.ackAttempts, hasLength(1), reason: '成功确认后不重复补送');
  });

  test('本地已读到头时回执失败，重连刷新仍补送且成功后不再重复', () async {
    final host = await _ReadHost.start({
      _read: [_message(_read, 1), _message(_read, 2)],
    });
    final runtime = await host.open();
    host.failAck = true;
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.ackAttempts.length == 1, reason: '首次回执尝试');
    await waitFor(() => runtime.shell.readSeqFor(_read) == 2);
    await settle();
    expect(unreadOf(runtime, _read), 0);
    expect(host.acks, isEmpty);

    host.failAck = false;
    await runtime.refreshConversations();
    await waitFor(() => host.acks.length == 1, reason: '重连补送');
    expect(host.acks.single.$2, {'seq': 2});
    expect(runtime.shell.readSeqFor(_read), 2);

    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await runtime.refreshConversations();
    await settle();
    expect(host.ackAttempts, hasLength(2), reason: '成功后不重复发送');
  });

  test('回执失败后继续阅读并同步新消息：只补送合并后的最大值', () async {
    final host = await _ReadHost.start({
      _read: [_message(_read, 1), _message(_read, 2)],
    });
    final runtime = await host.open();
    host.failAck = true;
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.ackAttempts.length == 1);
    await waitFor(() => runtime.shell.readSeqFor(_read) == 2);

    // 新消息在聊天不可见时到达并被同步；后台/隐藏接收不推进本机阅读位点。
    // M2：可见打开的聊天在消息到达时会推进已读，所以这里先隐藏聊天，保留
    // 本用例"离线回执按最大值合并补送"的原意图。
    runtime.setChatVisible(false);
    host.pages[_read]!.add(_message(_read, 3));
    await runtime.refreshConversations();
    await waitFor(() => runtime.shell.lastSeqFor(_read) == 3);
    expect(runtime.shell.readSeqFor(_read), 2);
    expect(unreadOf(runtime, _read), 1);

    // 再次打开读到 3：待送回执合并为最大值 3。
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => runtime.shell.readSeqFor(_read) == 3);
    host.failAck = false;
    await runtime.refreshConversations();
    await waitFor(() => host.acks.isNotEmpty, reason: '补送合并后的最大值');
    expect(host.acks.map((attempt) => attempt.$2['seq']).toList(), [3]);
    await settle();
    expect(host.acks, hasLength(1));
  });

  test('实时 message.read 事件推进未读上界，过期事件不回退且不产生 ACK', () async {
    final host = await _ReadHost.start({
      _unread: [
        _message(_unread, 1),
        _message(_unread, 2),
        _message(_unread, 3),
      ],
    });
    final runtime = await host.open();
    expect(unreadOf(runtime, _unread), 3);
    await waitFor(() => host.hellos.isNotEmpty, reason: '事件流握手');

    host.sendRead(_unread, 2);
    await waitFor(() => unreadOf(runtime, _unread) == 1, reason: '实时已读事件');
    expect(runtime.shell.readSeqFor(_unread), 0);
    expect(host.ackAttempts, isEmpty);

    host.sendRead(_unread, 1);
    await settle();
    expect(unreadOf(runtime, _unread), 1);
  });

  test('旧宿主不返回 accountReadSeq 时未读回退本机读位点', () async {
    final host = await _ReadHost.start({
      _read: [_message(_read, 1), _message(_read, 2)],
    }, sendAccountReadState: false);
    final runtime = await host.open();
    expect(unreadOf(runtime, _read), 2);
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.acks.length == 1);
    expect(unreadOf(runtime, _read), 0);

    await runtime.refreshConversations();
    expect(unreadOf(runtime, _read), 0);
  });
}
