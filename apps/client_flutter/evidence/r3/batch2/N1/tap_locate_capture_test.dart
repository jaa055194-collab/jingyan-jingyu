import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

/// R3/N1 PR2 Before/After evidence: a notification tap must open the tapped
/// conversation on a narrow screen and locate (highlight) the tapped message.
///
/// Same driver, viewport (390x844, DPR 1), light Material theme, fonts,
/// synthetic history (40 rows) and the same tap payload on both revisions.
/// BEFORE runs on main (the tap only selects the conversation: the narrow
/// shell stays on the list and no message is located); AFTER runs on the N1
/// branch (the chat opens and the tapped older message is revealed and
/// highlighted). The driver never references N1-only APIs, so it compiles and
/// runs unchanged on the baseline revision.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub --update-goldens \
///     evidence/r3/batch2/N1/tap_locate_capture_test.dart \
///     --dart-define=CAPTURE_STAGE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK\bin\cache\artifacts\material_fonts\materialicons-regular.otf
const _direct = 'direct-ai';
const _platform = 'jingyu/platform';
const _channel = MethodChannel(_platform);
const _history = 40;
const _targetSeq = 3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('notification tap opens the conversation and locates the message',
      (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    expect(font, isNotEmpty);
    expect(icons, isNotEmpty);
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final runtime = ClientRuntime();
    late final _Host host;
    // Every real socket/file operation runs in the real async zone; the widget
    // zone only pumps frames.
    await tester.runAsync(() async {
      host = await _Host.start();
      await runtime.initialize();
      runtime.reconnect?.cancel();
      await runtime.refreshConversations();
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
    });
    expect(runtime.authenticated, isTrue, reason: '${runtime.error}');

    // 1) Shell: on a narrow screen a tap must open the tapped conversation.
    final shellBoundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: shellBoundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.light(useMaterial3: true),
          home: WhaleChatApp(model: runtime),
        ),
      ),
    );
    await _settle(tester);
    final shellHighlight = find.byKey(
      const Key('message-locate-$_direct-$_targetSeq'),
    );
    await _tap(tester, until: shellHighlight);
    if (stage == 'after') {
      expect(find.text('历史消息 $_targetSeq'), findsOneWidget);
      expect(shellHighlight, findsOneWidget);
    } else {
      expect(find.text('历史消息 $_targetSeq'), findsNothing);
      expect(shellHighlight, findsNothing);
    }
    await expectLater(
      find.byKey(shellBoundary),
      matchesGoldenFile('tap-shell-$stage.png'),
    );

    // 2) Chat pane: the tapped older message is revealed and highlighted.
    await tester.runAsync(() => runtime.selectConversation(_direct));
    final paneBoundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: paneBoundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: runtime,
              builder: (_, _) => ChatPane(model: runtime),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    final highlight = find.byKey(const Key('message-locate-$_direct-$_targetSeq'));
    await _tap(tester, until: highlight);
    if (stage == 'after') {
      expect(highlight, findsOneWidget);
    } else {
      expect(highlight, findsNothing);
    }
    await expectLater(
      find.byKey(paneBoundary),
      matchesGoldenFile('tap-locate-$stage.png'),
    );

    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    await tester.runAsync(host.close);
    expect(tester.takeException(), isNull);
  });
}

Future<void> _settle(WidgetTester tester) async {
  for (var round = 0; round < 8; round++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  for (var frame = 0; frame < 60; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// Sends one notification tap and pumps frames until [until] appears (or a
/// bounded number of frames passed). The short frames keep the temporary
/// locate highlight on screen for the capture.
Future<void> _tap(WidgetTester tester, {Finder? until}) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall('notificationConversation', <String, Object?>{
      'conversationId': _direct,
      'channel': 'normal',
      'accountId': 'alice',
      'messageId': '$_direct-$_targetSeq',
      'seq': _targetSeq,
    }),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(_platform, data, (_) {});
  for (var round = 0; round < 8; round++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (until != null && until.evaluate().isNotEmpty) return;
  }
  for (var frame = 0; frame < 200; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (until != null && until.evaluate().isNotEmpty) return;
  }
}

class _Host {
  _Host(this.root, this.server);

  final Directory root;
  final HttpServer server;
  final _sockets = <WebSocket>[];
  String? secure;
  bool _closed = false;

  static Future<_Host> start() async {
    final root = await Directory.systemTemp.createTemp('n1-tap-capture-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final host = _Host(root, server);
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
      switch (call.method) {
        case 'initialize':
          return <String, Object?>{
            'platform': 'android',
            'notificationPermission': true,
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
            for (var seq = after + 1; seq <= _history; seq++)
              {
                'conversationId': _direct,
                'messageId': '$_direct-$seq',
                'seq': seq,
                'senderId': 'ai-1',
                'kind': 'text',
                'body': {'text': '历史消息 $seq', 'source': 's2'},
                'sentAt': '2026-12-19T00:00:00Z',
              },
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
