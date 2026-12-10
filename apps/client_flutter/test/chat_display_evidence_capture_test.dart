import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

/// Before/after evidence for showing who a direct chat is with (avatar, peer
/// name, private remark, persona card name). This file is evidence tooling,
/// not a normal test: without its `--dart-define` values it skips, so an
/// ordinary `flutter test` run stays green.
///
/// The screens are the real `ConversationList` / `ChatPane` driven by a real
/// `ClientRuntime` against a scripted local host that answers the
/// conversation lists, the friends list, the own-AI directory and one persona
/// card. The file only uses APIs that exist on the baseline tree, so the very
/// same script runs in a pristine `main` checkout for the `before` images.
///
/// Run with:
///   flutter test --no-pub test/chat_display_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=`apps/client_flutter/evidence/chat-display` \
///     --dart-define=CAPTURE_CJK_FONT=`cjk.ttf` \
///     --dart-define=CAPTURE_ICON_FONT=`materialicons-regular.otf`
///
/// Every scenario is captured in one run; `CAPTURE_SCENARIOS` (a comma
/// separated list in the process environment) narrows the set.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _channel = MethodChannel('jingyu/platform');
const _friendChat = 'direct-friend';
const _aiChat = 'direct-ai';
const _remark = '老林';

const _names = <String, String>{
  'list': 'chat-list.png',
  'friend-header': 'friend-chat-header.png',
  'ai-header': 'ai-chat-header.png',
  'remark-dialog': 'friend-remark-editor.png',
  'remark-saved': 'friend-remark-saved.png',
};

/// Family the CJK capture font is registered under. The headless test engine
/// keeps its own placeholder font in the default family, so a dialog title
/// could resolve to it; naming the family removes that ambiguity without
/// changing any size, weight or colour of the app theme.
const _captureFontFamily = 'CaptureCJK';

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

/// The real light app theme, with the capture font named for every text role.
ThemeData _captureTheme() {
  final ThemeData theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
    dialogTheme: theme.dialogTheme.copyWith(
      titleTextStyle: theme.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
      contentTextStyle: theme.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final List<String> scenarios = (Platform.environment['CAPTURE_SCENARIOS'] ??
          'list,friend-header,ai-header,remark-dialog,remark-saved')
      .split(',')
      .where((String name) => _names.containsKey(name))
      .toList();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync() ||
      scenarios.isEmpty) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  for (final String scenario in scenarios) {
    testWidgets('capture $_mode/$scenario', (tester) async {
      await _capture(tester, scenario);
    });
  }
}

Future<void> _capture(WidgetTester tester, String scenario) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final runtime = ClientRuntime();
  final boundary = GlobalKey();
  addTearDown(runtime.dispose);
  late final _CaptureHost host;
  void step(String label) => debugPrint('capture $_mode/$scenario: $label');
  // Every real socket/file operation runs in the real async zone; the
  // widget zone only pumps frames.
  await tester.runAsync(() async {
    step('host start');
    host = await _CaptureHost.start();
    step('initialize');
    await runtime.initialize();
    runtime.reconnect?.cancel();
    // The first refresh runs in the background; the own-AI directory and the
    // peer names can only be read once the session is online.
    final DateTime onlineDeadline = DateTime.now().add(
      const Duration(seconds: 20),
    );
    while (!runtime.online && DateTime.now().isBefore(onlineDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    step('load own AI');
    await runtime.loadOwnAi();
    expect(runtime.ownAiAccounts, isNotEmpty, reason: '${runtime.error}');
    // The first call joins a refresh that may still be running; the second
    // one always starts a refresh that re-reads the peer names.
    step('refresh 1');
    await runtime.refreshConversations();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    step('refresh 2');
    await runtime.refreshConversations();
    if (scenario != 'list') {
      step('select');
      await runtime.selectConversation(
        scenario == 'ai-header' ? _aiChat : _friendChat,
      );
    }
    step('runtime ready (error=${runtime.error})');
  });
  expect(runtime.authenticated, isTrue, reason: '${runtime.error}');
  expect(runtime.online, isTrue, reason: '${runtime.error}');

  step('pump widget');
  // The boundary sits above the app so a dialog opened from the header is
  // part of the captured image.
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _captureTheme(),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: runtime,
            builder: (_, _) => scenario == 'list'
                ? ConversationList(model: runtime, onSelected: (_) {})
                : ChatPane(model: runtime, onBack: () {}),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);

  // The remark editor and the saved remark exist only on the changed tree.
  // On the baseline the same scenario captures the plain friend header.
  final remarkEntry = find.byKey(const Key('open-peer-remark'));
  if (scenario == 'remark-dialog' && remarkEntry.evaluate().isNotEmpty) {
    await tester.tap(remarkEntry);
    await _settle(tester);
  }
  if (scenario == 'remark-saved' && remarkEntry.evaluate().isNotEmpty) {
    await tester.tap(remarkEntry);
    await _settle(tester);
    await tester.enterText(
      find.byKey(const Key('peer-remark-input')),
      _remark,
    );
    await tester.tap(find.byKey(const Key('peer-remark-save')));
    await _settle(tester);
  }
  step('settled');
  runtime.notifyListeners();
  await _settle(tester);

  step('render');
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390.0, 844.0));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/${_names[scenario]}');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );

  step('written');
  await tester.pumpWidget(const SizedBox.shrink());
  runtime.dispose();
  step('closing host');
  // Real socket and file teardown must run in the real async zone too.
  await tester.runAsync(host.close);
  step('closed');
  expect(tester.takeException(), isNull);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  // Advance a fixed span of animation time so route and entrance transitions
  // are over; a captured frame never shows a half-faded dialog.
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// A scripted loopback host: two direct chats (one friend, one own AI), the
/// friends list, the own-AI directory and one persona card.
class _CaptureHost {
  _CaptureHost(this.root, this.server);
  final Directory root;
  final HttpServer server;
  final List<WebSocket> _sockets = <WebSocket>[];
  String? secure;
  String get origin => 'http://127.0.0.1:${server.port}';

