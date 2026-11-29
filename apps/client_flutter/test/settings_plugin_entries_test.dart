import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/features/settings/settings_screen.dart';

import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

Future<void> _pumpSettings(WidgetTester tester, {PluginTestRig? rig}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SettingsScreen(
          model: TestShellModel(),
          onBack: () {},
          plugins: rig?.controller,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('设置页显示「插件」分区两个入口', (tester) async {
    await _pumpSettings(tester);
    await tester.scrollUntilVisible(find.text('插件'), 300);
    await tester.pumpAndSettle();

    expect(find.text('插件'), findsOneWidget);
    expect(find.byKey(const Key('open-plugin-center')), findsOneWidget);
    expect(find.byKey(const Key('open-plugin-market')), findsOneWidget);
    expect(find.text('插件管理'), findsOneWidget);
    expect(find.text('私有市场'), findsOneWidget);
    expect(find.text('安装、启停、卸载本机插件'), findsOneWidget);
    expect(find.text('从本机私有目录安装、更新插件包'), findsOneWidget);
  });

  testWidgets('无 controller 时入口可打开诚实不可用状态', (tester) async {
    await _pumpSettings(tester);
    final center = find.byKey(const Key('open-plugin-center'));
    await tester.scrollUntilVisible(center, 300);
    await tester.pumpAndSettle();
    await tester.tap(center);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('plugin-center-unavailable')), findsOneWidget);
  });

  testWidgets('插件管理入口打开已安装 Tab', (tester) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await _pumpSettings(tester, rig: rig);
    final center = find.byKey(const Key('open-plugin-center'));
    await tester.scrollUntilVisible(center, 300);
    await tester.pumpAndSettle();
    await tester.tap(center);
    await tester.pumpAndSettle();
    expect(find.text('插件中心'), findsOneWidget);
    expect(find.byKey(const Key('plugin-installed-empty')), findsOneWidget);
  });

  testWidgets('私有市场入口打开私有市场 Tab', (tester) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await _pumpSettings(tester, rig: rig);
    final market = find.byKey(const Key('open-plugin-market'));
    await tester.scrollUntilVisible(market, 300);
    await tester.pumpAndSettle();
    await tester.tap(market);
    await tester.pumpAndSettle();
    expect(find.text('插件中心'), findsOneWidget);
    expect(find.byKey(const Key('plugin-market-empty')), findsOneWidget);
  });
}
