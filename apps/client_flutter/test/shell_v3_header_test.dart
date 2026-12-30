import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:client_flutter/ui/jy_surfaces.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// v3 批次 2 §2.1/§2.5：外壳头部的层级、窄屏聊天打开时的去重，以及忙碌线与
/// 错误 banner 相对头部的位置。断言语义与既有契约一致：标题、在线/离线文案、
/// `shell-open-profile`、`设置` tooltip 都仍然可用。
void main() {
  Future<TestShellModel> pumpApp(
    WidgetTester tester, {
    required Size size,
    TestShellModel? model,
    double fontScale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = model ?? TestShellModel();
    shell.fontScale = fontScale;
    await tester.pumpWidget(WhaleChatApp(model: shell));
    if (shell.busy) {
      // 忙碌线是真实不定进度，会一直动；和 shell_splash_test 一样用固定帧。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    } else {
      await tester.pumpAndSettle();
    }
    return shell;
  }

  Finder inAppBar(String text) =>
      find.descendant(of: find.byType(AppBar), matching: find.text(text));

  testWidgets(
    'narrow list: the page title uses the v3 page-title role and keeps the '
    'connection status and both 48dp entries',
    (tester) async {
      await pumpApp(tester, size: const Size(390, 844));

      final title = inAppBar('聊天');
      expect(title, findsOneWidget);
      final style = tester.widget<Text>(title).style;
      expect(style?.fontSize, 28);
      expect(style?.height, closeTo(36 / 28, 0.001));
      expect(inAppBar('离线'), findsOneWidget);
      expect(find.byKey(const Key('shell-open-profile')), findsOneWidget);
      expect(find.byTooltip('设置'), findsOneWidget);
      for (final key in ['shell-open-profile']) {
        final size = tester.getSize(find.byKey(Key(key)));
        expect(size.width, greaterThanOrEqualTo(48));
        expect(size.height, greaterThanOrEqualTo(48));
      }
      // 窄屏仍是底部 dock，没有宽屏三栏。
      expect(find.byKey(const Key('shell-nav-board')), findsNothing);
      expect(find.text('聊天'), findsWidgets);
    },
  );

  testWidgets(
    'narrow chat: the duplicate shell title and connection status give way to '
    'the two entries while the chat keeps its own header',
    (tester) async {
      await pumpApp(tester, size: const Size(390, 844));

      await tester.tap(find.text('小鲸'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsOneWidget);

      expect(inAppBar('聊天'), findsNothing);
      expect(inAppBar('离线'), findsNothing);
      // 会话身份与状态由聊天头部承担（批次 1 定稿的键）。
      expect(find.byKey(const Key('chat-title')), findsOneWidget);
      expect(find.byKey(const Key('chat-status')), findsOneWidget);
      // Conversation controls have their own single header; the overview's
      // profile and settings shortcuts must not consume another toolbar.
      expect(find.byKey(const Key('shell-open-profile')), findsNothing);
      expect(find.byTooltip('返回会话列表'), findsOneWidget);
      expect(find.byType(AppBar), findsNothing);

      // 返回列表后标题恢复。
      await tester.tap(find.byTooltip('返回会话列表'));
      await tester.pumpAndSettle();
      expect(inAppBar('聊天'), findsOneWidget);
    },
  );

  testWidgets(
    'narrow settings: the shell header steps back for the settings header',
    (tester) async {
      await pumpApp(tester, size: const Size(390, 844));

      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(inAppBar('鲸言鲸语'), findsNothing);
      expect(find.byKey(const Key('shell-open-profile')), findsOneWidget);
      expect(find.byTooltip('设置'), findsOneWidget);
    },
  );

  testWidgets('wide: the page title stays while both entries and the rail '
      'remain', (tester) async {
    await pumpApp(tester, size: const Size(1280, 800));

    final title = inAppBar('聊天');
    expect(title, findsOneWidget);
    expect(tester.widget<Text>(title).style?.fontSize, 28);
    expect(find.byKey(const Key('shell-nav-board')), findsOneWidget);
    expect(find.byKey(const Key('shell-open-profile')), findsOneWidget);
    expect(find.byTooltip('设置'), findsOneWidget);

    // 宽屏打开会话后标题仍保留（列表与聊天都在），不再叠一块「聊天」卡片。
    await tester.tap(find.byKey(const ValueKey('a')));
    await tester.pumpAndSettle();
    expect(inAppBar('聊天'), findsOneWidget);
    expect(find.byKey(const Key('shell-list-board')), findsOneWidget);
    expect(find.byKey(const Key('shell-chat-board')), findsOneWidget);
  });

  testWidgets('narrow: the busy line hugs the header and the error banner is '
      'inset right below it', (tester) async {
    final model = TestShellModel()
      ..busy = true
      ..error = '会话读取失败，请稍后重试';
    await pumpApp(tester, size: const Size(390, 844), model: model);

    final appBar = tester.getRect(find.byType(AppBar));
    final busy = tester.getRect(find.byType(JyBusyIndicator));
    expect(busy.top, moreOrLessEquals(appBar.bottom, epsilon: 0.01));
    expect(busy.height, 3);

    final banner = tester.getRect(find.byType(JyBanner));
    expect(banner.top, greaterThanOrEqualTo(busy.bottom));
    expect(banner.left, moreOrLessEquals(16, epsilon: 0.01));
    expect(banner.right, moreOrLessEquals(390 - 16, epsilon: 0.01));
    expect(find.text('会话读取失败，请稍后重试'), findsOneWidget);
    expect(find.bySemanticsLabel('正在处理'), findsWidgets);
  });

  testWidgets('wide: the busy line and error banner start at the header with '
      'the wide page inset', (tester) async {
    final model = TestShellModel()
      ..busy = true
      ..error = '会话读取失败，请稍后重试';
    await pumpApp(tester, size: const Size(1280, 800), model: model);

    final appBar = tester.getRect(find.byType(AppBar));
    final busy = tester.getRect(find.byType(JyBusyIndicator));
    expect(busy.top, moreOrLessEquals(appBar.bottom, epsilon: 0.01));
    final banner = tester.getRect(find.byType(JyBanner));
    expect(banner.left, moreOrLessEquals(24, epsilon: 0.01));
    expect(banner.right, moreOrLessEquals(1280 - 24, epsilon: 0.01));
  });

  testWidgets('200% text: the narrow header and dock stay laid out without '
      'overflow', (tester) async {
    await pumpApp(tester, size: const Size(390, 844), fontScale: 2);
    expect(tester.takeException(), isNull);
    expect(inAppBar('聊天'), findsOneWidget);
    for (final label in ['聊天', 'AI', '联系人', '动态', '收件箱', '世界']) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    // 打开聊天后头部收窄，仍不溢出。
    await tester.tap(find.text('小鲸'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(inAppBar('聊天'), findsNothing);
    expect(find.byTooltip('返回会话列表'), findsOneWidget);
  });

  testWidgets('200% text: the wide rail and open columns stay laid out '
      'without overflow', (tester) async {
    await pumpApp(tester, size: const Size(1280, 800), fontScale: 2);
    expect(tester.takeException(), isNull);
    expect(find.byType(NavigationRail), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('a')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(inAppBar('聊天'), findsOneWidget);
  });
}
