import 'dart:async';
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

import 'runtime_auth_test.dart' show Fixture;

/// Before/after evidence for the latency P0 client work. This file is evidence
/// tooling, not a normal test: without its `--dart-define` values it skips, so
/// an ordinary `flutter test` run stays green.
///
/// Scenario `send` (P0-1): a one-on-one chat where the user taps send while the
/// host is still slow; the capture is taken while the send acknowledgement is
/// still pending, i.e. what the user sees right after tapping send.
///
/// Scenario `ai` (P0-3): the same chat; the host streams the AI reply while it
/// generates and only later publishes the canonical AI row. Two captures: one
/// while the reply is still arriving, one after the canonical row exists.
///
/// Run with:
///   flutter test --no-pub test/latency_p0_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_SCENARIO=send|ai \
///     --dart-define=CAPTURE_DIR=`apps/client_flutter/evidence/latency-p0` \
///     --dart-define=CAPTURE_CJK_FONT=`cjk.ttf` \
///     --dart-define=CAPTURE_ICON_FONT=`materialicons-regular.otf`
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _scenario = String.fromEnvironment('CAPTURE_SCENARIO');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _direct = 'direct-ai';
const _text = '在吗？帮我看看今天的安排';
const _replyPartOne = '我在看今天的安排';
const _replyPartTwo = '，稍等一下。';

/// The status a streamed AI reply preview carries. Only baseline-safe row
/// fields are inspected, so this file also runs against the pristine tree.
const _previewStatus = 'AI 正在回复';

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _scenario.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  if (_scenario == 'send') {
    testWidgets('capture the open chat right after tapping send', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(392, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final session = await _CaptureSession.start(tester);
      await session.send(_text);
      // The very next frame after the tap: this is what the user sees while the
      // host has not even received the send yet.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      debugPrint(
        'capture $_mode/send immediate rows='
        '${session.runtime.messages.map((row) => row.status).toList()}',
      );
      await session.capture('chat-after-send.png');

      // The host now holds the acknowledgement while it generates the reply.
      expect(
        await session.pumpUntil(() => session.host.submitArrived),
        isTrue,
        reason: 'the host never received the send (${session.runtime.error})',
      );
      await session.settle();
      await session.refreshFrame();
      expect(session.host.acknowledged, isFalse);
      debugPrint(
        'capture $_mode/send in-flight rows='
        '${session.runtime.messages.map((row) => row.status).toList()} '
        'queued=${session.runtime.queuedCount}',
      );
      await session.capture('chat-send-in-flight.png');
      await session.finish();
      expect(tester.takeException(), isNull);
    });
  }

  if (_scenario == 'ai') {
    testWidgets('capture the streamed AI reply and its canonical row', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(392, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final session = await _CaptureSession.start(tester, aiScenario: true);
      await session.send(_text);
      expect(
        await session.pumpUntil(() => session.host.submitArrived),
        isTrue,
        reason: 'the host never received the send (${session.runtime.error})',
      );
      // The user's own row is canonical in both trees before the first capture,
      // so the only difference in this pair is the AI reply preview. Only the
      // baseline-safe row fields are used here, so the same file runs in the
      // pristine tree.
      expect(
        await session.pumpUntil(
          () => session.runtime.messages.any(
            (row) => row.text == _text && row.status == '已发送',
          ),
        ),
        isTrue,
        reason: 'the sent row never became canonical '
            '(${session.runtime.error})',
      );
      await session.settle();
      await session.refreshFrame();
      debugPrint(
        'capture $_mode/ai preview rows='
        '${session.runtime.messages.where((row) => row.status == _previewStatus).length} '
        'sockets=${session.host.socketCount} '
        'deltas=${session.host.deltasSent}',
      );
      await session.capture('chat-ai-draft.png');
      await session.finish();
      expect(tester.takeException(), isNull);
    });
  }
}

class _CaptureSession {
  _CaptureSession(this.tester, this.host, this.runtime, this.boundary);

  final WidgetTester tester;
  final _CaptureHost host;
  final ClientRuntime runtime;
  final GlobalKey boundary;

