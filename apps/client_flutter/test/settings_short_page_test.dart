import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

final _scrollable = find.byType(Scrollable).first;

Future<void> _pump(
  WidgetTester tester, {
  VoidCallback? onOpenProfile,
  TestShellModel? model,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: SettingsScreen(
          model: model ?? TestShellModel(),
          onBack: () {},
          onOpenProfile: onOpenProfile,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 260, scrollable: _scrollable);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Settings is the required short grouped page', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _pump(tester);

    // The account card is the first focus, above every group.
    final card = find.byKey(const Key('settings-account-card'));
    expect(card, findsOneWidget);
    expect(
      tester.getTopLeft(card).dy,
      lessThan(tester.getTopLeft(find.text('外观')).dy),
    );

    for (final heading in [
      '外观',
      '隐私与安全',
      '创作与陪伴',
      '记忆与陪伴',
      '插件',
      '通用',
      '开发者',
    ]) {
      await _reveal(tester, find.widgetWithText(JySectionHeader, heading));
      expect(find.text(heading), findsWidgets, reason: heading);
    }

    // Own-AI management and the long diagnostic list left this page.
    expect(find.byKey(const Key('own-ai-refresh')), findsNothing);
    expect(find.byKey(const Key('own-ai-create')), findsNothing);
    expect(find.byKey(const Key('open-android-ai-directory')), findsNothing);
    expect(find.byKey(const Key('open-ai-config-write')), findsNothing);
    expect(find.byKey(const Key('open-module-test')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the account card is tappable only with onOpenProfile', (
    tester,
  ) async {
    var taps = 0;
    await _pump(tester, onOpenProfile: () => taps++);
    await tester.tap(find.byKey(const Key('settings-account-card')));
    await tester.pumpAndSettle();
    expect(taps, 1);

    await _pump(tester);
    await tester.tap(find.byKey(const Key('settings-account-card')));
    await tester.pumpAndSettle();
    expect(taps, 1, reason: 'no callback, no navigation');
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings still fits 375dp at 1.3x text without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(375, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = TestShellModel();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(375, 844),
            textScaler: TextScaler.linear(1.3),
          ),
          child: Scaffold(
            body: SettingsScreen(model: model, onBack: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _reveal(tester, find.text('开发者'));
    expect(tester.takeException(), isNull);
  });
}
