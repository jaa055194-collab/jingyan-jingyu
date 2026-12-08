// Evidence capture driver for the configurable context-turns change.
//
// Renders the REAL `AndroidPrivateAiScreen` (no mockup) at 390x844, DPR1,
// light theme, with a synthetic in-memory port. Golden PNGs are written next
// to this file. Baseline-compatible: it only references port members that
// already exist on main a286c53, so the same driver produces the BEFORE frame
// in a baseline checkout and the AFTER frame in this branch.
//
//   # AFTER (this branch):
//   flutter test --update-goldens --dart-define=CONTEXT_AFTER=true \
//     evidence/context-unbounded/capture_test.dart
//   # BEFORE (baseline main a286c53 checkout):
//   flutter test --update-goldens \
//     evidence/context-unbounded/capture_test.dart
//
// The captured frame is the empty-state chat screen, whose visible privacy
// disclosure is exactly the user-visible copy this ticket changed (fixed
// "最近最多 5 轮" wording → configurable "上下文轮数" wording).
//
// Known limitation (probed, see README): in headless flutter_tester, paragraphs
// inside AlertDialog/DialogRoute render CJK as notdef boxes with this font
// harness, while identical styles render correctly on the main screen. Dialog
// frames are therefore not captured as evidence; the dialog copy is covered by
// widget assertions in test/android_private_ai_screen_test.dart.
//
// Fake/synthetic data only; no host, provider, credential or device is touched.
import 'dart:io';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Baseline-compatible fake port: only overrides members that exist on main
/// a286c53 (no `contextTurns` override), so the driver compiles on both sides.
class _CaptureChat extends AndroidPrivateAiChatPort {
  @override
  String get aiName => '潮汐';
  @override
  bool get isCurrent => true;
  @override
  bool get busy => false;
  @override
  bool get online => true;
  @override
  bool get initialized => true;
  @override
  String? get model => 'synthetic-chat';
  @override
  String? get endpoint => 'https://model.example.test/v1/chat/completions';
  @override
  String? get personaName => '潮汐';
  @override
  String? get personaText => '温柔但有边界，回答自然、简洁。';
  @override
  int? get personaVersion => 7;
  @override
  String? get notice => null;
  @override
  bool get keyConfigured => true;
  @override
  bool get syncEnabled => false;
  @override
  List<PrivateAiExchange> get exchanges => const [];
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

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final bytes = font.readAsBytesSync();
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')
          ..addFont(
            Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
          ))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
  }
}

void main() {
  const after = bool.fromEnvironment('CONTEXT_AFTER');
  const tag = after ? 'after' : 'before';
  testWidgets('context-turns disclosure $tag 390x844 light', (tester) async {
    await _loadFont();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final chat = _CaptureChat();
    addTearDown(chat.dispose);
    const imageKey = Key('context-capture');
    await tester.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: AndroidPrivateAiScreen(chat: chat),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('main-$tag-390x844-light.png'),
    );
    expect(tester.takeException(), isNull);
  });
}
