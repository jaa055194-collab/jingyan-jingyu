import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/data/plugin_state_store.dart';
import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

/// Android end-to-end: a real WebView loads a validated bundle from the app's
/// private staging directory, the page posts a JSON-RPC request through
/// JingyuPluginBridge, and ui.setTitle reaches the Flutter AppBar.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android WebView page runs and applies a bridge title', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('plugin_e2e_');
    final manager = PluginManager(
      store: InMemoryPluginManagerStore(),
      platform: 'android',
    );
    final packages = PluginPackageFileStore(
      Directory('${temp.path}${Platform.pathSeparator}packages'),
    );
    try {
      await manager.restore();
      final built = buildPluginPackage(
        manifest: <String, Object?>{
          'id': 'jingyu.smoke.page',
          'name': 'Android 页面插件',
          'version': '1.0.0',
          'apiVersion': 1,
          'type': 'bundle',
          'platforms': const <String>['android'],
          'plugins': <Object?>[
            <String, Object?>{
              'id': 'jingyu.smoke.page.main',
              'runtime': 'webview',
              'entry': 'index.html',
              'slots': const <String>['page.plugin'],
              'permissions': const <String>['host', 'ui.chrome'],
            },
          ],
        },
        files: <String, List<int>>{
          'index.html': utf8.encode(
            '<!doctype html><html><head><meta charset="utf-8"></head><body>'
            '<script src="main.js"></script>'
            '</body></html>',
          ),
          'main.js': utf8.encode(
            'window.JingyuPluginBridge.postMessage(JSON.stringify({'
            '"jsonrpc":"2.0","id":1,"method":"ui.setTitle",'
            '"params":{"title":"Android 插件已运行"}}));',
          ),
        },
      );
      await packages.writePackage(built.sha256Hex, built.bytes);
      final installed = await manager.install(
        built.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const <String>{'host', 'ui.chrome'},
        userApproved: true,
        expectedSha256Hex: built.sha256Hex,
      );
      expect(installed.ok, isTrue, reason: '${installed.issue}');

      final runtime = PluginRuntimeController(
        manager: manager,
        packages: packages,
        stagingRoot: Directory('${temp.path}${Platform.pathSeparator}runtime'),
        platform: 'android',
      );
      final prepared = await runtime.prepare('jingyu.smoke.page');
      expect(prepared.ok, isTrue, reason: '${prepared.failure}');
      expect(
        prepared.target!.launch.policy.allowedMethods,
        contains('ui.setTitle'),
      );
      expect(
        File(
          '${prepared.target!.stagedRoot.path}${Platform.pathSeparator}index.html',
        ).existsSync(),
        isTrue,
        reason: '暂存目录缺少入口文件',
      );

      await tester.pumpWidget(
        MaterialApp(home: PluginPageScreen(target: prepared.target!)),
      );
      await tester.pump();

      var found = false;
      String? title;
      for (var attempt = 0; attempt < 600; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        final titleFinder = find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(Text),
        );
        if (titleFinder.evaluate().isNotEmpty) {
          title = tester.widget<Text>(titleFinder.first).data;
        }
        if (find.byKey(const Key('plugin-page-failure')).evaluate().isNotEmpty) {
          final texts = tester
              .widgetList<Text>(find.byType(Text))
              .map((text) => text.data)
              .whereType<String>()
              .join(' | ');
          fail('插件页面报告失败：$texts');
        }
        if (find.text('Android 插件已运行').evaluate().isNotEmpty) {
          found = true;
          break;
        }
      }
      expect(
        found,
        isTrue,
        reason: '插件页面未通过桥把标题改回 Flutter；当前标题=$title，'
            '检查 WebView 控制台和 adb logcat',
      );
      expect(find.byKey(const Key('plugin-page-close')), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    }
  });
}