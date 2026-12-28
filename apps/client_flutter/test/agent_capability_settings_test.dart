import 'dart:io';

import 'package:client_flutter/features/plugins/agent_capability_settings.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

final class _MemoryAgentCapabilityStore implements AgentCapabilityStore {
  bool? value;
  bool unreadable = false;
  int writeFailures = 0;
  int writes = 0;

  @override
  Future<bool?> load() async {
    if (unreadable) throw const FormatException('bad snapshot');
    return value;
  }

  @override
  Future<void> save(bool enabled) async {
    writes++;
    if (writeFailures > 0) {
      writeFailures--;
      throw const FileSystemException('write failed');
    }
    value = enabled;
  }
}

PluginController _controller(AgentCapabilityStore store) {
  final manager = PluginManager(
    store: InMemoryPluginManagerStore(),
    platform: 'android',
  );
  return PluginController(
    manager: manager,
    market: PrivatePluginMarket(
      store: InMemoryPrivatePluginMarketStore(),
      platform: 'android',
    ),
    packages: InMemoryMarketPackageRepository(),
    platform: 'android',
    agentCapabilityStore: store,
  );
}

void main() {
  test('Agent 能力默认关闭，保存后跨控制器恢复', () async {
    final store = _MemoryAgentCapabilityStore();
    final first = _controller(store);
    addTearDown(first.dispose);
    expect(first.agentEnabled, isFalse);
    await first.initialize();
    expect(first.agentEnabled, isFalse);

    expect(await first.setAgentEnabled(true), isTrue);
    expect(first.agentEnabled, isTrue);
    expect(store.value, isTrue);
    expect(store.writes, 1);

    final restarted = _controller(store);
    addTearDown(restarted.dispose);
    expect(restarted.agentEnabled, isFalse, reason: '恢复前必须保持关闭');
    await restarted.initialize();
    expect(restarted.agentEnabled, isTrue);
    expect(await restarted.setAgentEnabled(false), isTrue);
    expect(store.value, isFalse);
  });

  test('设置快照不可读时保持关闭且拒绝开启', () async {
    final store = _MemoryAgentCapabilityStore()..unreadable = true;
    final controller = _controller(store);
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.agentEnabled, isFalse);
    expect(controller.agentSettingsError, isNotNull);
    expect(await controller.setAgentEnabled(true), isFalse);
    expect(store.value, isNull);
    expect(store.writes, 0);
  });

  test('一次写入失败不改变旧状态，也允许用户重试', () async {
    final store = _MemoryAgentCapabilityStore()..writeFailures = 1;
    final controller = _controller(store);
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(await controller.setAgentEnabled(true), isFalse);
    expect(controller.agentEnabled, isFalse);
    expect(store.value, isNull);
    expect(controller.agentSettingsCanChange, isTrue);
    expect(await controller.setAgentEnabled(true), isTrue);
    expect(controller.agentEnabled, isTrue);
    expect(store.value, isTrue);
  });

  testWidgets('设置页移除旧 Agent 能力开关但保留插件入口', (tester) async {
    final store = _MemoryAgentCapabilityStore();
    final controller = _controller(store);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setAgentEnabled(true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(
            model: TestShellModel(),
            onBack: () {},
            plugins: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final pluginCenter = find.byKey(const Key('open-plugin-center'));
    await tester.scrollUntilVisible(pluginCenter, 300);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-agent-capability')), findsNothing);
    expect(find.text('Agent 能力'), findsNothing);
    expect(find.textContaining('逐次确认'), findsNothing);
    expect(find.byKey(const Key('open-plugin-market')), findsOneWidget);
    expect(controller.agentEnabled, isTrue);
    expect(store.writes, 1, reason: '渲染设置页不得改写插件能力状态');

    await tester.tap(pluginCenter);
    await tester.pumpAndSettle();
    expect(find.text('插件中心'), findsOneWidget);
    expect(find.byKey(const Key('plugin-installed-empty')), findsOneWidget);
  });
}
