import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture;
import 'ui_test.dart' show TestShellModel;

/// The chat list keys every row by its id, so two rows with one id break the
/// sliver's child order as soon as the list shifts (a new message at the
/// newest edge). A queued attachment reaches the outbox under its own local
/// id, so the outbox row and the not-yet-retired pending row used to render
/// together. This test drives a real `ClientRuntime` through that hand-over
/// against a scripted host and renders the real `ChatPane` with what the
/// runtime returns at each step.
///
/// The same flow is the evidence capture: with its `--dart-define` values it
/// also writes a before/after screenshot of the hand-over window; without
/// them only the regression test runs.
///
/// Run the capture with:
///   flutter test --no-pub test/red_screen_handoff_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=`apps/client_flutter/evidence/red-screen` \
///     --dart-define=CAPTURE_CJK_FONT=`cjk.ttf` \
///     --dart-define=CAPTURE_ICON_FONT=`materialicons-regular.otf`
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _group = 'offline-image-group';
const _imageBytes = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

/// Messages that arrive at the newest edge while the attachment is still in
/// the hand-over window; they shift every row's index by two, which is what
/// leaves the two rows with one key out of order.
const _incoming = <ShellMessage>[
  ShellMessage(id: 'incoming-1', text: '收到一张新图片', outgoing: false),
  ShellMessage(id: 'incoming-2', text: '我这边也发一张', outgoing: true),
];

/// Family the CJK capture font is registered under, as in the other evidence
/// captures, so text never resolves to the headless engine's placeholder.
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

ThemeData _captureTheme() {
  final ThemeData theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final capture = _mode.isNotEmpty &&
      _directory.isNotEmpty &&
      _cjk.isNotEmpty &&
      _icons.isNotEmpty &&
      File(_cjk).existsSync() &&
      File(_icons).existsSync();
  if (capture) setUpAll(_loadFonts);

  testWidgets('a queued attachment hand-over keeps the message list whole', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final snapshots = await _handoffSnapshots(tester);
    final model = _SnapshotModel(snapshots.offline);
    await _pumpPane(tester, model, GlobalKey(), capture: false);

    model.messages = snapshots.handoff;
    model.notifyListeners();
    await _settle(tester);

    model.messages = [...snapshots.handoff, ..._incoming];
    model.notifyListeners();
    await _settle(tester);

    expect(tester.takeException(), isNull);
  });

  if (capture) {
    testWidgets('capture $_mode/handoff', (tester) async {
      // The reporting device's screen: 1096x2560 physical pixels at 2.66x.
      tester.view.physicalSize = const Size(1096, 2560);
      tester.view.devicePixelRatio = 1096 / 412;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final snapshots = await _handoffSnapshots(tester);
      final ids = snapshots.handoff.map((row) => row.id).toList();
      debugPrint('capture $_mode/handoff ids: $ids');

      final boundary = GlobalKey();
      final model = _SnapshotModel(snapshots.offline);
      await _pumpPane(tester, model, boundary, capture: true);

      model.messages = snapshots.handoff;
      model.notifyListeners();
      await _settle(tester);

      model.messages = [...snapshots.handoff, ..._incoming];
      model.notifyListeners();
      await _settle(tester);

      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        // Physical pixels, so the capture matches the device screenshot.
        final image = await render.toImage(pixelRatio: 1096 / 412);
        try {
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      });
      final file = File('$_directory/$_mode/handoff.png');
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      debugPrint('capture $_mode/handoff written: ${file.path}');
      debugPrint('capture $_mode/handoff exception: ${tester.takeException()}');
    });
  }
}

/// The pane's view model for one captured snapshot.
class _SnapshotModel extends TestShellModel {
  _SnapshotModel(List<ShellMessage> snapshot) {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    themeMode = ThemeMode.light;
    conversations = const [
      ShellConversation(id: _group, title: 'Group', kind: 'group'),
    ];
    selectedConversationId = _group;
    messages = snapshot;
  }
}

