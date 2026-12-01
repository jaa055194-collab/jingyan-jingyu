import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:test/test.dart';

Map<String, Object?> _manifest({Object? engines}) {
  final manifest = <String, Object?>{
    'id': 'jingyu.demo.compat',
    'name': '兼容测试',
    'version': '1.2.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const <String>['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.compat.main',
        'runtime': 'webview',
        'entry': 'index.html',
      },
    ],
  };
  if (engines != null) manifest['engines'] = engines;
  return manifest;
}

void main() {
  group('bundle host runtime range', () {
    test('parses engines.jingyu and evaluates a compatible host', () {
      final bundle = PluginBundle.fromJson(
        _manifest(engines: <String, Object?>{'jingyu': '>=0.1.0 <0.2.0'}),
      );

      expect(bundle.hostVersionConstraintRaw, '>=0.1.0 <0.2.0');
      expect(bundle.isRuntimeCompatible('0.1.0'), isTrue);
      expect(bundle.isRuntimeCompatible('0.1.9'), isTrue);
      expect(bundle.isRuntimeCompatible('0.2.0'), isFalse);
    });

    test('omitted engines means unrestricted', () {
      final bundle = PluginBundle.fromJson(_manifest());
      expect(bundle.hostVersionConstraintRaw, isNull);
      expect(bundle.isRuntimeCompatible('0.1.0'), isTrue);
      expect(bundle.isRuntimeCompatible('99.0.0'), isTrue);
    });

    test('rejects a malformed host range', () {
      expect(
        () => PluginBundle.fromJson(
          _manifest(engines: <String, Object?>{'jingyu': 'not semver'}),
        ),
        throwsFormatException,
      );
      expect(
        () => PluginBundle.fromJson(
          _manifest(engines: <String, Object?>{'jingyu': 1}),
        ),
        throwsFormatException,
      );
    });
  });

  group('evaluatePluginCompatibility', () {
    final bundle = PluginBundle.fromJson(
      _manifest(engines: <String, Object?>{'jingyu': '^0.2.0'}),
    );

    test('incompatible host returns the declared requirement', () {
      final result = evaluatePluginCompatibility(
        bundle,
        runtimeVersion: '0.1.0',
      );
      expect(result.compatible, isFalse);
      expect(result.allowed, isFalse);
      expect(result.requirement, '^0.2.0');
      expect(result.message, contains('0.1.0'));
      expect(result.message, contains('^0.2.0'));
    });

    test('exact package@version exemption only applies to the named runtime', () {
      final exemptions = <String, List<String>>{
        'jingyu.demo.compat@1.2.0': <String>['0.1.0'],
      };
      final exempted = evaluatePluginCompatibility(
        bundle,
        runtimeVersion: '0.1.0',
        exemptions: exemptions,
      );
      expect(exempted.exempted, isTrue);
      expect(exempted.allowed, isTrue);

      final otherRuntime = evaluatePluginCompatibility(
        bundle,
        runtimeVersion: '0.1.1',
        exemptions: exemptions,
      );
      expect(otherRuntime.allowed, isFalse);
    });

    test('invalid runtime version never silently passes', () {
      final result = evaluatePluginCompatibility(
        bundle,
        runtimeVersion: 'not-a-version',
      );
      expect(result.allowed, isFalse);
      expect(result.message, contains('not-a-version'));
    });
  });

  group('loadPluginBundle compatibility boundary', () {
    test('rejects incompatible runtime before activation', () {
      final built = buildPluginPackage(
        manifest: _manifest(engines: <String, Object?>{'jingyu': '^0.2.0'}),
        files: <String, List<int>>{'index.html': '<html></html>'.codeUnits},
      );
      final result = loadPluginBundle(
        built.bytes,
        platform: 'android',
        hostRuntimeVersion: '0.1.0',
      );
      expect(result.ok, isFalse);
      expect(
        result.issues.any(
          (issue) => issue.code == PluginLoadIssueCode.runtimeVersionIncompatible,
        ),
        isTrue,
      );
    });

    test('an exact exemption admits only that bundle/runtime pair', () {
      final built = buildPluginPackage(
        manifest: _manifest(engines: <String, Object?>{'jingyu': '^0.2.0'}),
        files: <String, List<int>>{'index.html': '<html></html>'.codeUnits},
      );
      final result = loadPluginBundle(
        built.bytes,
        platform: 'android',
        hostRuntimeVersion: '0.1.0',
        compatibilityExemptions: <String, List<String>>{
          'jingyu.demo.compat@1.2.0': <String>['0.1.0'],
        },
      );
      expect(result.ok, isTrue);
    });

    test('PluginManager applies only an explicitly supplied exact exemption', () async {
      final built = buildPluginPackage(
        manifest: _manifest(engines: <String, Object?>{'jingyu': '^0.2.0'}),
        files: <String, List<int>>{'index.html': '<html></html>'.codeUnits},
      );
      final manager = PluginManager(
        store: InMemoryPluginManagerStore(),
        platform: 'android',
        hostRuntimeVersion: '0.1.0',
        compatibilityExemptions: <String, List<String>>{
          'jingyu.demo.compat@1.2.0': <String>['0.1.0'],
        },
      );
      await manager.restore();
      final outcome = await manager.install(
        built.bytes,
        source: PluginInstallSource.imported,
        userApproved: true,
      );
      expect(outcome.ok, isTrue);

      final plain = PluginManager(
        store: InMemoryPluginManagerStore(),
        platform: 'android',
        hostRuntimeVersion: '0.1.0',
      );
      await plain.restore();
      final refused = await plain.install(
        built.bytes,
        source: PluginInstallSource.imported,
        userApproved: true,
      );
      expect(refused.ok, isFalse);
    });
  });
}