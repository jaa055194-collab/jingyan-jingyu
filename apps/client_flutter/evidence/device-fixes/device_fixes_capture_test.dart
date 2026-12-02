// Real headless Flutter captures for the three real-device fixes (D1/D2/D3).
//
// The same file is run twice: once on the baseline tree (CAPTURE_PHASE=before,
// tree a018056 == main 1a183ad) and once on the fixed tree
// (CAPTURE_PHASE=after). Every PNG is an actual `flutter_tester` render of the
// production widgets (MomentsScreen / ChatPane) with injected synthetic data;
// nothing is retouched. Viewport 392x800 logical px (the real-device
// 1176x2400 @480dpi viewport), DPR 1, light app theme, text scale 1.0.
//
// Run from apps/client_flutter:
//   flutter test --no-pub evidence/device-fixes/device_fixes_capture_test.dart `
//     --dart-define=CAPTURE_PHASE=before|after `
//     --dart-define=CAPTURE_OUT=<absolute evidence/device-fixes dir> `
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
//     --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:client_flutter/net/scheduled_messages_scope.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _phase = String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'after');
const _out = String.fromEnvironment('CAPTURE_OUT');
const _size = Size(392, 800);
final _now = DateTime.utc(2026, 12, 2, 4, 0);

/// Group chat whose header exposes every optional action, exactly the set the
/// real-device acceptance screenshot showed (群工具 / 定时 / 置顶 / 加成员 / 语音房).
class _GroupHeaderModel extends TestShellModel {
  _GroupHeaderModel() {
    connectedAccountId = 'account-devfix';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: 'QA-Group', kind: 'group'),
    ];
    selectedConversationId = 'g';
    messages = const [
      ShellMessage(id: 'm1', text: 'Hello-group', outgoing: true),
      ShellMessage(id: 'm2', text: 'Second-message', outgoing: true),
    ];
  }

  final operationsContext = Object();
  final transport = HostConnection(Uri.parse('http://127.0.0.1:1'), 'token');

  @override
  bool get canAddMembersToSelectedGroup => true;
  @override
  bool get supportsChatPins => true;
  @override
  Object? get messageOperationsContext => operationsContext;

  @override
  ScheduledMessagesScope? scheduledMessagesScope(String conversationId) =>
      conversationId == 'g'
      ? ScheduledMessagesScope(
          transport: transport,
          conversationId: conversationId,
          isCurrent: () => true,
          canContactHost: () => true,
        )
      : null;
}

/// Group chat with a scrollable history so the newest-edge behaviour is visible.
class _SendScrollModel extends TestShellModel {
  _SendScrollModel() {
    connectedAccountId = 'account-devfix';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: 'QA-Group', kind: 'group'),
    ];
    selectedConversationId = 'g';
    messages = [
      for (var i = 1; i <= 24; i++)
        ShellMessage(
          id: 'h$i',
          text: '历史消息 $i',
          outgoing: i.isEven,
          sentAt: _now.subtract(Duration(minutes: 30 - i)),
        ),
    ];
  }
}

Future<MomentFeed> _emptyFeed({
  int? afterSeq,
  int limit = 20,
  String? topic,
}) async => MomentFeed(moments: const [], hasMore: false, nextAfterSeq: null);

Future<Moment> _neverPublish({
  required String text,
  required MomentVisibility visibility,
  required List<String> topics,
}) async => throw UnimplementedError();

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
  for (final (family, path) in [
    ('Roboto', cjk),
    ('Ahem', cjk),
    ('MaterialIcons', icons),
  ]) {
    await (FontLoader(family)..addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        ))
        .load();
  }
}

/// Bounded settle: let real event-loop futures (async loaders) progress and
/// pump a few frames, without waiting for an animation that never ends.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture D1/D2/D3 ($_phase)', (tester) async {
    if (_out.isEmpty) return; // ordinary `flutter test` runs produce nothing.
    await _loadFonts();
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final boundary = GlobalKey();
    Widget host(Widget home) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      builder: (context, child) =>
          RepaintBoundary(key: boundary, child: child!),
      home: home,
    );

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final png = await tester.runAsync(() async {
        final image = await render.toImage();
        try {
          expect((image.width, image.height), (392, 800));
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      });
      File('$_out/$name').writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    }

    // ---- D1: moments tab on a first session (unbound vs bound) -------------
    await tester.pumpWidget(
      host(
        _phase == 'before'
            ? const Scaffold(body: MomentsScreen())
            : Scaffold(
                body: MomentsScreen(
                  loadFeed: _emptyFeed,
                  publish: _neverPublish,
                  myAccountId: 'account-devfix',
                ),
              ),
      ),
    );
    await _settle(tester);
    await capture('d1-moments-$_phase-392x800-light.png');

    // ---- D3: group chat header on a narrow viewport ------------------------
    final headerModel = _GroupHeaderModel();
    await tester.pumpWidget(
      host(
        Scaffold(
          body: ListenableBuilder(
            listenable: headerModel,
            builder: (_, _) => ChatPane(
              model: headerModel,
              onBack: () {},
              onOpenVoiceRoom: (context, conversationId) async {},
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    await capture('d3-group-header-$_phase-392x800-light.png');

    // ---- D2: send while reading older history ------------------------------
    final sendModel = _SendScrollModel();
    await tester.pumpWidget(
      host(
        Scaffold(
          body: ListenableBuilder(
            listenable: sendModel,
            builder: (_, _) => ChatPane(
              model: sendModel,
              onOpenVoiceRoom: (context, id) async {},
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    // Read back into history, as a user does before sending one more message.
    final messageList = find.descendant(
      of: find.byType(ChatPane),
      matching: find.byType(ListView),
    );
    await tester.drag(messageList, const Offset(0, 470));
    await _settle(tester);
    // Send through the real composer and send button (this is what arms the
    // fixed pane's own-send reveal; a direct model call would not).
    await tester.enterText(find.byKey(const Key('composer')), 'Third-message');
    await _settle(tester);
    await tester.tap(find.byTooltip('发送'));
    await _settle(tester);
    await capture('d2-chat-after-send-$_phase-392x800-light.png');
  });
}
