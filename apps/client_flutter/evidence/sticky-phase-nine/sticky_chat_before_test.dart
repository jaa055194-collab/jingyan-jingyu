// CR-12 Before：canonical owner↔own-AI 单聊顶部没有便利贴 banner。
//
// 在 baseline-main（e0ba51d，tree 669bef16）中运行。与 After 驱动使用同一
// 合成会话、同两条消息、同一 390×844 DPR1 浅色应用主题；本驱动只 import
// 基线已存在的公开 API。

import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sticky_capture_common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture baseline canonical owner-AI chat top', (tester) async {
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (directory.isEmpty) return;
    await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
    useCaptureViewport(tester);

    final fixture = CaptureConnection(includeSticky: false);
    final runtime = CaptureRuntime(fixture: fixture);
    final boundary = GlobalKey();
    addTearDown(runtime.dispose);
    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: runtime),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureConversationTitle).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsOneWidget);
      expect(find.text(captureConversationTitle), findsWidgets);
      expect(
        find.byKey(const Key('chat-sticky-banner')),
        findsNothing,
        reason: 'baseline has no CR-12 chat banner',
      );
      expect(find.text(captureNoteText), findsNothing);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'before-chat-canonical-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
