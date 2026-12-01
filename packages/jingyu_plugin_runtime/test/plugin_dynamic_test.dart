import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/src/plugin_dynamic.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:jingyu_plugin_runtime/src/plugin_manager.dart';
import 'package:jingyu_plugin_runtime/src/plugin_operation_lock.dart';
import 'package:test/test.dart';

BuiltPluginPackage _package({
  String id = 'com.example.generated',
  String version = '1.0.0',
  String runtime = 'webview',
  String network = 'deny',
  String contents = '<html>generated</html>',
  String? entryPath,
  List<String> permissions = const <String>[],
}) {
  final path =
      entryPath ??
      (runtime == 'webview'
          ? 'index.html'
          : runtime == 'dart'
          ? 'main.dart'
          : 'data.json');
  return buildPluginPackage(
    manifest: <String, Object?>{
      'id': id,
      'name': 'Generated fixture',
      'version': version,
      'apiVersion': 1,
      'type': 'bundle',
      'plugins': <Object?>[
        <String, Object?>{
          'id': '$id.main',
          'runtime': runtime,
          'entry': path,
          'network': network,
          'permissions': permissions,
        },
      ],
      'platforms': <String>['android', 'windows'],
    },
    files: <String, List<int>>{path: utf8.encode(contents)},
  );
}

final class _Store implements PluginManagerStore {
  PluginManagerState? state;
  bool failUninstall = false;
  String uninstallError = 'uninstall store unavailable';
  final List<PluginManagerState> saves = <PluginManagerState>[];

  @override
  Future<PluginManagerState?> load() async => state;

  @override
  Future<void> save(PluginManagerState next) async {
    if (failUninstall && next.bundles.isEmpty) {
      throw StateError(uninstallError);
    }
    state = next;
    saves.add(next);
  }
}

final class _ApprovalGate implements GeneratedPluginApprovalGate {
  GeneratedPluginApproval? decision = GeneratedPluginApproval();
  int calls = 0;
  Completer<void>? started;
  Completer<void>? release;
  void Function(GeneratedPluginInspection inspection)? onApprove;

  @override
  Future<GeneratedPluginApproval?> approve(
    GeneratedPluginInspection inspection,
  ) async {
    calls++;
    if (started?.isCompleted == false) started!.complete();
    if (release != null) await release!.future;
    onApprove?.call(inspection);
    return decision;
  }
}

final class _GestureGate implements GeneratedPluginUserGestureGate {
  bool decision = true;
  int calls = 0;

  @override
  Future<bool> confirm(GeneratedPluginInspection inspection) async {
    calls++;
    return decision;
  }
}

final class _Session implements GeneratedPluginSandboxSession {
  _Session({Future<void>? ready}) : _ready = ready ?? Future<void>.value();

  final Future<void> _ready;
  int stopCalls = 0;
  Object? stopError;

  @override
  Future<void> get ready => _ready;

  @override
  Future<void> stop() async {
    stopCalls++;
    if (stopError != null) throw stopError!;
  }
}

final class _Sandbox implements GeneratedPluginSandbox {
  int calls = 0;
  Object? startError;
  GeneratedPluginSandboxSession Function(LoadedPluginBundle loaded)? onStart;
  final List<GeneratedPluginSandboxSession> sessions =
      <GeneratedPluginSandboxSession>[];

  @override
  GeneratedPluginSandboxSession start(LoadedPluginBundle loaded) {
    calls++;
    if (startError != null) throw startError!;
    final session = onStart?.call(loaded) ?? _Session();
    sessions.add(session);
    return session;
  }
}

final class _Harness {
  _Harness({Duration startTimeout = const Duration(seconds: 1)}) {
    manager = PluginManager(store: store, platform: 'android');
    pipeline = PluginDynamic(
      manager: manager,
      platform: 'android',
      operationLock: lock,
      approvalGate: approval,
      userGestureGate: gesture,
      sandbox: sandbox,
      startTimeout: startTimeout,
    );
  }

  final _Store store = _Store();
  final PluginOperationLock lock = PluginOperationLock();
  final _ApprovalGate approval = _ApprovalGate();
  final _GestureGate gesture = _GestureGate();
  final _Sandbox sandbox = _Sandbox();
  late final PluginManager manager;
  late final PluginDynamic pipeline;

  Future<void> init() => manager.restore();
}

