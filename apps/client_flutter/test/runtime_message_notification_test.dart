import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// S1 (process-alive) local message notification wiring.
///
/// The fake host deliberately serves only the HTTP surfaces the refresh path
/// uses; the notification decision itself must stay on-device.
const _direct = 'direct-ai';
const _platform = 'jingyu/platform';
const _channel = MethodChannel(_platform);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('a background refresh posts one message notification and dedupes it',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      expect(host.callsOf('showMessageNotification'), isEmpty,
          reason: 'the initial foreground refresh must stay silent');

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '后台消息');
      await runtime.refreshConversations();

      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      final arguments = shown.single.arguments as Map;
      expect(arguments['conversationId'], _direct);
      expect(arguments['title'], '私聊');
      expect(arguments['body'], '后台消息');
      expect(arguments['unreadCount'], 1);

      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1),
          reason: 'the same seq must never notify twice');
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('foreground rows, own rows and flash rows never notify', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      host.appendText(seq: 1, text: '前台消息');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 2, text: '我自己的消息', sender: 'alice');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      host.appendText(seq: 3, text: '', kind: 'flash');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      host.appendText(seq: 4, text: '真正的新消息');
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      expect((shown.single.arguments as Map)['body'], '真正的新消息');
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a revoked notification permission suppresses native posts', () async {
    final host = await _Host.start(notificationPermission: false);
    final runtime = await host.open();
    try {
      expect(runtime.notificationPermission, isFalse);
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '权限关闭时');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      await _sendPlatform('notificationPermissionChanged', true);
      expect(runtime.notificationPermission, isTrue);
      host.appendText(seq: 2, text: '权限恢复后');
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      expect((shown.single.arguments as Map)['body'], '权限恢复后');
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('notification taps open the conversation and read it once visible',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '后台消息');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      await _sendPlatform('notificationConversation', {
        'conversationId': _direct,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runtime.selectedConversationId, _direct);
      expect(runtime.notificationOpenRequest?.conversationId, _direct);
      // R3/N1：选中本身不是阅读；聊天表面不可见时不清通知行。
      expect(host.callsOf('cancelMessageNotifications'), isEmpty);

      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      runtime.setChatVisible(true);
      await _waitFor(() => host.callsOf('cancelMessageNotifications').isNotEmpty);
      final cancelled = host.callsOf('cancelMessageNotifications');
      expect((cancelled.last.arguments as Map)['conversationId'], _direct);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a cold-start tap is consumed from the initialize payload', () async {
    final host = await _Host.start(initialConversationId: _direct);
    final runtime = await host.open();
    try {
      await _waitFor(() => runtime.selectedConversationId == _direct);
      expect(runtime.selectedConversationId, _direct);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('the foreground service starts after authentication even if refresh fails',
      () async {
    final host = await _Host.start(failRefresh: true);
    final runtime = ClientRuntime();
    try {
      await runtime.initialize();
      await runtime.refreshConversations();
      final started = host.callsOf('setForegroundService');
      expect(started, isNotEmpty,
          reason: 'authentication, not a successful network sync, owns FGS');
      expect(started.first.arguments, {'enabled': true});
    } finally {
      runtime.dispose();
      await host.close();
    }
  });
}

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
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final calls = <MethodCall>[];
  final _rows = <Map<String, Object?>>[];
  final _sockets = <WebSocket>[];
  String? secure;
  bool notificationPermission = true;
  String? initialConversationId;
  bool failRefresh = false;
  bool _closed = false;

  static Future<_Host> start({
    bool notificationPermission = true,
    String? initialConversationId,
    bool failRefresh = false,
  }) async {
    final root = await Directory.systemTemp.createTemp('notify-runtime-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server)
      ..notificationPermission = notificationPermission
      ..initialConversationId = initialConversationId
      ..failRefresh = failRefresh;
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
            'notificationConversationId': host.initialConversationId,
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

  void appendText({
    required int seq,
    required String text,
    String sender = 'ai-1',
    String kind = 'text',
  }) {
    _rows.add({
      'conversationId': _direct,
      'messageId': 'm-$seq',
      'seq': seq,
      'senderId': sender,
      'kind': kind,
      'body': {'text': text},
      'sentAt': '2026-12-08T00:00:00Z',
    });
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
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 8),
                serverTime: DateTime.utc(2026, 12, 8),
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
        if (failRefresh) {
          return _reply(request, {'error': 'internal'}, status: 500);
        }
        return _reply(request, {'conversations': []});
      case ('GET', Routes.directConversations):
        if (failRefresh) {
          return _reply(request, {'error': 'internal'}, status: 500);
        }
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
        final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
        return _reply(request, {
          'messages': [
            for (final row in _rows)
              if ((row['seq'] as int) > after) row,
          ],
          'hasMore': false,
        });
      case ('POST', '/api/v1/conversations/$_direct/ack'):
        return _reply(request, {});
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

