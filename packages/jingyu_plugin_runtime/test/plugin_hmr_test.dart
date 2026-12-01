import 'dart:async';
import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/src/plugin_hmr.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:jingyu_plugin_runtime/src/plugin_manager.dart';
import 'package:jingyu_plugin_runtime/src/plugin_operation_lock.dart';
import 'package:test/test.dart';

BuiltPluginPackage _package({
  String bundleId = 'com.example.hmr',
  String version = '1.0.0',
  String runtime = 'webview',
  String contents = '<html>old</html>',
  String? entryPath,
  String network = 'deny',
  List<String> permissions = const <String>[],
  List<String> slots = const <String>[],
  String? configSchema,
  String configSchemaContents = '{"type":"object","properties":{}}',
  List<Object?> dependencies = const <Object?>[],
}) {
  final path =
      entryPath ??
      (runtime == 'webview'
          ? 'index.html'
          : runtime == 'dart'
          ? 'main.dart'
          : 'data.json');
  final entry = <String, Object?>{
    'id': '$bundleId.main',
    'runtime': runtime,
    'entry': path,
    'network': network,
    'permissions': permissions,
    'slots': slots,
    'configSchema': ?configSchema,
  };
  return buildPluginPackage(
    manifest: <String, Object?>{
      'id': bundleId,
      'name': 'HMR fixture',
      'version': version,
      'apiVersion': 1,
      'type': 'bundle',
      'plugins': <Object?>[entry],
      'dependencies': dependencies,
      'platforms': <String>['android', 'windows'],
    },
    files: <String, List<int>>{
      path: utf8.encode(contents),
      ?configSchema: utf8.encode(configSchemaContents),
    },
  );
}

LoadedPluginBundle _loaded(
  BuiltPluginPackage package, {
  Map<String, String> installedVersions = const <String, String>{},
}) {
  final result = loadPluginBundle(
    package.bytes,
    platform: 'android',
    installedVersions: installedVersions,
  );
  expect(result.ok, isTrue, reason: result.issues.join('; '));
  return result.bundle!;
}

final class _Target implements PluginHmrTarget {
  final List<int> applied = <int>[];
  final List<int> restored = <int>[];
  final List<PluginHmrGeneration> appliedGenerations = <PluginHmrGeneration>[];
  final List<PluginHmrGeneration> restoredGenerations = <PluginHmrGeneration>[];
  Object? applyError;
  Object? restoreError;
  Completer<void>? applyStarted;
  Completer<void>? applyRelease;
  int active = 0;
  int maxActive = 0;

  @override
  Future<void> apply(PluginHmrGeneration generation) async {
    active++;
    maxActive = active > maxActive ? active : maxActive;
    applied.add(generation.number);
    appliedGenerations.add(generation);
    applyStarted?.complete();
    try {
      if (applyRelease != null) await applyRelease!.future;
      if (applyError != null) throw applyError!;
    } finally {
      active--;
    }
  }

  @override
  Future<void> restore(PluginHmrGeneration generation) async {
    restored.add(generation.number);
    restoredGenerations.add(generation);
    if (restoreError != null) throw restoreError!;
  }
}

final class _Store implements PluginManagerStore {
  PluginManagerState? state;
  bool failSave = false;

  @override
  Future<PluginManagerState?> load() async => state;

  @override
  Future<void> save(PluginManagerState next) async {
    if (failSave) throw StateError('store unavailable');
    state = next;
  }
}

Future<PluginManager> _managerWith(
  BuiltPluginPackage package,
  _Store store,
) async {
  final manager = PluginManager(store: store, platform: 'android');
  await manager.restore();
  final outcome = await manager.install(
    package.bytes,
    source: PluginInstallSource.imported,
    userApproved: true,
  );
  expect(outcome.ok, isTrue, reason: '${outcome.issue}');
  return manager;
}

