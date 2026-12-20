import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// R3/N1 PR2 runtime wiring: notification taps open the conversation and
/// locate the tapped message, real reading advances the read position and
/// clears covered rows, and streamed/synced recalls, edits and read bounds
/// converge on the notification rows.
const _direct = 'direct-ai';
const _other = 'group-second';
const _platform = 'jingyu/platform';
const _channel = MethodChannel(_platform);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('a cold-start tap opens the conversation without reading it', () async {
    final host = await _Host.start(
      initialTarget: <String, Object?>{
        'conversationId': _direct,
        'channel': 'normal',
        'accountId': 'alice',
        'messageId': '$_direct-2',
        'seq': 2,
      },
    );
    host.appendText(seq: 1, text: '第一条');
    host.appendText(seq: 2, text: '第二条');
    final runtime = await host.open();
    try {
      await _waitFor(() => runtime.selectedConversationId == _direct);
      final request = runtime.notificationOpenRequest;
      expect(request, isNotNull);
      expect(request!.conversationId, _direct);
      expect(request.messageId, '$_direct-2');
      expect(request.seq, 2);
      expect(request.hasLocate, isTrue);
      // The chat surface is not on screen in a runtime-only test, so nothing
      // was read and no row was cleared by the tap itself.
      expect(runtime.shell.readSeqFor(_direct), 0);
      expect(host.callsOf('cancelMessageNotifications'), isEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a tap that belongs to another account is dropped', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      await _sendPlatform('notificationConversation', <String, Object?>{
        'conversationId': _direct,
        'accountId': 'bob',
        'messageId': '$_direct-1',
        'seq': 1,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runtime.selectedConversationId, isNull);
      expect(runtime.notificationOpenRequest, isNull);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a legacy conversation-only tap still opens the conversation', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      await _sendPlatform('notificationConversation', <String, Object?>{
        'conversationId': _direct,
      });
      await _waitFor(() => runtime.selectedConversationId == _direct);
      expect(runtime.notificationOpenRequest?.hasLocate, isFalse);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('only a real read clears the notification row and sends a receipt',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '后台消息');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      await _sendPlatform('notificationConversation', <String, Object?>{
        'conversationId': _direct,
        'accountId': 'alice',
        'messageId': '$_direct-1',
        'seq': 1,
      });
      await _waitFor(() => runtime.selectedConversationId == _direct);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(host.callsOf('cancelMessageNotifications'), isEmpty,
          reason: 'selecting alone is not reading');
      expect(runtime.shell.readSeqFor(_direct), 0);

      // The chat surface becomes visible and the app is resumed: now the user
      // really sees the message, so the read advances and the row is cleared.
      // R3/M4: the chat pane reports the located target as actually shown (the
      // runtime-only test plays that part); locating alone reads nothing.
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      runtime.setChatVisible(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(runtime.shell.readSeqFor(_direct), 0,
          reason: 'locating waits for the target to be shown');
      final open = runtime.notificationOpenRequest!;
      expect(open.hasLocate, isTrue);
      runtime.chatLocatedTarget(
        _direct,
        messageId: open.messageId,
        seq: open.seq,
        revision: open.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_direct) >= 1);
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
      final cancel = host.callsOf('cancelMessageNotifications').last;
      expect((cancel.arguments as Map)['conversationId'], _direct);
      expect((cancel.arguments as Map)['channel'], 'normal');
      await _waitFor(() => host.acks.isNotEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('locating an older message reads only up to it until the newest edge',
      () async {
    final host = await _Host.start();
    host.appendText(seq: 1, text: '第一条');
    host.appendText(seq: 2, text: '第二条');
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 3, text: '第三条');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      await _sendPlatform('notificationConversation', <String, Object?>{
        'conversationId': _direct,
        'accountId': 'alice',
        'messageId': '$_direct-2',
        'seq': 2,
      });
      await _waitFor(() => runtime.selectedConversationId == _direct);
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      runtime.setChatVisible(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(runtime.shell.readSeqFor(_direct), 0,
          reason: 'locating alone marks nothing read before the target is shown');
      final open = runtime.notificationOpenRequest!;
      expect(open.messageId, '$_direct-2');
      expect(open.seq, 2);
      // The chat pane reveals the older target and reports it as shown.
      runtime.chatLocatedTarget(
        _direct,
        messageId: open.messageId,
        seq: open.seq,
        revision: open.revision,
      );
      await _waitFor(() => runtime.shell.readSeqFor(_direct) >= 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runtime.shell.readSeqFor(_direct), 2,
          reason: 'a located older message never marks newer rows read');
      expect(host.callsOf('cancelMessageNotifications'), isEmpty,
          reason: 'the row for seq 3 is newer than the located message');

      runtime.chatReachedNewestEdge(_direct);
      await _waitFor(() => runtime.shell.readSeqFor(_direct) >= 3);
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a streamed recall cancels the row and stays terminal', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '会被撤回的消息');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      // The socket is suspended while backgrounded; resume and wait for the
      // new handshake before pushing revision frames.
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await host.waitForHandshake();
      host.sendRevision(seq: 1, body: const {'recalled': true}, revision: 2);
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
      final cancel = host.callsOf('cancelMessageNotifications').last;
      expect((cancel.arguments as Map)['conversationId'], _direct);
      expect((cancel.arguments as Map)['channel'], 'normal');

      // A late original (or any later revision) can never revive the row.
      host.sendMessage(seq: 1, text: '迟到原文');
      host.sendRevision(seq: 1, body: const {'text': '复活'}, revision: 3);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(host.callsOf('showMessageNotification'), hasLength(1));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a streamed edit updates the displayed row in place, silently', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '原文');
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      expect((shown.single.arguments as Map)['body'], '原文');

      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await host.waitForHandshake();
      host.sendRevision(seq: 1, body: const {'text': '改稿'}, revision: 2);
      await _waitFor(() => host.callsOf('showMessageNotification').length == 2);
      final updated = host.callsOf('showMessageNotification').last;
      expect((updated.arguments as Map)['body'], '改稿');
      expect((updated.arguments as Map)['revision'], 2);
      expect((updated.arguments as Map)['silent'], isTrue);

      // A stale lower revision never rewrites the row again.
      host.sendRevision(seq: 1, body: const {'text': '旧稿'}, revision: 1);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(host.callsOf('showMessageNotification'), hasLength(2));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a streamed account read bound clears covered rows', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '另一台设备已读');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await host.waitForHandshake();
      host.sendRead(accountReadSeq: 1);
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
      expect(runtime.shell.readSeqFor(_direct), 0,
          reason: 'another device reading never marks this device read');
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a later sync page that recalls a notified message cancels its row',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '先展示后撤回');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      host.revisions.add(
        _textRow(seq: 1, text: '', source: 's2', revision: 2, recalled: true),
      );
      await runtime.refreshConversations();
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
      expect(host.callsOf('showMessageNotification'), hasLength(1));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });
}

