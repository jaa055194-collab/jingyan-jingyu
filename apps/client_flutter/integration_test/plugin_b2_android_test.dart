import 'dart:convert';

import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../test/plugin_test_support.dart';

/// Android B2 end-to-end: a real WebView registers a settings slot through the
/// JSON-RPC sandbox and closing its owner session removes the registration.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android WebView registers and cleans up a host slot', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true, runtimeSupported: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    final built = buildPluginPackage(
      manifest: <String, Object?>{
        'id': 'jingyu.smoke.slot',
        'name': 'Android 槽位插件',
        'version': '1.0.0',
        'apiVersion': 1,
        'type': 'bundle',
        'platforms': const <String>['android'],
        'plugins': <Object?>[
          <String, Object?>{
            'id': 'jingyu.smoke.slot.main',
            'runtime': 'webview',
            'entry': 'index.html',
            'slots': const <String>['settings.section', 'page.plugin'],
            'permissions': const <String>['host', 'ui.slot'],
          },
        ],
      },
      files: <String, List<int>>{
        'index.html': utf8.encode(
          '<!doctype html><html><head><meta charset="utf-8"></head><body>'
          '<script src="main.js"></script></body></html>',
        ),
        'settings.html': utf8.encode(
          '<!doctype html><html><head><meta charset="utf-8"></head><body>slot</body></html>',
        ),
        'main.js': utf8.encode(
          'window.JingyuPluginBridge.postMessage(JSON.stringify({'
          '"jsonrpc":"2.0","id":1,"method":"ui.registerSlot",'
          '"params":{"slot":"settings.section","handle":"settings-demo",'
          '"kind":"webview","entry":"settings.html","title":"Android 设置槽位"}}));',
        ),
      },
    );
    await rig.install(built);
    final prepared = await rig.controller.runtime!.prepare('jingyu.smoke.slot');
    expect(prepared.ok, isTrue, reason: '${prepared.failure}');
    await tester.pumpWidget(
      MaterialApp(
        home: PluginPageScreen(
          target: prepared.target!,
          plugins: rig.controller,
        ),
      ),
    );
    await tester.pump();

    var registered = false;
    for (var attempt = 0; attempt < 600; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      if (rig.controller.slots
          .contributionsFor('settings.section')
          .isNotEmpty) {
        registered = true;
        break;
      }
      if (find.byKey(const Key('plugin-page-failure')).evaluate().isNotEmpty) {
        fail('插件页面在注册 slot 前失败');
      }
    }
    expect(registered, isTrue, reason: 'WebView 未完成 ui.registerSlot');
    final registration = rig.controller.slots
        .contributionsFor('settings.section')
        .single;
    expect(registration.entryUrl, 'settings.html');
    expect(registration.pluginId, 'jingyu.smoke.slot.main');

    await tester.pumpWidget(const SizedBox.shrink());
    var cleaned = false;
    for (var attempt = 0; attempt < 100; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (rig.controller.slots.contributionsFor('settings.section').isEmpty) {
        cleaned = true;
        break;
      }
    }
    expect(cleaned, isTrue, reason: 'owner session 结束后 slot 未清理');
  });
}
