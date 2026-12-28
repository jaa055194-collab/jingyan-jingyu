import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

void main() {
  testWidgets('retired switch center exposes history entries without editors', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: const AgentSwitchCenterScreen(
          profiles: [
            AgentAiOption(id: 'ai-1', label: '小鲸'),
            AgentAiOption(id: 'ai-2', label: '小言'),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Agent 历史与用量'), findsOneWidget);
    expect(find.byKey(const Key('agent-retirement-banner')), findsOneWidget);
    expect(find.byKey(const Key('agent-profile-selector')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-entry')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-entry')), findsOneWidget);
    for (final key in [
      'agent-master-switch',
      'agent-policy-save',
      'agent-private-chat',
      'agent-capability-planning',
      'agent-grant-bash',
      'agent-budget-maxSteps',
      'agent-audit-detail',
    ]) {
      expect(find.byKey(Key(key)), findsNothing, reason: key);
    }
  });

  testWidgets(
    'history entry opens the read-only center while capability is off',
    (tester) async {
      final plugins = PluginController(
        manager: PluginManager(
          store: InMemoryPluginManagerStore(),
          platform: 'android',
        ),
        market: PrivatePluginMarket(
          store: InMemoryPrivatePluginMarketStore(),
          platform: 'android',
        ),
        packages: InMemoryMarketPackageRepository(),
        platform: 'android',
      );
      addTearDown(plugins.dispose);
      await plugins.initialize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsScreen(
              model: TestShellModel(),
              onBack: () {},
              plugins: plugins,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('open-plugin-center')),
        280,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      final entry = find.byKey(const Key('open-agent-switch-center'));
      expect(plugins.agentEnabled, isFalse);
      expect(entry, findsOneWidget);
      expect(find.byKey(const Key('settings-agent-capability')), findsNothing);

      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      await tester.tap(entry);
      await tester.pumpAndSettle();

      expect(find.byType(AgentSwitchCenterScreen), findsOneWidget);
      expect(find.byKey(const Key('agent-retirement-banner')), findsOneWidget);
      expect(find.text('Agent 历史与用量'), findsOneWidget);
    },
  );

  testWidgets('history entry remains reachable without a plugin controller', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(model: TestShellModel(), onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('open-plugin-center')),
      280,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    final entry = find.byKey(const Key('open-agent-switch-center'));
    expect(entry, findsOneWidget);
    expect(find.byKey(const Key('settings-agent-capability')), findsNothing);

    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(AgentSwitchCenterScreen), findsOneWidget);
    expect(find.byKey(const Key('agent-retirement-banner')), findsOneWidget);
  });
}