Map<String, Object?> _textRow({
  required int seq,
  required String text,
  String source = 's2',
  int revision = 0,
  String conversationId = _direct,
  String sender = 'ai-1',
  bool recalled = false,
}) => {
  'conversationId': conversationId,
  'messageId': '$conversationId-$seq',
  'seq': seq,
  'senderId': sender,
  'kind': 'text',
  'body': recalled ? const {'recalled': true} : {'text': text, 'source': source},
  'sentAt': '2026-12-19T00:00:00Z',
  if (revision > 0) 'revision': revision,
};

Future<void> _sendPlatform(String method, [Object? arguments]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(_platform, data, (_) {});
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final calls = <MethodCall>[];
  final rows = <Map<String, Object?>>[];
  final revisions = <Map<String, Object?>>[];
  final acks = <(String, int)>[];
  final _sockets = <WebSocket>[];
  int hellos = 0;
  String? secure;
  bool notificationPermission = true;
  Map<String, Object?>? initialTarget;
  bool _closed = false;

  static Future<_Host> start({
    bool notificationPermission = true,
    Map<String, Object?>? initialTarget,
  }) async {
    final root = await Directory.systemTemp.createTemp('notify-n1-tap-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server)
      ..notificationPermission = notificationPermission
      ..initialTarget = initialTarget;
    final origin = 'http://127.0.0.1:${server.port}';
    host.secure = jsonEncode({
      'host': origin,
      'accountId': 'alice',
      'deviceId': 'phone',
      'accessToken': 'access-secret',
      'refreshToken': 'refresh-secret',
      'onboarded': true,
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      host.calls.add(call);
      switch (call.method) {
        case 'initialize':
          return <String, Object?>{
            'platform': 'android',
            'notificationPermission': host.notificationPermission,
            'notificationConversationId': host.initialTarget?['conversationId'],
            'notificationTarget': host.initialTarget,
          };
        case 'getDataDirectory':
          return root.path;
        case 'readSession':
          return host.secure;
        case 'hasPin':
          return false;
        case 'storeSession':
          host.secure = (call.arguments as Map)['json'] as String;
          return null;
        case 'clearSession':
          host.secure = null;
          return null;
        case 'setForegroundService':
          return true;
        case 'showMessageNotification':
          return true;
        case 'cancelMessageNotifications':
          return null;
        case 'listActiveMessageNotifications':
          return <String>[];
        default:
          return null;
      }
    });
    server.listen(host._serve);
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    return runtime;
  }

  List<MethodCall> callsOf(String method) =>
      calls.where((call) => call.method == method).toList();

  /// Waits for the next stream handshake (the socket is reopened on resume).
  Future<void> waitForHandshake({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final target = hellos + 1;
    final deadline = DateTime.now().add(timeout);
    while (hellos < target) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('no stream handshake within $timeout');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  void appendText({
    required int seq,
    required String text,
    String conversationId = _direct,
    String sender = 'ai-1',
    String source = 's2',
  }) {
    rows.add(
      _textRow(
        seq: seq,
        text: text,
        source: source,
        conversationId: conversationId,
        sender: sender,
      ),
    );
  }

  void sendMessage({required int seq, required String text}) {
    _sendRaw({
      'v': protocolVersion,
      'type': 'message.event',
      'id': 'event-$seq-${DateTime.now().microsecondsSinceEpoch}',
      'at': '2026-12-19T00:00:00.000Z',
      'payload': _textRow(seq: seq, text: text),
    });
  }

  void sendRevision({
    required int seq,
    required Map<String, Object?> body,
    required int revision,
  }) {
    _sendRaw({
      'v': protocolVersion,
      'type': 'message.revision',
      'id': 'rev-$seq-$revision-${DateTime.now().microsecondsSinceEpoch}',
      'at': '2026-12-19T00:00:01.000Z',
      'payload': {
        ..._textRow(seq: seq, text: ''),
        'body': body,
        'revision': revision,
      },
    });
  }

  void sendRead({required int accountReadSeq, String conversationId = _direct}) {
    _sendRaw({
      'v': protocolVersion,
      'type': 'message.read',
      'id': 'read-$accountReadSeq-${DateTime.now().microsecondsSinceEpoch}',
      'at': '2026-12-19T00:00:02.000Z',
      'payload': {
        'conversationId': conversationId,
        'accountReadSeq': accountReadSeq,
        'accountId': 'alice',
        'deviceId': 'other-phone',
      },
    });
  }

  void _sendRaw(Map<String, Object?> frame) {
    final raw = jsonEncode(frame);
    for (final socket in _sockets) {
      socket.add(raw);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    for (final socket in _sockets) {
      await socket.close();
    }
    _sockets.clear();
    await server.close(force: true);
    await root.delete(recursive: true);
  }

  Future<void> _serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        if (frame['type'] == 'hello') {
          hellos++;
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 19),
                serverTime: DateTime.utc(2026, 12, 19),
                hostVersion: 'test',
              ),
            ),
          );
        }
      });
      return;
    }
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return _reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'name': '私聊'},
            {'id': _other, 'name': '另一个会话'},
          ],
        });
      case ('GET', Routes.directConversations):
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
      case ('GET', '/api/v1/conversations/$_other/sync'):
        final conversationId = request.uri.pathSegments[3];
        final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
        final afterRevision = int.parse(
          request.uri.queryParameters['afterRevision'] ?? '0',
        );
        final pageRows = [
          for (final row in rows)
            if (row['conversationId'] == conversationId &&
                (row['seq']! as int) > after)
              row,
        ];
        final lastSeq = pageRows.fold<int>(
          0,
          (last, row) => (row['seq']! as int) > last ? row['seq']! as int : last,
        );
        return _reply(request, {
          'messages': pageRows,
          'hasMore': false,
          if (lastSeq > 0) 'nextAfterSeq': lastSeq,
          'revisions': [
            for (final row in revisions)
              if (row['conversationId'] == conversationId &&
                  ((row['revision'] as int?) ?? 0) > afterRevision)
                row,
          ],
        });
      case ('POST', '/api/v1/conversations/$_direct/ack'):
      case ('POST', '/api/v1/conversations/$_other/ack'):
        final raw = await utf8.decoder.bind(request).join();
        final body = (jsonDecode(raw) as Map).cast<String, Object?>();
        final seq = body['seq'];
        acks.add((request.uri.pathSegments[3], seq is int ? seq : -1));
        return _reply(request, {'acknowledgedSeq': seq is int ? seq : 0});
      default:
        return _reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  Future<void> _reply(
    HttpRequest request,
    Map<String, Object?> body, {
    int status = 200,
  }) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }
}
