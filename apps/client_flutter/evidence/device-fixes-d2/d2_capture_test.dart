// D2 Before/After 捕获驱动：同一份文件在基线（修复前）与修复后工作树各跑一次。
//
// 运行（apps/client_flutter 下）：
// flutter test --no-pub --reporter expanded evidence/device-fixes-d2/d2_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<绝对 evidence/device-fixes-d2 目录> `
//   --dart-define=CAPTURE_PHASE=before|after `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'd2_capture_common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture D2 history send scroll', (tester) async {
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const phase = String.fromEnvironment('CAPTURE_PHASE');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (directory.isEmpty || phase.isEmpty) return;
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    await loadD2CaptureFonts(cjkPath: cjk, iconPath: icons);
    useD2CaptureViewport(tester);

    final model = D2CaptureModel();
    final boundary = GlobalKey();
    try {
      await tester.pumpWidget(
        buildD2CaptureApp(boundary: boundary, model: model),
      );
      await tester.pumpAndSettle();
      expect(find.text('Hello-final-30').hitTestable(), findsOneWidget);

      // Scroll into history exactly like the acceptance run.
      final list = find.descendant(
        of: find.byType(ChatPane),
        matching: find.byType(ListView),
      );
      await tester.drag(list, const Offset(0, 470));
      await tester.pumpAndSettle();
      expect(find.text('Hello-final-30').hitTestable(), findsNothing);
      await captureD2Boundary(
        tester,
        boundary,
        directory,
        'd2-$phase-1-history-before-send-392x800-light.png',
      );

      await tester.enterText(
        find.byKey(const Key('composer')),
        'Hello-final-31',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      // The canonical row is merged by a later sync, mirroring the runtime.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      await captureD2Boundary(
        tester,
        boundary,
        directory,
        'd2-$phase-2-after-send-392x800-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