/// What the pane would build before and during the hand-over window.
class _HandoffSnapshots {
  _HandoffSnapshots(this.offline, this.handoff);
  final List<ShellMessage> offline;
  final List<ShellMessage> handoff;
}

/// Runs a real runtime: queue one image while offline, reconnect, and take
/// what `messages` returns before the hand-over and at its checkpoint.
Future<_HandoffSnapshots> _handoffSnapshots(WidgetTester tester) async {
  final runtime = ClientRuntime();
  addTearDown(runtime.dispose);
  late final _Host host;
  List<ShellMessage>? offline;
  List<ShellMessage>? handoff;

  // Every real socket/file operation runs in the real async zone; the widget
  // zone only pumps frames.
  await tester.runAsync(() async {
    host = await _Host.start();
    await host.usePicker('photo.png');
    await runtime.initialize().timeout(const Duration(seconds: 30));
    runtime.reconnect?.cancel();
    await runtime.refreshConversations().timeout(const Duration(seconds: 30));
    expect(runtime.authenticated, isTrue, reason: '${runtime.error}');
    await runtime
        .selectConversation(_group)
        .timeout(const Duration(seconds: 30));
    await runtime.setAiConsent(true).timeout(const Duration(seconds: 30));

    host.online = false;
    await runtime.refreshConversations().timeout(const Duration(seconds: 30));
    expect(runtime.online, isFalse);
    await runtime.attachFile('image').timeout(const Duration(seconds: 30));
    await runtime.sendSelectedAttachment().timeout(
      const Duration(seconds: 30),
    );
    expect(runtime.messages.last.status, '等待补传');
    offline = runtime.messages;

    final shell = ClientShellController(
      persistence: _HandoffPersistence(runtime.shell.persistence, () {
        // Only the real hand-over has the outbox row already; an earlier empty
        // checkpoint (start-up or a session reset) is not the window, and a
        // later one no longer has the pending row. Keep the first snapshot.
        if (handoff != null || runtime.shell.outbox.items.isEmpty) return;
        // The checkpoint that retires the pending row: the outbox row under
        // the same id already exists. Take what the pane would build now.
        handoff = runtime.messages;
      }),
      submit: (item) => runtime.connection!.submit(
        OutboxSubmission(item.conversationId, {
          'clientMsgId': item.clientMsgId,
          'kind': item.kind.wire,
          'body': item.body,
        }),
      ),
      requestSync: (_) async {},
    );
    await shell.initialize().timeout(const Duration(seconds: 30));
    runtime.shell = shell;

    host.online = true;
    await runtime.refreshConversations().timeout(const Duration(seconds: 60));
  });

  expect(offline, isNotNull);
  expect(handoff, isNotNull, reason: 'the hand-over checkpoint ran');
  return _HandoffSnapshots(offline!, handoff!);
}

Future<void> _pumpPane(
  WidgetTester tester,
  _SnapshotModel model,
  GlobalKey boundary, {
  required bool capture,
}) async {
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: capture ? _captureTheme() : buildAppTheme(Brightness.light),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (_, _) => ChatPane(model: model, onBack: () {}),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Wraps the runtime's persistence and runs [onHandoff] exactly when the
/// pending-attachment queue is checkpointed as empty.
class _HandoffPersistence implements ClientPersistence {
  _HandoffPersistence(this.delegate, this.onHandoff);

  final ClientPersistence delegate;
  final void Function() onHandoff;

  @override
  Future<Map<String, Object?>?> read() => delegate.read();

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    final section = snapshot['pendingAttachments'];
    if (section is Map && (section['items'] as List?)?.isEmpty == true) {
      onHandoff();
    }
    await delegate.write(snapshot);
  }
}

