// 形象创建接口 Before/After 捕获驱动：同一份文件在基线（修复前）与修复后工作树
// 各跑一次，走真实的 ClientRuntime + 假宿主。
//
// 运行（apps/client_flutter 下）：
// flutter test --no-pub --reporter expanded evidence/device-fixes-avatar/avatar_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<绝对 evidence/device-fixes-avatar 目录> `
//   --dart-define=CAPTURE_PHASE=before|after `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'avatar_capture_common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The widget-test binding otherwise stubs every HttpClient call with a 400;
  // this capture deliberately drives the real ClientRuntime over loopback HTTP.
  HttpOverrides.global = null;

  testWidgets('capture onboarding avatar creation', (tester) async {
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const phase = String.fromEnvironment('CAPTURE_PHASE');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (directory.isEmpty || phase.isEmpty) return;
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    await loadAvatarCaptureFonts(cjkPath: cjk, iconPath: icons);
    useAvatarCaptureViewport(tester);

    late AvatarCaptureHost host;
    late ClientRuntime runtime;
    await tester.runAsync(() async {
      host = await AvatarCaptureHost.start();
      runtime = await host.open();
    });
    expect(runtime.authenticated, isTrue, reason: 'fake host must sign in');

    final boundary = GlobalKey();
    try {
      await tester.pumpWidget(
        buildAvatarCaptureApp(boundary: boundary, model: runtime),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择你的形象'), findsOneWidget);
      await captureAvatarBoundary(
        tester,
        boundary,
        directory,
        'avatar-$phase-1-character-step-392x800-light.png',
      );

      // Tap inside runAsync so the real HTTP create+enable of the production
      // runtime runs in the real async zone instead of the widget-test fake one.
      await tester.runAsync(() async {
        await tester.tap(find.text('下一步'));
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (!runtime.busy) break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pumpAndSettle();

      await captureAvatarBoundary(
        tester,
        boundary,
        directory,
        'avatar-$phase-2-after-next-392x800-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