  static Future<_CaptureSession> start(
    WidgetTester tester, {
    bool aiScenario = false,
  }) async {
    final boundary = GlobalKey();
    late final _CaptureHost host;
    final runtime = ClientRuntime();
    // Every real socket/file operation runs in the real async zone; the widget
    // zone only pumps frames.
    await tester.runAsync(() async {
      host = await _CaptureHost.start(aiScenario: aiScenario);
      await runtime.initialize();
      runtime.reconnect?.cancel();
      await runtime.refreshConversations();
      await runtime.selectConversation(_direct);
    });
    // Registered after the host's own teardown, so the runtime closes first.
    addTearDown(runtime.dispose);
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: RepaintBoundary(
            key: boundary,
            child: ListenableBuilder(
              listenable: runtime,
              builder: (_, _) => ChatPane(model: runtime),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    return _CaptureSession(tester, host, runtime, boundary);
  }

  Future<void> send(String text) async {
    await tester.enterText(find.byKey(const Key('composer')), text);
    await tester.pump();
    expect(runtime.draft, text);
    await tester.tap(find.byTooltip('发送'));
  }

  /// The send runs on real IO started from the widget zone, so real time and
  /// fake-zone pumping alternate until [condition] holds.
  Future<bool> pumpUntil(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
    }
    return condition();
  }

  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump();
    }
  }

  /// Stream frames and HTTP reads complete in the real async zone, while this
  /// harness only produces frames from the widget zone. One explicit
  /// notification makes the pane rebuild exactly what the runtime already
  /// holds; no state is changed by it.
  Future<void> refreshFrame() async {
    runtime.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
  }

  Future<void> capture(String name) async {
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        expect((image.width, image.height), (392.0, 800.0));
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    final file = File('$_directory/$_mode/$name');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  }

  /// Lets the held acknowledgement finish and closes everything the capture
  /// opened, so no timer outlives the test.
  Future<void> finish() async {
    host.releaseAck();
    await pumpUntil(() => !runtime.busy, timeout: const Duration(seconds: 5));
    await settle();
    await tester.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    host.closeSockets();
  }
}

class _CaptureHost {
  _CaptureHost(this.fixture, {required this.aiScenario});

  final Fixture fixture;
  final bool aiScenario;
  final _sockets = <WebSocket>[];
  final _holds = <Completer<void>>[];
  final _rows = <Map<String, Object?>>[
    {
      'conversationId': _direct,
      'messageId': 'history-1',
      'seq': 1,
      'senderId': 'ai-1',
      'kind': MessageKind.text.wire,
      'body': {'text': '我在。有什么需要我帮忙的吗？'},
      'sentAt': '2026-12-08T00:00:00Z',
    },
  ];
  bool submitArrived = false;
  bool acknowledged = false;
  int deltasSent = 0;

  int get socketCount => _sockets.length;

  static Future<_CaptureHost> start({required bool aiScenario}) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _CaptureHost(fixture, aiScenario: aiScenario);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  void closeSockets() {
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
  }

  void releaseAck() {
    for (final hold in _holds) {
      if (!hold.isCompleted) hold.complete();
    }
    _holds.clear();
  }

  void _sendRaw(String raw) {
    for (final socket in _sockets) {
      socket.add(raw);
      deltasSent++;
    }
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
                at: DateTime.utc(2026, 12, 8),
                serverTime: DateTime.utc(2026, 12, 8),
                hostVersion: 'capture',
              ),
            ),
          );
        }
      });
      return;
    }
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        return fixture.reply(request, {'conversations': []});
      case ('GET', Routes.directConversations):
        return fixture.reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        return fixture.reply(request, {
          'messages': [
            for (final row in _rows)
              if ((row['seq'] as int) > after) row,
          ],
          'hasMore': false,
        });
      case ('POST', '/api/v1/conversations/$_direct/messages'):
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        submitArrived = true;
        final row = {
          'conversationId': _direct,
          'messageId': 'own-${_rows.length + 1}',
          'seq': _rows.length + 1,
          'senderId': 'alice',
          'kind': body['kind'],
          'body': body['body'],
          'sentAt': '2026-12-08T00:00:30Z',
        };
        _rows.add(row);
        if (aiScenario) {
          // The reply streams while the host generates it; the canonical row is
          // published later, exactly like a streaming host.
          _sendRaw(_delta('reply-1', _replyPartOne));
          await Future<void>.delayed(const Duration(milliseconds: 60));
          _sendRaw(_delta('reply-1', _replyPartTwo));
          acknowledged = true;
          return fixture.reply(request, {
            'message': row,
            'duplicate': false,
          });
        }
        // A slow host: the acknowledgement stays pending while it works.
        final hold = Completer<void>();
        _holds.add(hold);
        await hold.future;
        acknowledged = true;
        return fixture.reply(request, {'message': row, 'duplicate': false});
      case ('POST', '/api/v1/conversations/$_direct/ack'):
        return fixture.reply(request, {});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  static String _delta(String requestId, String delta) => jsonEncode({
    'v': protocolVersion,
    'type': 'ai.reply.delta',
    'id': requestId,
    'at': DateTime.utc(2026, 12, 8).toIso8601String(),
    'payload': {
      'conversationId': _direct,
      'requestId': requestId,
      'senderId': 'ai-1',
      'delta': delta,
      'done': false,
    },
  });
}