void main() {
  group('PluginOperationLock', () {
    test('runs operations in FIFO order without overlap', () async {
      final lock = PluginOperationLock();
      final release = Completer<void>();
      final started = Completer<void>();
      final events = <String>[];

      final first = lock.run(() async {
        events.add('first:start');
        started.complete();
        await release.future;
        events.add('first:end');
      });
      await started.future;
      final second = lock.run(() async {
        events.add('second:start');
        events.add('second:end');
      });
      await Future<void>.delayed(Duration.zero);
      expect(events, <String>['first:start']);

      release.complete();
      await Future.wait(<Future<void>>[first, second]);
      expect(events, <String>[
        'first:start',
        'first:end',
        'second:start',
        'second:end',
      ]);
    });

    test('releases the queue after an operation throws', () async {
      final lock = PluginOperationLock();
      await expectLater(
        lock.run<void>(() => throw StateError('boom')),
        throwsStateError,
      );
      expect(await lock.run(() => 42), 42);
    });
  });

  group('PluginHmr', () {
    test('transactionally applies a page generation', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));
      final candidate = _loaded(
        _package(version: '1.1.0', contents: '<html>new</html>'),
      );

      final result = await hmr.reload(current: current, candidate: candidate);

      expect(result.status, PluginHmrStatus.applied);
      expect(result.ok, isTrue);
      expect(result.generation.number, 1);
      expect(result.generation, isNot(same(current)));
      expect(
        utf8.decode(result.generation.loaded.files['index.html']!),
        '<html>new</html>',
      );
      expect(target.applied, <int>[1]);
      expect(target.restored, isEmpty);
      expect(result.restartReasons, isEmpty);
    });

    test('post-commit byte mutation cannot corrupt later rollback', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));
      final first = await hmr.reload(
        current: current,
        candidate: _loaded(
          _package(version: '1.1.0', contents: '<html>new</html>'),
        ),
      );
      expect(first.status, PluginHmrStatus.applied);

      first.generation.loaded.files['index.html']!.setAll(
        0,
        utf8.encode('<html>bad</html>'),
      );
      target.applyError = StateError('next apply fails');
      final second = await hmr.reload(
        current: first.generation,
        candidate: _loaded(
          _package(version: '1.2.0', contents: '<html>two</html>'),
        ),
      );

      expect(second.status, PluginHmrStatus.failed);
      expect(target.restoredGenerations, hasLength(1));
      for (final generation in <PluginHmrGeneration>[
        first.generation,
        target.appliedGenerations.first,
        target.restoredGenerations.single,
      ]) {
        expect(
          utf8.decode(generation.loaded.files['index.html']!),
          '<html>new</html>',
        );
      }
    });

    test(
      'persists configuration only after the target accepts the candidate',
      () async {
        final store = _Store();
        final oldPackage = _package();
        final manager = await _managerWith(oldPackage, store);
        final target = _Target();
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
          manager: manager,
        );
        final result = await hmr.reload(
          current: PluginHmrGeneration(loaded: _loaded(oldPackage)),
          candidate: _loaded(_package(version: '1.1.0', contents: 'new')),
          config: <String, Object?>{'theme': 'dark'},
        );

        expect(result.status, PluginHmrStatus.applied);
        expect(result.generation.config, <String, Object?>{'theme': 'dark'});
        expect(manager.configFor('com.example.hmr'), <String, Object?>{
          'theme': 'dark',
        });
        expect(target.applied, <int>[1]);
      },
    );

    test(
      'keeps the old generation and restores the target when apply fails',
      () async {
        final target = _Target()..applyError = StateError('render failed');
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
        );
        final current = PluginHmrGeneration(loaded: _loaded(_package()));
        final result = await hmr.reload(
          current: current,
          candidate: _loaded(_package(version: '1.1.0', contents: 'new')),
        );

        expect(result.status, PluginHmrStatus.failed);
        expect(result.ok, isFalse);
        expect(result.generation, same(current));
        expect(result.issues.single.code, PluginHmrIssueCode.applyFailed);
        expect(target.restored, <int>[0]);
      },
    );

    test(
      'reports a failed rollback without replacing the old generation',
      () async {
        final target = _Target()
          ..applyError = StateError('render failed')
          ..restoreError = StateError('restore failed');
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
        );
        final current = PluginHmrGeneration(loaded: _loaded(_package()));
        final result = await hmr.reload(
          current: current,
          candidate: _loaded(_package(version: '1.1.0', contents: 'new')),
        );

        expect(result.status, PluginHmrStatus.failed);
        expect(result.generation, same(current));
        expect(
          result.issues.map((issue) => issue.code),
          containsAll(<PluginHmrIssueCode>[
            PluginHmrIssueCode.applyFailed,
            PluginHmrIssueCode.rollbackFailed,
          ]),
        );
      },
    );

    test(
      'rolls back the target when configuration persistence fails',
      () async {
        final store = _Store();
        final oldPackage = _package();
        final manager = await _managerWith(oldPackage, store);
        store.failSave = true;
        final target = _Target();
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
          manager: manager,
        );
        final current = PluginHmrGeneration(loaded: _loaded(oldPackage));
        final result = await hmr.reload(
          current: current,
          candidate: _loaded(_package(version: '1.1.0', contents: 'new')),
          config: <String, Object?>{'theme': 'dark'},
        );

        expect(result.status, PluginHmrStatus.failed);
        expect(result.generation, same(current));
        expect(result.issues.single.code, PluginHmrIssueCode.configFailed);
        expect(target.restored, <int>[0]);
        expect(manager.configFor('com.example.hmr'), isEmpty);
      },
    );

    test('rejects a candidate for a different bundle id', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));

      final result = await hmr.reload(
        current: current,
        candidate: _loaded(_package(bundleId: 'com.example.other')),
      );

      expect(result.status, PluginHmrStatus.failed);
      expect(result.generation, same(current));
      expect(result.issues.single.code, PluginHmrIssueCode.invalidCandidate);
      expect(target.applied, isEmpty);
    });

    test('permission changes require restart', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));
      final result = await hmr.reload(
        current: current,
        candidate: _loaded(
          _package(version: '1.1.0', permissions: <String>['storage']),
        ),
      );

      expect(result.status, PluginHmrStatus.restartRequired);
      expect(result.generation, same(current));
      expect(result.restartReasons.join(' '), contains('permission'));
      expect(target.applied, isEmpty);
    });

    test('network policy changes require restart', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));
      final result = await hmr.reload(
        current: current,
        candidate: _loaded(_package(version: '1.1.0', network: 'host-gateway')),
      );

      expect(result.status, PluginHmrStatus.restartRequired);
      expect(result.restartReasons.join(' '), contains('network'));
      expect(target.applied, isEmpty);
    });

    test('configSchema content changes require restart', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(
        loaded: _loaded(_package(configSchema: 'config.schema.json')),
      );
      final result = await hmr.reload(
        current: current,
        candidate: _loaded(
          _package(
            version: '1.1.0',
            configSchema: 'config.schema.json',
            configSchemaContents:
                '{"type":"object","properties":{"theme":{"type":"string"}}}',
          ),
        ),
      );

      expect(result.status, PluginHmrStatus.restartRequired);
      expect(result.restartReasons.join(' '), contains('configSchema'));
      expect(target.applied, isEmpty);
    });

    test('dependency changes require restart', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(loaded: _loaded(_package()));
      final result = await hmr.reload(
        current: current,
        candidate: _loaded(
          _package(
            version: '1.1.0',
            dependencies: <Object?>['com.example.base@^1.0.0'],
          ),
          installedVersions: <String, String>{'com.example.base': '1.0.0'},
        ),
      );

      expect(result.status, PluginHmrStatus.restartRequired);
      expect(result.restartReasons.join(' '), contains('dependencies'));
      expect(target.applied, isEmpty);
    });

    test(
      'returns restart-required for Dart changes without touching the target',
      () async {
        final target = _Target();
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
        );
        final current = PluginHmrGeneration(
          loaded: _loaded(
            _package(runtime: 'dart', contents: 'void main() {}'),
          ),
        );
        final result = await hmr.reload(
          current: current,
          candidate: _loaded(
            _package(
              version: '1.1.0',
              runtime: 'dart',
              contents: 'void main() { /* new */ }',
            ),
          ),
        );

        expect(result.status, PluginHmrStatus.restartRequired);
        expect(result.generation, same(current));
        expect(result.restartReasons.join(' '), contains('dart'));
        expect(target.applied, isEmpty);
      },
    );

    test('returns restart-required for MCP declarations', () async {
      final target = _Target();
      final hmr = PluginHmr(
        operationLock: PluginOperationLock(),
        target: target,
      );
      final current = PluginHmrGeneration(
        loaded: _loaded(
          _package(runtime: 'declarative', contents: '{"kind":"layout"}'),
        ),
      );
      final result = await hmr.reload(
        current: current,
        candidate: _loaded(
          _package(
            version: '1.1.0',
            runtime: 'declarative',
            entryPath: 'mcp.json',
            contents: '{"type":"mcp","transport":"stdio"}',
          ),
        ),
      );

      expect(result.status, PluginHmrStatus.restartRequired);
      expect(result.restartReasons.join(' ').toLowerCase(), contains('mcp'));
      expect(target.applied, isEmpty);
    });

    test(
      'serializes reloads and rejects a stale queued base generation',
      () async {
        final target = _Target()
          ..applyStarted = Completer<void>()
          ..applyRelease = Completer<void>();
        final hmr = PluginHmr(
          operationLock: PluginOperationLock(),
          target: target,
        );
        final current = PluginHmrGeneration(loaded: _loaded(_package()));
        final first = hmr.reload(
          current: current,
          candidate: _loaded(_package(version: '1.1.0', contents: 'one')),
        );
        await target.applyStarted!.future;
        final second = hmr.reload(
          current: current,
          candidate: _loaded(_package(version: '1.2.0', contents: 'two')),
        );
        await Future<void>.delayed(Duration.zero);
        expect(target.applied, hasLength(1));

        target.applyRelease!.complete();
        final results = await Future.wait(<Future<PluginHmrResult>>[
          first,
          second,
        ]);
        expect(target.maxActive, 1);
        expect(results[0].status, PluginHmrStatus.applied);
        expect(results[1].status, PluginHmrStatus.failed);
        expect(
          results[1].issues.single.code,
          PluginHmrIssueCode.staleGeneration,
        );
        expect(results[1].generation, same(results[0].generation));
        expect(target.applied, hasLength(1));
      },
    );
  });
}
