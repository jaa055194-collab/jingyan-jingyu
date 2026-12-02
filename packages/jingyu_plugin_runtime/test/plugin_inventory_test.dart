import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

Map<String, Object?> _manifest({Object? engines}) {
  final manifest = <String, Object?>{
    'id': 'jingyu.demo.inventory',
    'name': '诊断插件',
    'version': '1.2.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const <String>['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.inventory.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['host'],
      },
    ],
  };
  if (engines != null) manifest['engines'] = engines;
  return manifest;
}

Future<PluginManager> _manager({Object? engines}) async {
  final bundle = PluginBundle.fromJson(_manifest(engines: engines));
  final store = InMemoryPluginManagerStore();
  await store.save(
    PluginManagerState(
      bundles: <InstalledPluginBundle>[
        InstalledPluginBundle(
          bundleId: bundle.id,
          name: bundle.name,
          version: bundle.version.toString(),
          entries: <LoadedPluginEntry>[
            LoadedPluginEntry(
              id: 'jingyu.demo.inventory.main',
              runtime: PluginRuntime.webview,
              entry: 'index.html',
              permissions: const <String>{'host'},
            ),
          ],
          sha256Hex: 'a' * 64,
          source: PluginInstallSource.imported,
          installedAt: DateTime.utc(2026, 12, 1),
          enabled: true,
          grantedPermissions: const <String>{'host'},
          hostVersionConstraintRaw: bundle.hostVersionConstraintRaw,
        ),
      ],
    ),
  );
  final manager = PluginManager(store: store, platform: 'android');
  await manager.restore();
  return manager;
}

void main() {
  test('inventory projects enablement, page availability and package evidence', () async {
    final manager = await _manager();
    final snapshot = buildPluginInventory(
      manager,
      platform: 'android',
      packageAvailability: const <String, bool>{'jingyu.demo.inventory': true},
    );

    expect(snapshot.installedCount, 1);
    expect(snapshot.enabledCount, 1);
    expect(snapshot.readError, isNull);
    final row = snapshot.rows.single;
    expect(row.bundle.bundleId, 'jingyu.demo.inventory');
    expect(row.bundle.version, '1.2.0');
    expect(row.pageRuntimeAvailable, isTrue);
    expect(row.packageAvailable, isTrue);
    expect(row.phase, PluginInventoryPhase.pageReady);
  });

  test('runtime incompatibility is visible and exempted only for exact pair', () async {
    final manager = await _manager(
      engines: <String, Object?>{'jingyu': '^0.2.0'},
    );
    final incompatible = buildPluginInventory(
      manager,
      runtimeVersion: '0.1.0',
      platform: 'android',
    );
    expect(incompatible.rows.single.compatibility.allowed, isFalse);
    expect(incompatible.rows.single.phase, PluginInventoryPhase.incompatible);

    final exempted = buildPluginInventory(
      manager,
      runtimeVersion: '0.1.0',
      platform: 'android',
      exemptions: <String, List<String>>{
        'jingyu.demo.inventory@1.2.0': <String>['0.1.0'],
      },
      packageAvailability: const <String, bool>{'jingyu.demo.inventory': true},
    );
    expect(exempted.rows.single.compatibility.exempted, isTrue);
    expect(exempted.rows.single.phase, PluginInventoryPhase.pageReady);
  });

  test('disabled and missing-package states are distinct', () async {
    final manager = await _manager();
    await manager.setEnabled('jingyu.demo.inventory', false);
    final disabled = buildPluginInventory(manager, platform: 'android');
    expect(disabled.rows.single.phase, PluginInventoryPhase.disabled);

    await manager.setEnabled('jingyu.demo.inventory', true);
    final missing = buildPluginInventory(
      manager,
      platform: 'android',
      packageAvailability: const <String, bool>{'jingyu.demo.inventory': false},
    );
    expect(missing.rows.single.phase, PluginInventoryPhase.missingPackage);
    expect(missing.rows.single.pageRuntimeAvailable, isFalse);
  });

  test('a restored bundle retains its host runtime range', () async {
    final store = InMemoryPluginManagerStore();
    var manager = await _manager(
      engines: <String, Object?>{'jingyu': '^0.2.0'},
    );
    // Persist through the same store contract used by production.
    final state = manager.snapshot;
    await store.save(state);
    manager = PluginManager(store: store, platform: 'android');
    await manager.restore();

    final restored = manager.installed.single;
    expect(restored.hostVersionConstraintRaw, '^0.2.0');
    expect(restored.isRuntimeCompatible('0.1.0'), isFalse);
    expect(restored.isRuntimeCompatible('0.2.0'), isTrue);
  });

  test('legacy snapshots without the new field remain compatible', () async {
    final store = InMemoryPluginManagerStore();
    final manager = PluginManager(store: store, platform: 'android');
    await manager.restore();
    final built = buildPluginPackage(
      manifest: _manifest(),
      files: <String, List<int>>{'index.html': '<html></html>'.codeUnits},
    );
    await manager.install(
      built.bytes,
      source: PluginInstallSource.imported,
      grantedPermissions: const <String>{'host'},
      userApproved: true,
    );
    final json = manager.installed.single.toJson();
    json.remove('hostVersionConstraint');

    final restored = InstalledPluginBundle.fromJson(json);
    expect(restored.hostVersionConstraintRaw, isNull);
    expect(restored.isRuntimeCompatible('0.1.0'), isTrue);
  });
}