import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// R3/N1 runtime wiring: accepted canonical rows become unified notification
/// intents with channel, dedupe key and maximum revision; the Agent
/// notification switch routes task intents to the task page; account changes
/// cancel old rows; the conversation on screen is exempt.
const _direct = 'direct-ai';
const _other = 'group-second';
const _third = 'group-third';
const _platform = 'jingyu/platform';
const _channel = MethodChannel(_platform);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('background rows carry channel, dedupe key, revision and locate fields',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '普通消息', source: 's2');
      host.appendText(
        seq: 1,
        conversationId: _other,
        text: '主动关心',
        source: 'owner_model_proactive',
      );
      host.appendText(
        seq: 1,
        conversationId: _third,
        text: '定时任务结果',
        source: 'scheduled',
      );
      await runtime.refreshConversations();

      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(3));
      Map<String, Map> byConversation() => {
        for (final call in shown)
          (call.arguments as Map)['conversationId'] as String:
              call.arguments as Map,
      };
      final byId = byConversation();
      final normal = byId[_direct]!;
      expect(normal['channel'], 'normal');
      expect(normal['title'], '私聊');
      expect(normal['body'], '普通消息');
      expect(normal['intentKey'], 'msg:alice:$_direct:1');
      expect(normal['revision'], 0);
      expect(normal['accountId'], 'alice');
      expect(normal['messageId'], '$_direct-1');
      expect(normal['seq'], 1);
      expect(normal['targetKind'], 'conversation');

      final proactive = byId[_other]!;
      expect(proactive['channel'], 'proactive');
      expect(proactive['body'], '新消息');
      expect(proactive['intentKey'], 'msg:alice:$_other:1');

      final task = byId[_third]!;
      expect(task['channel'], 'task');
      expect(task['body'], '新消息');
      expect(task['intentKey'], 'msg:alice:$_third:1');

      // A repeated refresh never re-notifies the same intents.
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(3));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a higher revision in the same sync page is the effective preview',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.rows.add(
        _textRow(seq: 2, text: '原文', source: 's2', revision: 0),
      );
      host.revisions.add(
        _textRow(seq: 2, text: '改稿', source: 's2', revision: 2),
      );
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      final arguments = shown.single.arguments as Map;
      expect(arguments['body'], '改稿');
      expect(arguments['revision'], 2);
      expect(arguments['seq'], 2);

      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1),
          reason: 'a replayed effective revision is deduped');
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('Agent notifications off routes task intents to the task page only',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      expect(runtime.agentNotificationsEnabled, isTrue);
      await runtime.setAgentNotificationsEnabled(false);
      expect(runtime.agentNotificationsEnabled, isFalse);
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);

      host.appendText(
        seq: 1,
        conversationId: _third,
        text: 'Agent 写回',
        source: 'agent',
      );
      host.appendText(
        seq: 2,
        conversationId: _other,
        text: '定时投递',
        source: 'scheduled',
      );
      host.appendText(seq: 3, text: '普通消息', source: 's2');
      await runtime.refreshConversations();

      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1),
          reason: 'only the ordinary row may post a system notification');
      expect((shown.single.arguments as Map)['channel'], 'normal');
      expect((shown.single.arguments as Map)['conversationId'], _direct);
      expect((shown.single.arguments as Map)['seq'], 3);

      final taskPage = runtime.taskPageNotifications;
      expect(taskPage, hasLength(2));
      expect(
        taskPage.map((intent) => intent.target.conversationId),
        unorderedEquals([_other, _third]),
      );
      expect(taskPage.every((intent) => intent.channel.wire == 'task'), isTrue);
      expect(taskPage.every((intent) => intent.body == '新消息'), isTrue);
      expect(taskPage.every((intent) => intent.accountId == 'alice'), isTrue);

      // Re-enabling never replays old task intents as system notifications.
      await runtime.setAgentNotificationsEnabled(true);
      expect(runtime.agentNotificationsEnabled, isTrue);
      await runtime.refreshConversations();
      final afterReplay = host.callsOf('showMessageNotification');
      expect(afterReplay, hasLength(1));
      expect(runtime.taskPageNotifications, hasLength(2));
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('the Agent notification switch persists across a restart', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.setAgentNotificationsEnabled(false);
    await runtime.refreshConversations();
    runtime.dispose();

    final restored = await host.open();
    try {
      expect(restored.agentNotificationsEnabled, isFalse);
      restored.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(
        seq: 1,
        conversationId: _other,
        text: '重启后任务',
        source: 'scheduled',
      );
      await restored.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);
      expect(restored.taskPageNotifications, hasLength(1));

      await restored.setAgentNotificationsEnabled(true);
      expect(restored.agentNotificationsEnabled, isTrue);
    } finally {
      restored.dispose();
      await host.close();
    }
  });

  test('the conversation on screen is exempt, background rows still notify',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      await runtime.selectConversation(_direct);
      runtime.setChatVisible(true);
      expect(runtime.selectedConversationId, _direct);
      host.appendText(seq: 1, text: '正在看的会话');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty,
          reason: '当前会话免弹');

      // Another conversation while the chat is visible in the foreground is
      // still suppressed by the S1 foreground rule.
      host.appendText(seq: 1, conversationId: _other, text: '另一个会话');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      // Once the app is backgrounded the chat is no longer on screen and the
      // next new message may notify.
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 2, text: '后台新消息');
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      expect((shown.single.arguments as Map)['seq'], 2);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('logout cancels every message row of the account', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '退出前');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), hasLength(1));

      await runtime.logout();
      final cancelled = host.callsOf('cancelMessageNotifications');
      expect(
        cancelled.any((call) => (call.arguments as Map?)?.isEmpty ?? true),
        isTrue,
        reason: 'account change clears every row of the previous account',
      );
      expect(runtime.taskPageNotifications, isEmpty);
    } finally {
      runtime.dispose();
      await host.close();
    }
  });

  test('a denied permission suppresses posts without replaying on restore',
      () async {
    final host = await _Host.start(notificationPermission: false);
    final runtime = await host.open();
    try {
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.appendText(seq: 1, text: '拒权期间');
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);

      await _sendPlatform('notificationPermissionChanged', true);
      expect(runtime.notificationPermission, isTrue);
      // The suppressed intent is not replayed; the next new one posts.
      await runtime.refreshConversations();
      expect(host.callsOf('showMessageNotification'), isEmpty);
      host.appendText(seq: 2, text: '恢复后新消息');
      await runtime.refreshConversations();
      final shown = host.callsOf('showMessageNotification');
      expect(shown, hasLength(1));
      expect((shown.single.arguments as Map)['seq'], 2);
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
}) => {
  'conversationId': conversationId,
  'messageId': '$conversationId-$seq',
  'seq': seq,
  'senderId': sender,
  'kind': 'text',
  'body': {'text': text, 'source': source},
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

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final calls = <MethodCall>[];
  final rows = <Map<String, Object?>>[];
  final revisions = <Map<String, Object?>>[];
  final _sockets = <WebSocket>[];
  String? secure;
  bool notificationPermission = true;
  bool _closed = false;

  static Future<_Host> start({bool notificationPermission = true}) async {
    final root = await Directory.systemTemp.createTemp('notify-n1-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server)
      ..notificationPermission = notificationPermission;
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
            'notificationConversationId': null,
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
            {'id': _third, 'name': '任务群'},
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
      case ('GET', '/api/v1/conversations/$_third/sync'):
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
      case ('POST', '/api/v1/conversations/$_third/ack'):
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
