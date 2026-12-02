import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

PluginBundle _bundle(String id) => PluginBundle.fromJson(<String, Object?>{
  'id': id,
  'name': '演示插件',
  'version': '1.0.0',
  'apiVersion': 1,
  'type': 'bundle',
  'platforms': const <String>['android'],
  'plugins': <Object?>[
    <String, Object?>{
      'id': '$id.main',
      'runtime': 'webview',
      'entry': 'web/index.html',
      'slots': const <String>['page.plugin'],
      'permissions': const <String>['host', 'ui.chrome'],
    },
  ],
});

LoadedPluginEntry _webEntry(String bundleId, {String entry = 'web/index.html'}) =>
    LoadedPluginEntry(
      id: '$bundleId.main',
      runtime: PluginRuntime.webview,
      entry: entry,
      slots: const <String>['page.plugin'],
      permissions: const <String>{'host', 'ui.chrome'},
    );

LoadedPluginBundle _loaded(
  String bundleId, {
  LoadedPluginEntry? entry,
}) {
  final pluginBundle = _bundle(bundleId);
  return LoadedPluginBundle(
    bundle: pluginBundle,
    files: <String, Uint8List>{
      'plugin.json': Uint8List.fromList(<int>[]),
      'web/index.html': Uint8List.fromList(
        utf8.encode('<!doctype html><title>demo</title>'),
      ),
    },
    sha256Hex: 'a' * 64,
    entries: <LoadedPluginEntry>[entry ?? _webEntry(bundleId)],
  );
}

void main() {
  group('PluginWebLaunch', () {
    test('derives a stable per-bundle private HTTPS origin', () {
      final first = PluginWebLaunch.forEntry(
        bundle: _loaded('jingyu.demo.plugin'),
        entry: _webEntry('jingyu.demo.plugin'),
      );
      final second = PluginWebLaunch.forEntry(
        bundle: _loaded('jingyu.demo.plugin'),
        entry: _webEntry('jingyu.demo.plugin'),
      );
      final other = PluginWebLaunch.forEntry(
        bundle: _loaded('jingyu.demo.other'),
        entry: _webEntry('jingyu.demo.other'),
      );

      expect(
        first.originHost,
        matches(
          RegExp(r'^[0-9a-f]{24}\.plugin\.jingyu\.invalid$'),
        ),
      );
      expect(second.originHost, first.originHost);
      expect(other.originHost, isNot(first.originHost));
      expect(first.entryUri.toString(), startsWith('https://'));
      expect(first.entryUri.path, '/plugin/web/index.html');
    });

    test('exposes the sandbox policy and platform-view launch parameters', () {
      final launch = PluginWebLaunch.forEntry(
        bundle: _loaded('jingyu.demo.plugin'),
        entry: _webEntry('jingyu.demo.plugin'),
      );
      final params = launch.platformViewParams(
        assetRootPath: r'C:\app\plugins\runtime\abc',
      );

      expect(params['assetRootPath'], r'C:\app\plugins\runtime\abc');
      expect(params['bridgeName'], pluginWebBridgeName);
      expect(params['csp'], pluginSandboxCsp);
      expect(params['originHost'], launch.originHost);
      expect(params['entryPath'], '/plugin/web/index.html');
      expect(params['logicalOrigin'], launch.policy.origin);
      expect(launch.policy.permissions, containsAll(<String>['host', 'ui.chrome']));
      expect(launch.policy.allowedMethods, contains('host.getInfo'));
      expect(launch.policy.allowedMethods, isNot(contains('storage.get')));
    });

    test('rejects non-webview entries', () {
      final entry = LoadedPluginEntry(
        id: 'jingyu.demo.plugin.main',
        runtime: PluginRuntime.dart,
        entry: 'plugin.dart',
      );
      expect(
        () => PluginWebLaunch.forEntry(
          bundle: _loaded('jingyu.demo.plugin', entry: entry),
          entry: entry,
        ),
        throwsArgumentError,
      );
    });

    test('rejects an entry file absent from the package', () {
      final entry = _webEntry('jingyu.demo.plugin', entry: 'web/missing.html');
      expect(
        () => PluginWebLaunch.forEntry(
          bundle: _loaded('jingyu.demo.plugin', entry: entry),
          entry: entry,
        ),
        throwsArgumentError,
      );
    });

    test('rejects a path that leaves the staged asset root', () {
      final entry = _webEntry('jingyu.demo.plugin', entry: '../secret.html');
      final bundle = _loaded('jingyu.demo.plugin', entry: entry);
      bundle.files['../secret.html'] = Uint8List.fromList(<int>[1]);
      expect(
        () => PluginWebLaunch.forEntry(bundle: bundle, entry: entry),
        throwsArgumentError,
      );
    });
  });
}