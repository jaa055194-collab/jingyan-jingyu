import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/app_theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// One boundary wraps the whole app, so dialogs and menus pushed into the root
/// overlay are part of the captured pixels too.
const unifyChatCaptureKey = Key('unify-chat-capture');

typedef UnifyChatCapture = Future<void> Function(String name);

const _captureFontFamily = 'UnifyChatCaptureCJK';

Future<void> loadUnifyChatCaptureFonts({
  required String cjkPath,
  required String iconPath,
}) async {
  expect(cjkPath, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
  expect(iconPath, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
  final cjk = File(cjkPath).readAsBytesSync();
  final icons = File(iconPath).readAsBytesSync();
  for (final family in [_captureFontFamily, 'Roboto', 'Ahem', 'FlutterTest']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjk)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(icons)))).load();
}

ThemeData _captureTheme() {
  final base = buildAppTheme(Brightness.light);
  final text = base.textTheme.apply(fontFamily: _captureFontFamily);
  return base.copyWith(
    textTheme: text,
    primaryTextTheme: text,
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: text.titleLarge,
      contentTextStyle: text.bodyMedium?.copyWith(
        color: base.dialogTheme.contentTextStyle?.color,
      ),
    ),
  );
}

/// Production light theme, 390x844 canvas, boundary outside MaterialApp.
Widget buildUnifyChatCaptureApp(Widget home) => RepaintBoundary(
  key: unifyChatCaptureKey,
  child: MaterialApp(
    // Each scenario gets a fresh Navigator, so a dialog from the previous
    // capture cannot linger over the next screen's tap targets.
    key: UniqueKey(),
    debugShowCheckedModeBanner: false,
    theme: _captureTheme(),
    home: home,
  ),
);

void useUnifyChatCaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// Puts the top edge of [finder] at the top of the list viewport.
Future<void> revealUnifyChatRow(WidgetTester tester, Finder finder) async {
  final context = tester.element(finder);
  await Scrollable.ensureVisible(
    context,
    alignment: 0,
    duration: Duration.zero,
  );
  await tester.pumpAndSettle();
}

/// A focused fake of the local-direct port used by the two model-settings
/// screenshots. It never touches the host, keychain or network.
class UnifyChatCapturePort extends AndroidPrivateAiChatPort {
  UnifyChatCapturePort({this.online = true});

  @override
  String get aiName => '琉璃鲸';
  @override
  bool isCurrent = true;
  @override
  bool busy = false;
  @override
  bool online;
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
  List<PrivateAiExchange> exchanges = const [
    (user: '早上好', assistant: '早上好，今天想聊点什么？', seq: null),
  ];

  @override
  Future<bool> loadHostProfile() async => true;
  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async => true;
  @override
  Future<bool> send(String text) async => true;
  @override
  Future<void> setSyncEnabled(bool enabled) async {}
  @override
  Future<void> sync() async {}
}
