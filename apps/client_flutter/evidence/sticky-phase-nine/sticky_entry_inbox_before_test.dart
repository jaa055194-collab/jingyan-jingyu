// CR-12 Before：记忆与陪伴首页的旧入口 + 仅旧三类的提议收件箱。
//
// 运行于干净 baseline-main worktree（e0ba51d，tree 669bef16）：
//   flutter test --no-pub evidence/sticky-phase-nine/sticky_entry_inbox_before_test.dart \
//     --dart-define=CAPTURE_DIR=<绝对输出目录> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
//
// 本驱动只 import 基线已存在的页面/API，不引用 CR-12 新类型，保证能在基线编译。

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sticky_capture_common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture baseline companion home and legacy inbox', (
    tester,
  ) async {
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

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      await scrollToEnd(tester, find.byType(SettingsScreen));
      await tester.tap(find.byKey(const Key('open-companion')));
      await tester.pumpAndSettle();

      expect(find.byType(CompanionHomeScreen), findsOneWidget);
      expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
      expect(find.byKey(const Key('open-about-me')), findsOneWidget);
      expect(
        find.byKey(const Key('open-sticky-notes')),
        findsNothing,
        reason: 'baseline has no CR-12 entry',
      );
      final homePosition = await scrollToTop(
        tester,
        find.byType(CompanionHomeScreen),
      );
      expect(homePosition.pixels, 0, reason: 'Before home top anchor');
      expect(find.text('记忆与陪伴'), findsWidgets);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'before-companion-home-390x844-light.png',
      );

      await tester.ensureVisible(find.byKey(const Key('open-proposal-inbox')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-proposal-inbox')));
      await tester.pumpAndSettle();
      expect(find.byType(ProposalInboxScreen), findsOneWidget);
      expect(
        find.byKey(const Key('inbox-item-about_me:proposal-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('inbox-item-diary_share:offer-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('inbox-item-commitment_candidate:commitment-2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('inbox-item-sticky_candidate:sticky-1')),
        findsNothing,
        reason: 'baseline parser has no sticky_candidate',
      );
      expect(find.textContaining('便利贴候选'), findsNothing);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'before-inbox-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
