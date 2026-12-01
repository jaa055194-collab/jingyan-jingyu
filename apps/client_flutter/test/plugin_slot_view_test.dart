import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/plugins/plugin_slot_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

Future<PluginTestRig> _rig() async {
  final rig = PluginTestRig(memory: true, runtimeSupported: true);
  await rig.initialize();
  await rig.install(
    buildTestPluginPackage(
      permissions: const ['storage', 'ui.slot'],
      slots: const [
        'settings.section',
        'conversation.composer.actions',
        'conversation.composer.dock',
      ],
    ),
  );
  return rig;
}

PluginSlotRegistration _register(
  PluginTestRig rig,
  String slot, {
  bool host = false,
  String label = '快捷便签',
}) {
  final entry = rig.controller.installed.single.entries.single;
  return rig.controller.slots.register(
    pluginId: entry.id,
    bundleId: rig.controller.installed.single.bundleId,
    params: <String, Object?>{
      'slot': slot,
      'handle': 'demo-${slot.replaceAll('.', '-')}',
      'kind': host ? 'host' : 'webview',
      if (!host) 'entry': 'index.html',
      'title': label,
      'props': <String, Object?>{'label': label},
    },
    policy: PluginSandboxPolicy.forEntry(
      bundleId: rig.controller.installed.single.bundleId,
      entry: entry,
    ),
    entry: entry,
  );
}

void main() {
  testWidgets(
    'settings slot renders host-owned action and opens constrained page',
    (tester) async {
      final rig = (await tester.runAsync(_rig)) as PluginTestRig;
      addTearDown(rig.dispose);
      _register(rig, 'settings.section', host: true);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: PluginSlotView(
              controller: rig.controller,
              slot: 'settings.section',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('快捷便签'), findsOneWidget);

      await tester.runAsync(() async {
        await tester.tap(
          find.byKey(
            const Key(
              'plugin-slot-open-jingyu.demo.plugin.main-demo-settings-section',
            ),
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (find
                .byKey(const Key('plugin-page-unsupported'))
                .evaluate()
                .isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 16));
          await Future<void>.delayed(const Duration(milliseconds: 12));
        }
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('plugin-page-unsupported')), findsOneWidget);
    },
  );

  testWidgets(
    'composer actions and dock are real host anchors with honest WebView fallback',
    (tester) async {
      final rig = (await tester.runAsync(_rig)) as PluginTestRig;
      addTearDown(rig.dispose);
      _register(
        rig,
        'conversation.composer.actions',
        host: true,
        label: '插入模板',
      );
      _register(rig, 'conversation.composer.dock', label: '插件 dock');
      final model = TestShellModel()..selectedConversationId = 'a';
      addTearDown(model.dispose);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(Brightness.light),
            home: Scaffold(
              body: SizedBox(
                width: 412,
                height: 915,
                child: ChatPane(model: model, plugins: rig.controller),
              ),
            ),
          ),
        );
        await Future<void>.delayed(const Duration(seconds: 2));
      });
      await tester.pumpAndSettle();
      expect(find.byTooltip('插入模板'), findsOneWidget);
      expect(find.byKey(const Key('plugin-slot-dock')), findsOneWidget);
      expect(find.byKey(const Key('plugin-page-unsupported')), findsOneWidget);
    },
  );

  test(
    'disabling or uninstalling a bundle removes its owner registrations',
    () async {
      final rig = await _rig();
      addTearDown(rig.dispose);
      _register(rig, 'settings.section', host: true);
      expect(
        rig.controller.slots.contributionsFor('settings.section'),
        hasLength(1),
      );
      await rig.controller.setEnabled('jingyu.demo.plugin', false);
      expect(
        rig.controller.slots.contributionsFor('settings.section'),
        isEmpty,
      );
    },
  );
}