void main() {
  group('generated package inspection', () {
    test(
      'uses the real loader and exposes an immutable inspection summary',
      () async {
        final harness = _Harness();
        await harness.init();
        final package = _package(permissions: <String>['storage']);

        final inspection = harness.pipeline.inspect(package.bytes);

        expect(inspection.ok, isTrue, reason: inspection.issues.join('; '));
        expect(inspection.loaded, isNotNull);
        expect(inspection.bundle?.id, 'com.example.generated');
        expect(inspection.permissions, <String>{'storage'});
        expect(inspection.sha256Hex, package.sha256Hex);
        expect(inspection.loadIssues, isEmpty);
        expect(harness.approval.calls, 0);
        expect(harness.gesture.calls, 0);
        expect(harness.manager.installed, isEmpty);
        expect(() => inspection.permissions.clear(), throwsUnsupportedError);
      },
    );

    test('malformed bytes cannot reach approval or installation', () async {
      final harness = _Harness();
      await harness.init();
      final inspection = harness.pipeline.inspect(
        Uint8List.fromList(<int>[1, 2, 3, 4]),
      );

      expect(inspection.ok, isFalse);
      expect(inspection.loaded, isNull);
      expect(
        inspection.issues.map((issue) => issue.code),
        contains(GeneratedPluginIssueCode.loadFailed),
      );
      final result = await harness.pipeline.installAndStart(inspection);
      expect(result.status, GeneratedPluginResultStatus.rejected);
      expect(
        result.issues.single.code,
        GeneratedPluginIssueCode.inspectionRequired,
      );
      expect(harness.approval.calls, 0);
      expect(harness.sandbox.calls, 0);
      expect(harness.manager.installed, isEmpty);
    });

    test('Dart entries are rejected before the host gates', () async {
      final harness = _Harness();
      await harness.init();
      final inspection = harness.pipeline.inspect(
        _package(runtime: 'dart', contents: 'void main() {}').bytes,
      );

      expect(inspection.ok, isFalse);
      expect(
        inspection.issues.map((issue) => issue.code),
        contains(GeneratedPluginIssueCode.runtimeNotAllowed),
      );
      final result = await harness.pipeline.installAndStart(inspection);
      expect(result.status, GeneratedPluginResultStatus.rejected);
      expect(harness.approval.calls, 0);
      expect(harness.sandbox.calls, 0);
    });

    test('host-gateway networking is denied by default', () async {
      final harness = _Harness();
      await harness.init();
      final inspection = harness.pipeline.inspect(
        _package(network: 'host-gateway').bytes,
      );

      expect(inspection.ok, isFalse);
      expect(
        inspection.issues.map((issue) => issue.code),
        contains(GeneratedPluginIssueCode.networkNotAllowed),
      );
      expect(harness.approval.calls, 0);
    });

    test('MCP declarations are denied even in declarative entries', () async {
      final harness = _Harness();
      await harness.init();
      final inspection = harness.pipeline.inspect(
        _package(
          runtime: 'declarative',
          entryPath: 'mcp.json',
          contents: '{"type":"mcp","transport":"streamable-http"}',
        ).bytes,
      );

      expect(inspection.ok, isFalse);
      expect(
        inspection.issues.map((issue) => issue.code),
        contains(GeneratedPluginIssueCode.mcpNotAllowed),
      );
      expect(harness.approval.calls, 0);
    });

    test(
      'malformed manifest diagnostics cannot echo manifest secrets',
      () async {
        final harness = _Harness();
        await harness.init();
        const secret = 'manifest-secret-runtime';
        final built = buildPluginPackage(
          manifest: <String, Object?>{
            'id': 'com.example.generated',
            'name': 'Malformed generated fixture',
            'version': '1.0.0',
            'apiVersion': 1,
            'type': 'bundle',
            'plugins': <Object?>[
              <String, Object?>{'runtime': secret, 'entry': 'index.html'},
            ],
            'platforms': <String>['android'],
          },
          files: <String, List<int>>{
            'index.html': utf8.encode('<html></html>'),
          },
        );

        final inspection = harness.pipeline.inspect(built.bytes);

        expect(inspection.ok, isFalse);
        expect(inspection.loadIssues, isNotEmpty);
        expect(
          inspection.loadIssues.map((issue) => issue.code),
          contains(PluginLoadIssueCode.bundleInvalid),
        );
        final diagnostics = <Object>[
          ...inspection.issues,
          ...inspection.loadIssues,
        ].join(' ');
        expect(diagnostics, isNot(contains(secret)));
        expect(diagnostics, contains('bundleInvalid'));
      },
    );

    test('high-risk or unknown scopes are rejected before approval', () async {
      final harness = _Harness();
      await harness.init();

      for (final permission in <String>['model.invoke', 'process.spawn']) {
        final inspection = harness.pipeline.inspect(
          _package(permissions: <String>[permission]).bytes,
        );
        expect(inspection.ok, isFalse);
        expect(
          inspection.issues.map((issue) => issue.code),
          contains(GeneratedPluginIssueCode.permissionNotAllowed),
        );
        final result = await harness.pipeline.installAndStart(inspection);
        expect(result.status, GeneratedPluginResultStatus.rejected);
      }
      expect(harness.approval.calls, 0);
      expect(harness.gesture.calls, 0);
      expect(harness.sandbox.calls, 0);
      expect(harness.manager.installed, isEmpty);
    });
  });

  group('approval, installation and sandbox lifecycle', () {
    test('approval denial performs no install or sandbox start', () async {
      final harness = _Harness();
      await harness.init();
      harness.approval.decision = null;
      final inspection = harness.pipeline.inspect(_package().bytes);

      final result = await harness.pipeline.installAndStart(inspection);

      expect(result.status, GeneratedPluginResultStatus.rejected);
      expect(
        result.issues.single.code,
        GeneratedPluginIssueCode.approvalDenied,
      );
      expect(harness.approval.calls, 1);
      expect(harness.gesture.calls, 0);
      expect(harness.sandbox.calls, 0);
      expect(harness.manager.installed, isEmpty);
    });

    test('a user gesture is required in addition to host approval', () async {
      final harness = _Harness();
      await harness.init();
      harness.gesture.decision = false;
      final inspection = harness.pipeline.inspect(_package().bytes);

      final result = await harness.pipeline.installAndStart(inspection);

      expect(result.status, GeneratedPluginResultStatus.rejected);
      expect(result.issues.single.code, GeneratedPluginIssueCode.gestureDenied);
      expect(harness.approval.calls, 1);
      expect(harness.gesture.calls, 1);
      expect(harness.sandbox.calls, 0);
      expect(harness.manager.installed, isEmpty);
    });

    test(
      'approved installation records generated source and starts the sandbox',
      () async {
        final harness = _Harness();
        await harness.init();
        harness.approval.decision = GeneratedPluginApproval(
          grantedPermissions: <String>{'storage'},
        );
        final inspection = harness.pipeline.inspect(
          _package(permissions: <String>['storage']).bytes,
        );

        final result = await harness.pipeline.installAndStart(inspection);

        expect(result.status, GeneratedPluginResultStatus.running);
        expect(result.ok, isTrue);
        expect(result.bundleId, 'com.example.generated');
        expect(result.session, isNotNull);
        expect(harness.sandbox.calls, 1);
        expect(
          harness.manager.installed.single.source,
          PluginInstallSource.generated,
        );
        expect(harness.manager.installed.single.grantedPermissions, <String>{
          'storage',
        });
        expect(harness.pipeline.activeBundleIds, <String>[
          'com.example.generated',
        ]);
      },
    );

    test(
      'approval-time mutation cannot change bytes passed to the sandbox',
      () async {
        final harness = _Harness();
        await harness.init();
        const approvedHtml = '<html>approved</html>';
        const tamperedHtml = '<html>tampered</html>';
        final inspection = harness.pipeline.inspect(
          _package(contents: approvedHtml).bytes,
        );
        harness.approval.onApprove = (inspection) {
          inspection.loaded!.files['index.html']!.setAll(
            0,
            utf8.encode(tamperedHtml),
          );
        };
        String? startedHtml;
        harness.sandbox.onStart = (loaded) {
          startedHtml = utf8.decode(loaded.files['index.html']!);
          return _Session();
        };

        final result = await harness.pipeline.installAndStart(inspection);

        expect(result.status, GeneratedPluginResultStatus.running);
        expect(startedHtml, approvedHtml);
        expect(startedHtml, isNot(tamperedHtml));
      },
    );

    test('manager permission rejection does not start a sandbox', () async {
      final harness = _Harness();
      await harness.init();
      harness.approval.decision = GeneratedPluginApproval();
      final inspection = harness.pipeline.inspect(
        _package(permissions: <String>['storage']).bytes,
      );

      final result = await harness.pipeline.installAndStart(inspection);

      expect(result.status, GeneratedPluginResultStatus.rejected);
      expect(result.issues.single.code, GeneratedPluginIssueCode.installFailed);
      expect(
        result.managerOutcome?.issue?.code,
        PluginManagerIssueCode.permissionNotGranted,
      );
      expect(harness.sandbox.calls, 0);
      expect(harness.manager.installed, isEmpty);
    });

    test(
      'synchronous start failure retains nullable-session repair state',
      () async {
        final harness = _Harness();
        await harness.init();
        harness.sandbox.startError = StateError('synchronous start failed');
        harness.store.failUninstall = true;
        final inspection = harness.pipeline.inspect(_package().bytes);

        final result = await harness.pipeline.installAndStart(inspection);

        expect(result.status, GeneratedPluginResultStatus.rollbackFailed);
        expect(
          result.issues.map((issue) => issue.code),
          containsAll(<GeneratedPluginIssueCode>[
            GeneratedPluginIssueCode.sandboxStartFailed,
            GeneratedPluginIssueCode.rollbackFailed,
          ]),
        );
        expect(result.session, isNull);
        expect(harness.pipeline.activeBundleIds, <String>[
          'com.example.generated',
        ]);
        expect(harness.manager.installed.single.enabled, isFalse);

        harness.store.failUninstall = false;
        final repaired = await harness.pipeline.reportCrash(
          'com.example.generated',
          error: StateError('retry rollback'),
        );
        expect(repaired.status, GeneratedPluginResultStatus.rolledBack);
        expect(harness.pipeline.activeBundleIds, isEmpty);
        expect(harness.manager.installed, isEmpty);
      },
    );

    test(
      'startup timeout stops, disables and uninstalls the new package',
      () async {
        final harness = _Harness(
          startTimeout: const Duration(milliseconds: 10),
        );
        await harness.init();
        final ready = Completer<void>();
        final session = _Session(ready: ready.future);
        harness.sandbox.onStart = (_) => session;
        final inspection = harness.pipeline.inspect(_package().bytes);

        final result = await harness.pipeline.installAndStart(inspection);

        expect(result.status, GeneratedPluginResultStatus.rolledBack);
        expect(
          result.issues.map((issue) => issue.code),
          contains(GeneratedPluginIssueCode.sandboxStartTimeout),
        );
        expect(session.stopCalls, 1);
        expect(harness.store.saves, hasLength(3));
        expect(harness.store.saves[0].bundles.single.enabled, isTrue);
        expect(harness.store.saves[1].bundles.single.enabled, isFalse);
        expect(harness.store.saves[2].bundles, isEmpty);
        expect(harness.manager.installed, isEmpty);
        expect(harness.pipeline.activeBundleIds, isEmpty);
        ready.complete();
      },
    );

    test('startup crash rolls back the new package', () async {
      final harness = _Harness();
      await harness.init();
      late final _Session session;
      harness.sandbox.onStart = (_) {
        session = _Session(
          ready: Future<void>.error(StateError('renderer crashed')),
        );
        return session;
      };
      final inspection = harness.pipeline.inspect(_package().bytes);

      final result = await harness.pipeline.installAndStart(inspection);

      expect(result.status, GeneratedPluginResultStatus.rolledBack);
      expect(
        result.issues.map((issue) => issue.code),
        contains(GeneratedPluginIssueCode.sandboxCrashed),
      );
      expect(session.stopCalls, 1);
      expect(harness.manager.installed, isEmpty);
    });

    test(
      'reported runtime crash stops, disables and uninstalls the package',
      () async {
        final harness = _Harness();
        await harness.init();
        final inspection = harness.pipeline.inspect(_package().bytes);
        final running = await harness.pipeline.installAndStart(inspection);
        expect(running.ok, isTrue);
        final session = running.session! as _Session;

        final result = await harness.pipeline.reportCrash(
          'com.example.generated',
          error: StateError('renderer crashed'),
        );

        expect(result.status, GeneratedPluginResultStatus.rolledBack);
        expect(
          result.issues.single.code,
          GeneratedPluginIssueCode.sandboxCrashed,
        );
        expect(session.stopCalls, 1);
        expect(harness.manager.installed, isEmpty);
        expect(harness.pipeline.activeBundleIds, isEmpty);
      },
    );

    test(
      'rollback continues after stop failure and reports every failed step',
      () async {
        final harness = _Harness();
        await harness.init();
        final session = _Session()..stopError = StateError('close failed');
        harness.sandbox.onStart = (_) => session;
        harness.store.failUninstall = true;
        final inspection = harness.pipeline.inspect(_package().bytes);

        final running = await harness.pipeline.installAndStart(inspection);
        expect(running.ok, isTrue);
        final result = await harness.pipeline.reportCrash(
          'com.example.generated',
          error: StateError('renderer crashed'),
        );

        expect(result.status, GeneratedPluginResultStatus.rollbackFailed);
        expect(
          result.issues.map((issue) => issue.code),
          contains(GeneratedPluginIssueCode.rollbackFailed),
        );
        expect(result.issues.join(' '), contains('stop'));
        expect(result.issues.join(' '), contains('uninstall'));
        expect(session.stopCalls, 1);
        expect(harness.manager.installed.single.enabled, isFalse);
        expect(harness.pipeline.activeBundleIds, <String>[
          'com.example.generated',
        ]);
      },
    );

    test(
      'same-ID reinstall is blocked until failed stop is repaired',
      () async {
        final harness = _Harness();
        await harness.init();
        final session = _Session()..stopError = StateError('stop failed once');
        harness.sandbox.onStart = (_) => session;
        final inspection = harness.pipeline.inspect(_package().bytes);
        final running = await harness.pipeline.installAndStart(inspection);
        expect(running.ok, isTrue);

        final failed = await harness.pipeline.reportCrash(
          'com.example.generated',
          error: StateError('crash'),
        );
        expect(failed.status, GeneratedPluginResultStatus.rollbackFailed);
        expect(harness.manager.installed, isEmpty);
        expect(harness.pipeline.activeBundleIds, <String>[
          'com.example.generated',
        ]);
        final approvalCalls = harness.approval.calls;
        final gestureCalls = harness.gesture.calls;
        final sandboxCalls = harness.sandbox.calls;

        final blocked = await harness.pipeline.installAndStart(inspection);
        expect(blocked.status, GeneratedPluginResultStatus.rejected);
        expect(
          blocked.issues.single.code,
          GeneratedPluginIssueCode.repairRequired,
        );
        expect(harness.approval.calls, approvalCalls);
        expect(harness.gesture.calls, gestureCalls);
        expect(harness.sandbox.calls, sandboxCalls);
        expect(harness.manager.installed, isEmpty);

        session.stopError = null;
        final repaired = await harness.pipeline.reportCrash(
          'com.example.generated',
          error: StateError('repair stop'),
        );
        expect(repaired.status, GeneratedPluginResultStatus.rolledBack);
        expect(harness.pipeline.activeBundleIds, isEmpty);

        final restarted = await harness.pipeline.installAndStart(inspection);
        expect(restarted.status, GeneratedPluginResultStatus.running);
        expect(harness.sandbox.calls, sandboxCalls + 1);
      },
    );

    test('crash and rollback diagnostics omit thrown secret text', () async {
      final harness = _Harness();
      await harness.init();
      const crashSecret = 'crash-secret-params';
      const stopSecret = 'stop-secret-params';
      const storeSecret = 'store-secret-params';
      late final _Session session;
      harness.sandbox.onStart = (_) {
        session = _Session(ready: Future<void>.error(StateError(crashSecret)))
          ..stopError = StateError(stopSecret);
        return session;
      };
      harness.store
        ..failUninstall = true
        ..uninstallError = storeSecret;
      final inspection = harness.pipeline.inspect(_package().bytes);

      final result = await harness.pipeline.installAndStart(inspection);

      expect(result.status, GeneratedPluginResultStatus.rollbackFailed);
      final diagnostics = result.issues.join(' ');
      expect(diagnostics, contains('sandboxCrashed'));
      expect(diagnostics, contains('stop'));
      expect(diagnostics, contains('uninstall'));
      for (final secret in <String>[crashSecret, stopSecret, storeSecret]) {
        expect(diagnostics, isNot(contains(secret)));
      }
    });

    test('install/start operations share the operation lock', () async {
      final harness = _Harness();
      await harness.init();
      harness.approval
        ..started = Completer<void>()
        ..release = Completer<void>();
      final firstInspection = harness.pipeline.inspect(
        _package(id: 'com.example.first').bytes,
      );
      final secondInspection = harness.pipeline.inspect(
        _package(id: 'com.example.second').bytes,
      );

      final first = harness.pipeline.installAndStart(firstInspection);
      await harness.approval.started!.future;
      final second = harness.pipeline.installAndStart(secondInspection);
      await Future<void>.delayed(Duration.zero);
      expect(harness.approval.calls, 1);

      harness.approval.release!.complete();
      final results = await Future.wait(<Future<GeneratedPluginResult>>[
        first,
        second,
      ]);
      expect(results.every((result) => result.ok), isTrue);
      expect(harness.approval.calls, 2);
      expect(harness.sandbox.calls, 2);
    });
  });
}
