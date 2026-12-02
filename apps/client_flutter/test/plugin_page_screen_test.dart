import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

PluginPageTarget _target() {
  final bundle = PluginBundle.fromJson(<String, Object?>{
    'id': 'jingyu.demo.plugin',
    'name': '演示插件',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const <String>['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.plugin.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['host', 'ui.chrome'],
      },
    ],
  });
  final entry = LoadedPluginEntry(
    id: 'jingyu.demo.plugin.main',
    runtime: PluginRuntime.webview,
    entry: 'index.html',
    permissions: const <String>{'host', 'ui.chrome'},
  );
  final loaded = LoadedPluginBundle(
    bundle: bundle,
    files: <String, Uint8List>{
      'index.html': Uint8List.fromList('<html></html>'.codeUnits),
    },
    sha256Hex: 'a' * 64,
    entries: <LoadedPluginEntry>[entry],
  );
  final installed = InstalledPluginBundle(
    bundleId: bundle.id,
    name: bundle.name,
    version: bundle.version.toString(),
    entries: <LoadedPluginEntry>[entry],
    sha256Hex: 'a' * 64,
    source: PluginInstallSource.imported,
    installedAt: DateTime.utc(2026, 12, 1),
    enabled: true,
    grantedPermissions: const <String>{'host', 'ui.chrome'},
  );
  return PluginPageTarget(
    bundle: installed,
    loaded: loaded,
    entry: entry,
    launch: PluginWebLaunch.forEntry(bundle: loaded, entry: entry),
    stagedRoot: Directory.systemTemp,
  );
}

void main() {
  testWidgets('shows an honest unsupported state outside Android', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: PluginPageScreen(target: _target())),
    );

    expect(find.text('演示插件'), findsOneWidget);
    expect(find.byKey(const Key('plugin-page-unsupported')), findsOneWidget);
    expect(find.textContaining('Android'), findsOneWidget);
  });
}