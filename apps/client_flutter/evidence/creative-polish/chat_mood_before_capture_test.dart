// CR-04 Before：canonical owner↔own-AI 单聊的头部下方没有「今日天气」常驻条。
//
// 运行于功能实现前的基线工作树（HEAD 7d8e8b4，树等于 upstream main d7fb89e5，
// 捕获时 `git status --porcelain` 只有 evidence/creative-polish 未跟踪文件）。
// 与 After 驱动使用同一 Capture fixture：合成账号/会话/消息、390x844 DPR1
// 浅色、生产 ChatPane。Before 不引用任何新类或新方法，因此也能在基线编译。
//
// 运行（apps/client_flutter 下）：
// flutter test --no-pub --reporter expanded evidence/creative-polish/chat_mood_before_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<绝对 evidence/creative-polish 目录> `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;
import 'mood_capture_common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'capture Before: canonical own-AI chat has no mood weather strip',
    (tester) async {
      const directory = String.fromEnvironment('CAPTURE_DIR');
      const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
      const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
      if (directory.isEmpty) return;
      expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
      expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
      await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
      useCaptureViewport(tester);

      final model = TestShellModel();
      configureMoodCaptureModel(model);
      final boundary = GlobalKey();
      try {
        await tester.pumpWidget(
          buildMoodCaptureApp(boundary: boundary, model: model),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('composer')), findsOneWidget);
        expect(find.text(captureConversationTitle), findsWidgets);
        // 功能缺失本身是 Before 要证明的事实：没有任何情绪天气条/入口。
        expect(find.byKey(const Key('chat-mood-strip')), findsNothing);
        expect(find.text('情绪天气'), findsNothing);
        expect(find.textContaining('正在读取今日天气'), findsNothing);
        await captureBoundary(
          tester,
          boundary,
          directory,
          'chat-mood-before-390x844-light.png',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
}
