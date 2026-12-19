import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R3/N1 settings: the 通知 group owns both 「隐藏通知正文」 and the new
/// 「Agent 通知」 switch (default on). Turning it off is a real model write.
class _NotificationSettingsModel extends ClientRuntime {
  _NotificationSettingsModel({this.agentEnabled = true});

  bool agentEnabled;

  @override
  bool get agentNotificationsEnabled => agentEnabled;

  @override
  bool get hideNotificationBody => false;

  @override
  bool get online => true;

  @override
  String? get connectedAccountId => 'settings-test-owner';

  @override
  Future<void> setAgentNotificationsEnabled(bool value) async {
    agentEnabled = value;
    notifyListeners();
  }

  @override
  Future<void> setHideNotificationBody(bool value) async {}
}

Future<void> _pumpSettings(
  WidgetTester tester,
  _NotificationSettingsModel model,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) => SettingsScreen(model: model, onBack: () {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Agent 通知 is a 通知 group switch that defaults on', (
    tester,
  ) async {
    final model = _NotificationSettingsModel();
    await _pumpSettings(tester, model);
    await tester.scrollUntilVisible(find.text('通知'), 200);
    await tester.pumpAndSettle();
    expect(find.text('通知'), findsOneWidget);
    final tile = find.byKey(const Key('settings-agent-notifications'));
    await tester.scrollUntilVisible(tile, 200);
    await tester.pumpAndSettle();

    expect(find.text('Agent 通知'), findsOneWidget);
    expect(
      find.text('Agent 定时任务与运行结果提醒；关闭后只在任务页显示'),
      findsOneWidget,
    );
    final widget = tester.widget<SwitchListTile>(tile);
    expect(widget.value, isTrue);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(model.agentEnabled, isFalse);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(model.agentEnabled, isTrue);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
  });

  testWidgets('隐藏通知正文 and Agent 通知 stay independently switchable', (
    tester,
  ) async {
    final model = _NotificationSettingsModel(agentEnabled: false);
    await _pumpSettings(tester, model);
    final agentTile = find.byKey(const Key('settings-agent-notifications'));
    await tester.scrollUntilVisible(agentTile, 200);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(agentTile).value, isFalse);
    expect(find.text('隐藏通知正文'), findsOneWidget);
    expect(find.text('通知只显示有新消息'), findsOneWidget);
  });
}
