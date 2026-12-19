import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Silent S1 device proof: a canonical peer row accepted in background produces
/// a real Android notification row, and opening the conversation clears it.
///
/// Prerequisites: an Android emulator/device with the app's POST_NOTIFICATIONS
/// permission granted, e.g.
///   adb shell pm grant com.jingyu.client_flutter android.permission.POST_NOTIFICATIONS
/// The fake host is loopback-only; no audio is played or recorded.
const _direct = 'direct-ai';
const _platform = MethodChannel('jingyu/platform');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('S1 background notification appears and clears on open', (
    tester,
  ) async {
    final host = await _FakeHost.start();
    final runtime = ClientRuntime();
    addTearDown(() async {
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      runtime.dispose();
      await host.close();
      await _platform.invokeMethod<void>('clearSession');
      await _platform.invokeMethod<void>('cancelMessageNotifications');
    });

    await _platform.invokeMethod<void>('cancelMessageNotifications');
    await _platform.invokeMethod<void>('storeSession', {
      'json': host.sessionJson,
    });

    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    expect(runtime.notificationPermission, isTrue);
    expect(
      await _activeConversationIds(),
      isEmpty,
      reason: 'a foreground refresh must not raise a system notification',
    );

    runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
    host.appendText(seq: 1, text: '模拟器后台通知');
    await runtime.refreshConversations();

    expect(
      await _activeConversationIds(),
      contains(_direct),
      reason: 'one real Android notification for the background peer row',
    );
    expect(runtime.notificationPermission, isTrue);
    // Deliberate observation window for the headless evidence script: it reads
    // `dumpsys notification` and captures the shade before the open clears it.
    // ignore: avoid_print
    print('S1_ACTIVE_BEFORE_OPEN=${await _activeConversationIds()}');
    await Future<void>.delayed(const Duration(seconds: 6));

    // R3/N1：选中本身不是阅读；聊天表面真正可见且应用在前台时，本机已读才
    // 推进并清掉通知行（设备集成测试里由调用方显式声明聊天可见）。
    runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(true);
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      await _activeConversationIds(),
      isNot(contains(_direct)),
      reason: 'a real read clears its notification row',
    );
    // ignore: avoid_print
    print('S1_ACTIVE_AFTER_OPEN=${await _activeConversationIds()}');

    await tester.pump(const Duration(milliseconds: 100));
  });
}

Future<List<String>> _activeConversationIds() async {
  final raw = await _platform.invokeListMethod<String>(
    'listActiveMessageNotifications',
  );
  return raw ?? const <String>[];
}

class _FakeHost {
  _FakeHost(this.server);

  final HttpServer server;
  final rows = <Map<String, Object?>>[];
  final sockets = <WebSocket>[];
  bool _closed = false;

  String get origin => 'http://127.0.0.1:${server.port}';
  String get sessionJson => jsonEncode({
    'host': origin,
    'accountId': 'alice',
    'deviceId': 'phone',
    'accessToken': 'notify-access',
    'refreshToken': 'notify-refresh',
    'onboarded': true,
  });

  static Future<_FakeHost> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _FakeHost(server);
    server.listen(host._serve);
    return host;
  }

  void appendText({required int seq, required String text}) {
    rows.add({
      'conversationId': _direct,
      'messageId': 'm-$seq',
      'seq': seq,
      'senderId': 'ai-1',
      'kind': 'text',
      'body': {'text': text},
      'sentAt': '2026-12-08T00:00:00Z',
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final socket in sockets) {
      await socket.close();
    }
    sockets.clear();
    await server.close(force: true);
  }

  Future<void> _serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((raw) {
        if (raw is! String) return;
        final frame = jsonDecode(raw);
        if (frame is Map && frame['type'] == 'hello') {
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
        return _reply(request, {'conversations': []});
      case ('GET', Routes.directConversations):
        return _reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
        final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
        return _reply(request, {
          'messages': [
            for (final row in rows)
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