  static Future<_CaptureHost> start() async {
    final host = _CaptureHost(
      await Directory.systemTemp.createTemp('jingyu-chat-display-capture-'),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return <String, Object?>{};
            case 'getDataDirectory':
              return host.root.path;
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
            default:
              return null;
          }
        });
    host.secure = jsonEncode({
      'host': host.origin,
      'accountId': 'alice',
      'deviceId': 'phone',
      'accessToken': 'access',
      'refreshToken': 'refresh',
      'onboarded': true,
    });
    host.server.listen(host.serve);
    return host;
  }

  Future<void> close() async {
    // The client sockets are already gone with the disposed runtime; the
    // forced server close below tears down whatever is still open.
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
    await server.close(force: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // A snapshot write of the disposed runtime can still hold the directory.
    }
  }

  Future<void> reply(HttpRequest r, Object? body, {int status = 200}) async {
    r.response.statusCode = status;
    r.response.headers.contentType = ContentType.json;
    r.response.write(jsonEncode(body));
    await r.response.close();
  }

  Future<void> serve(HttpRequest request) async {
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
                at: DateTime.utc(2026, 12, 10),
                serverTime: DateTime.utc(2026, 12, 10),
                hostVersion: 'capture',
              ),
            ),
          );
        }
      });
      return;
    }
    await request.drain<void>();
    final String path = request.uri.path;
    if (path == Routes.hostInfo) {
      await reply(request, {'error': 'forbidden'}, status: 403);
    } else if (path == Routes.conversations) {
      await reply(request, {'conversations': <Object?>[]});
    } else if (path == Routes.directConversations) {
      await reply(request, {
        'conversations': [
          {
            'id': _friendChat,
            'kind': 'direct',
            'accountLow': 'alice',
            'accountHigh': 'bob',
            'createdAt': '2026-12-01T00:00:00.000Z',
          },
          {
            'id': _aiChat,
            'kind': 'direct',
            'accountLow': 'ai-1',
            'accountHigh': 'alice',
            'createdAt': '2026-12-02T00:00:00.000Z',
          },
        ],
      });
    } else if (path == Routes.friends) {
      await reply(request, [
        {'accountId': 'bob', 'displayName': '林雾', 'state': 'friends'},
      ]);
    } else if (path == Routes.ownAiAccounts) {
      await reply(request, [
        {'accountId': 'ai-1', 'displayName': '小鲸账户', 'disabled': false},
      ]);
    } else if (path == Routes.aiProfileRegister) {
      await reply(request, {
        'profileId': 'profile-1',
        'accountId': 'ai-1',
        'ownerAccountId': 'alice',
      });
    } else if (path == '/api/v1/ai-profiles/profile-1/persona') {
      await reply(request, {
        'aiId': 'profile-1',
        'version': 3,
        'locked': false,
        'layers': {
          'p0': {'name': '米粒', 'role': '朋友'},
          'p1': {'style': '温和'},
          'p2': {'mood': '平静'},
        },
      });
    } else if (path.endsWith('/sync')) {
      final int after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
      await reply(request, {
        'messages': [
          for (final Map<String, Object?> row in _rows(path))
            if ((row['seq'] as int) > after) row,
        ],
        'hasMore': false,
      });
    } else if (path.endsWith('/ack')) {
      await reply(request, <String, Object?>{});
    } else {
      await reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  List<Map<String, Object?>> _rows(String path) => path.contains(_friendChat)
      ? <Map<String, Object?>>[
          {
            'conversationId': _friendChat,
            'messageId': 'f-1',
            'seq': 1,
            'senderId': 'bob',
            'kind': MessageKind.text.wire,
            'body': {'text': '周六的展我买到票了！'},
            'sentAt': '2026-12-10T01:00:00Z',
          },
          {
            'conversationId': _friendChat,
            'messageId': 'f-2',
            'seq': 2,
            'senderId': 'alice',
            'kind': MessageKind.text.wire,
            'body': {'text': '太好了，几点集合？'},
            'sentAt': '2026-12-10T01:01:00Z',
          },
        ]
      : <Map<String, Object?>>[
          {
            'conversationId': _aiChat,
            'messageId': 'a-1',
            'seq': 1,
            'senderId': 'ai-1',
            'kind': MessageKind.text.wire,
            'body': {'text': '明早有雨，出门记得带伞。'},
            'sentAt': '2026-12-10T02:00:00Z',
          },
          {
            'conversationId': _aiChat,
            'messageId': 'a-2',
            'seq': 2,
            'senderId': 'alice',
            'kind': MessageKind.text.wire,
            'body': {'text': '好的，谢谢提醒。'},
            'sentAt': '2026-12-10T02:01:00Z',
          },
        ];
}