/// Synthetic host that can be switched offline without stopping its listener.
class _Host {
  _Host(this.fixture);
  final Fixture fixture;
  bool online = true;
  final chunks = <int>[];
  int messagePosts = 0;
  final submitted = <String, Object?>{};

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  /// Points the native picker channel at one synthetic image.
  Future<void> usePicker(String name) async {
    final file = File('${fixture.root.path}/$name');
    await file.writeAsBytes(_imageBytes);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      if (call.method == 'pickAttachment') {
        return {'path': file.path, 'name': name, 'temporary': true};
      }
      return switch (call.method) {
        'initialize' => <String, Object?>{},
        'getDataDirectory' => fixture.root.path,
        'readSession' => fixture.secure,
        'hasPin' => false,
        'storeSession' => null,
        'clearSession' => null,
        _ => null,
      };
    });
  }

  Future<void> serve(HttpRequest request) async {
    final body = request.method == 'POST' || request.method == 'PUT'
        ? await utf8.decoder.bind(request).join()
        : '';
    if (!online) {
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    final path = request.uri.path;
    if (request.method == 'GET') {
      if (path == Routes.hostInfo) {
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      }
      if (path == Routes.conversations) {
        return fixture.reply(request, {
          'conversations': [
            {'id': _group, 'name': 'Group', 'ownerAccountId': 'alice'},
          ],
        });
      }
      if (path == Routes.directConversations) {
        return fixture.reply(request, {'conversations': []});
      }
      if (path == '/api/v1/conversations/$_group/sync') {
        final after = int.parse(request.uri.queryParameters['afterSeq'] ?? '0');
        final rows = <Map<String, Object?>>[
          {
            'conversationId': _group,
            'messageId': 'history-1',
            'seq': 1,
            'senderId': 'alice',
            'kind': 'text',
            'body': {'text': '周六的展我买到票了！'},
            'sentAt': '2026-12-10T01:00:00Z',
          },
          {
            'conversationId': _group,
            'messageId': 'history-2',
            'seq': 2,
            'senderId': 'bob',
            'kind': 'text',
            'body': {'text': '太好了，几点集合？'},
            'sentAt': '2026-12-10T01:01:00Z',
          },
          if (messagePosts > 0)
            {
              'conversationId': _group,
              'messageId': 'server-message',
              'seq': 3,
              'senderId': 'alice',
              'kind': submitted['kind'],
              'body': submitted['body'],
              'sentAt': '2026-12-10T01:02:00Z',
            },
        ];
        return fixture.reply(request, {
          'messages': [
            for (final row in rows)
              if ((row['seq']! as int) > after) row,
          ],
          'hasMore': false,
        });
      }
    }
    if (request.method == 'POST' && path == Routes.attachmentUploads) {
      return fixture.reply(request, {'uploadId': 'upload-1', 'chunkSize': 4});
    }
    if (request.method == 'PUT' && path.contains('/uploads/upload-1/chunks/')) {
      final decoded = base64Decode(
        (jsonDecode(body) as Map)['dataBase64'] as String,
      );
      chunks.addAll(decoded);
      return fixture.reply(request, {
        'received': chunks.length,
        'nextChunk': int.parse(request.uri.pathSegments.last) + 1,
      });
    }
    if (request.method == 'POST' && path.endsWith('/complete')) {
      return fixture.reply(request, {
        'id': 'attachment-1',
        'size': chunks.length,
        'sha256': sha256.convert(chunks).toString(),
      });
    }
    if (request.method == 'POST' &&
        path == '/api/v1/conversations/$_group/messages') {
      messagePosts++;
      submitted.addAll((jsonDecode(body) as Map).cast<String, Object?>());
      return fixture.reply(request, {
        'duplicate': false,
        'message': {
          'conversationId': _group,
          'messageId': 'server-message',
          'seq': 3,
          'senderId': 'alice',
          'kind': submitted['kind'],
          'body': submitted['body'],
          'sentAt': '2026-12-10T01:02:00Z',
        },
      });
    }
    if (request.method == 'POST' && path.endsWith('/ack')) {
      final seq = (jsonDecode(body) as Map)['seq'];
      return fixture.reply(request, {'acknowledgedSeq': seq is int ? seq : 0});
    }
    if (request.method == 'DELETE') {
      return fixture.reply(request, {'removed': true});
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}
