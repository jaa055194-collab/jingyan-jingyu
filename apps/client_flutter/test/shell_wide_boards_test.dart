import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:client_flutter/ui/jy_surfaces.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

void main() {
  testWidgets('wide screen: nav, list and chat are separate boards', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(WhaleChatApp(model: TestShellModel()));
    await tester.pumpAndSettle();

    final nav = find.byKey(const Key('shell-nav-board'));
    final list = find.byKey(const Key('shell-list-board'));
    final chat = find.byKey(const Key('shell-chat-board'));
    expect(nav, findsOneWidget);
    expect(list, findsOneWidget);
    expect(chat, findsOneWidget);
    expect(find.byType(VerticalDivider), findsNothing);

    final navRect = tester.getRect(nav);
    final listRect = tester.getRect(list);
    final chatRect = tester.getRect(chat);
    expect(listRect.width, 320);
    // A 12dp gap between boards shows the canvas.
    expect(listRect.left - navRect.right, closeTo(12, 0.01));
    expect(chatRect.left - listRect.right, closeTo(12, 0.01));
    expect(
      find.descendant(of: nav, matching: find.byType(NavigationRail)),
      findsOneWidget,
    );

    // v3 2.2：三栏是开放版面，没有任何一栏再包整块 JySlab 白卡。
    for (final board in <Finder>[nav, list, chat]) {
      expect(
        find.ancestor(of: board, matching: find.byType(JySlab)),
        findsNothing,
      );
    }
    // 导航列：透明底，选中项用 signalSoft 胶囊，图标 24、标签常显。
    final rail = find.descendant(
      of: nav,
      matching: find.byType(NavigationRail),
    );
    expect(
      tester.widget<NavigationRail>(rail).labelType,
      NavigationRailLabelType.all,
    );
    final railTheme = tester.widget<NavigationRailTheme>(
      find.ancestor(of: rail, matching: find.byType(NavigationRailTheme)).first,
    );
    final palette = JyPalette.light;
    expect(railTheme.data.backgroundColor, Colors.transparent);
    expect(railTheme.data.indicatorColor, palette.signalSoft);
    expect(railTheme.data.selectedIconTheme?.size, 24);
    expect(railTheme.data.selectedIconTheme?.color, palette.onSignalSoft);
    expect(railTheme.data.unselectedIconTheme?.color, palette.text2);
  });

  testWidgets('narrow screen keeps the dock and no boards', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(WhaleChatApp(model: TestShellModel()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('shell-nav-board')), findsNothing);
    expect(find.byKey(const Key('shell-list-board')), findsNothing);
    expect(find.byType(NavigationRail), findsNothing);
  });
}
