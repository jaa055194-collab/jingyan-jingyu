import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The fake deliberately avoids @override on the new streaming members so the
/// same capture harness also compiles against the pre-change baseline: the old
/// screen simply never reads them, which is exactly the before/after contrast.
class _Chat extends AndroidPrivateAiChatPort {
  @override
  String get aiName => '琉璃鲸';
  @override
  bool isCurrent = true;
  @override
  bool busy = false;
  @override
  bool online = true;
  @override
  bool initialized = true;
  @override
  String? model = 'reef/chat-v3';
  @override
  String? endpoint = 'https://model.example.test/v1/chat/completions';
  @override
  String? personaName = '潮汐';
  @override
  String? personaText = '温和地倾听，回答保持简短。';
  @override
  int? personaVersion = 7;
  @override
  String? notice;
  @override
  bool keyConfigured = true;
  @override
  bool syncEnabled = false;
  @override
  List<PrivateAiExchange> exchanges = [
    (user: '早上好', assistant: '早上好，今天想聊点什么？', seq: null),
  ];

  // ignore: annotate_overrides
  bool streamEnabled = false;
  // ignore: annotate_overrides
  String? pendingUserText;
  // ignore: annotate_overrides
  String pendingAssistantText = '';
  final pendingSend = Completer<bool>();
  final streamChoices = <bool>[];

  void changed() => notifyListeners();

  // ignore: annotate_overrides
  Future<void> setStreamEnabled(bool enabled) async {
    streamChoices.add(enabled);
    streamEnabled = enabled;
    changed();
  }

  @override
  Future<bool> send(String text) async {
    busy = true;
    pendingUserText = text;
    pendingAssistantText = '我在听，';
    streamEnabled = true;
    changed();
    return pendingSend.future;
  }

  @override
  Future<bool> loadHostProfile() async => true;
  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async => true;
  @override
  Future<void> setSyncEnabled(bool enabled) async {}
  @override
  Future<void> sync() async {}
}

void main() {
  testWidgets('capture private AI chat streaming before/after states', (
    tester,
  ) async {
    const before = bool.fromEnvironment('CAPTURE_BEFORE');
    const output = String.fromEnvironment('CAPTURE_OUTPUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    for (final (family, font) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(data)))).load();
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final chat = _Chat();
    final boundary = GlobalKey();
    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      final paint =
          boundary.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final bytes = (await tester.runAsync(() async {
        final image = await paint.toImage();
        try {
          expect((image.width, image.height), (390, 844));
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      }))!;
      File('$output/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    }

    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          // The boundary wraps the whole app: popup menus and dialogs are
          // pushed into the root overlay, not into the chat screen's subtree.
          child: MaterialApp(
            theme: ThemeData(
              colorScheme: ColorScheme.fromSeed(
                seedColor: const Color(0xff16776e),
              ),
            ),
            home: AndroidPrivateAiScreen(chat: chat),
          ),
        ),
      );
      await tester.pump();

      // Bounded frames only: the in-flight send keeps an indeterminate
      // progress indicator alive, so pumpAndSettle would never finish.
      Future<void> frames() async {
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      await tester.tap(find.byKey(const Key('private-ai-menu')));
      await frames();
      expect(
        find.byKey(const Key('private-ai-streaming-settings')),
        before ? findsNothing : findsOneWidget,
      );
      await capture(before ? 'before-menu' : 'after-menu');

      if (!before) {
        await tester.tap(find.byKey(const Key('private-ai-streaming-settings')));
        await frames();
        expect(find.text('AI 流式回答'), findsOneWidget);
        await tester.tap(find.byKey(const Key('private-ai-streaming-switch')));
        await frames();
        expect(chat.streamChoices, [true]);
        await capture('after-streaming-settings');
        await tester.tap(find.text('关闭'));
        await frames();
      } else {
        await tester.tapAt(const Offset(12, 500));
        await frames();
      }

      // Same send in both revisions: one settled exchange plus a reply that is
      // still on its way. The baseline keeps the composer outcome invisible;
      // the new build shows the turn and the streamed partial answer.
      await tester.enterText(
        find.byKey(const Key('private-ai-draft')),
        '今天有点累，想听你说说话',
      );
      await frames();
      await tester.tap(find.byKey(const Key('private-ai-send')));
      await frames();
      expect(
        find.byKey(const Key('private-ai-pending-hint')),
        before ? findsNothing : findsOneWidget,
      );
      await capture(before ? 'before-waiting' : 'after-streaming');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      chat.dispose();
    }
  });
}
