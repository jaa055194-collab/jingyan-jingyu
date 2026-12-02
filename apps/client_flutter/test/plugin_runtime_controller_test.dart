import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'plugin_test_support.dart';

PluginRuntimeController _runtime(PluginTestRig rig) => PluginRuntimeController(
  manager: rig.manager,
  packages: rig.packageFiles,
  stagingRoot: Directory('${rig.temp.path}${Platform.pathSeparator}runtime'),
  platform: 'android',
  supportedOverride: true,
);

void main() {
  late PluginTestRig rig;

  setUp(() async {
    rig = PluginTestRig(memory: true);
    await rig.initialize();
  });

  tearDown(() {
    rig.dispose();
  });

  test(
    'prepares a loaded, enabled WebView page from the local package',
    () async {
      final built = buildTestPluginPackage();
      await rig.install(built);

      final result = await _runtime(rig).prepare('jingyu.demo.plugin');

      expect(result.ok, isTrue);
      final target = result.target!;
      expect(target.bundle.bundleId, 'jingyu.demo.plugin');
      expect(target.entry.runtime, PluginRuntime.webview);
      expect(target.launch.entry, 'index.html');
      expect(target.launch.originHost, endsWith('.plugin.jingyu.invalid'));
      expect(
        File('${target.stagedRoot.path}${Platform.pathSeparator}index.html')
            .readAsStringSync(),
        contains('demo'),
      );
    },
  );

  test('launch policy intersects manifest permissions with persisted grants', () async {
    final store = InMemoryPluginManagerStore();
    final restrictedRig = PluginTestRig(memory: true, managerStore: store);
    addTearDown(restrictedRig.dispose);
    await restrictedRig.initialize();
    await restrictedRig.install(
      buildTestPluginPackage(
        permissions: const ['storage', 'chat.send', 'ui.slot'],
      ),
    );
    final installed = restrictedRig.controller.installed.single;
    await store.save(
      PluginManagerState(
        bundles: [
          InstalledPluginBundle(
            bundleId: installed.bundleId,
            name: installed.name,
            version: installed.version,
            entries: installed.entries,
            sha256Hex: installed.sha256Hex,
            source: installed.source,
            installedAt: installed.installedAt,
            enabled: true,
            grantedPermissions: const {'storage'},
          ),
        ],
      ),
    );
    final manager = PluginManager(store: store, platform: 'windows');
    await manager.restore();
    final controller = PluginRuntimeController(
      manager: manager,
      packages: restrictedRig.packageFiles,
      stagingRoot: Directory(
        '${restrictedRig.temp.path}${Platform.pathSeparator}restricted-runtime',
      ),
      platform: 'android',
      supportedOverride: true,
    );

    final result = await controller.prepare('jingyu.demo.plugin');

    expect(result.ok, isTrue);
    expect(result.target!.launch.policy.permissions, {'storage'});
    expect(
      result.target!.launch.policy.allowedMethods,
      isNot(contains('chat.sendText')),
    );
    expect(
      result.target!.launch.policy.allowedMethods,
      isNot(contains('ui.registerSlot')),
    );
  });

  test('refuses a disabled plugin', () async {
    final built = buildTestPluginPackage();
    await rig.install(built);
    await rig.manager.setEnabled('jingyu.demo.plugin', false);

    final result = await _runtime(rig).prepare('jingyu.demo.plugin');

    expect(result.ok, isFalse);
    expect(result.failure!.code, PluginLaunchProblem.disabled);
  });

  test('refuses a plugin whose package file is missing', () async {
    final built = buildTestPluginPackage();
    await rig.install(built);
    final installed = rig.controller.installed.single;
    await rig.packageFiles.deletePackage(installed.sha256Hex);

    final result = await _runtime(rig).prepare('jingyu.demo.plugin');

    expect(result.ok, isFalse);
    expect(result.failure!.code, PluginLaunchProblem.packageMissing);
  });

  test('refuses a bundle with no WebView entry', () async {
    final built = buildPluginPackage(
      manifest: <String, Object?>{
        'id': 'jingyu.demo.declarative',
        'name': '声明式插件',
        'version': '1.0.0',
        'apiVersion': 1,
        'type': 'bundle',
        'platforms': const <String>['android', 'windows'],
        'plugins': <Object?>[
          <String, Object?>{
            'id': 'jingyu.demo.declarative.main',
            'runtime': 'declarative',
            'slots': const <String>['page.plugin'],
          },
        ],
      },
    );
    await rig.install(built);

    final result = await _runtime(rig).prepare('jingyu.demo.declarative');

    expect(result.ok, isFalse);
    expect(result.failure!.code, PluginLaunchProblem.noWebviewEntry);
  });

  test('reports unsupported platforms without touching the package', () async {
    final built = buildTestPluginPackage();
    await rig.install(built);
    final controller = PluginRuntimeController(
      manager: rig.manager,
      packages: rig.packageFiles,
      stagingRoot: Directory(
        '${rig.temp.path}${Platform.pathSeparator}runtime',
      ),
      platform: 'android',
      supportedOverride: false,
    );

    final result = await controller.prepare('jingyu.demo.plugin');

    expect(result.ok, isFalse);
    expect(result.failure!.code, PluginLaunchProblem.unsupportedPlatform);
  });

  test('surfaces a corrupted package as packageInvalid', () async {
    final built = buildTestPluginPackage();
    await rig.install(built);
    final installed = rig.controller.installed.single;
    await rig.packageFiles.writePackage(
      installed.sha256Hex,
      Uint8List.fromList(<int>[1, 2, 3, 4]),
    );

    final result = await _runtime(rig).prepare('jingyu.demo.plugin');

    expect(result.ok, isFalse);
    expect(result.failure!.code, PluginLaunchProblem.packageInvalid);
    expect(result.failure!.message, isNotEmpty);
  });
}
