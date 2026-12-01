/// Guarded generated-plugin inspection, approval, installation and rollback.
///
/// Agents may call [PluginDynamic.inspect] and present the returned metadata.
/// Installation has no agent-supplied approval boolean: a host-injected approval
/// gate and a separate user-gesture gate must both accept the exact inspection.
/// The privately retained bytes are then integrity-pinned to the inspected hash
/// and installed with `PluginInstallSource.generated`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show PluginBundle, PluginPackageLimits, PluginRuntime, pluginApiVersion;

import 'plugin_compatibility.dart';
import 'plugin_loader.dart';
import 'plugin_loaded_snapshot.dart';
import 'plugin_manager.dart';
import 'plugin_operation_lock.dart';

/// Generated code may request only these scopes. Other scopes are rejected
/// before approval, even if a gate would otherwise grant them.
const Set<String> generatedPluginAllowedPermissions = <String>{
  'storage',
  'ui.chrome',
  'ui.slot',
};

/// Inspection and lifecycle diagnostic categories.
enum GeneratedPluginIssueCode {
  loadFailed,
  runtimeNotAllowed,
  networkNotAllowed,
  mcpNotAllowed,
  permissionNotAllowed,
  inspectionRequired,
  approvalDenied,
  gestureDenied,
  installFailed,
  sandboxStartFailed,
  sandboxStartTimeout,
  sandboxCrashed,
  rollbackFailed,
  repairRequired,
  notRunning,
}

/// A diagnostic that intentionally excludes thrown messages and bridge params.
final class GeneratedPluginIssue {
  const GeneratedPluginIssue(this.code, this.message, {this.path});

  final GeneratedPluginIssueCode code;
  final String message;
  final String? path;

  @override
  String toString() =>
      path == null ? '${code.name}: $message' : '${code.name}($path): $message';
}

/// Immutable metadata produced by the real [loadPluginBundle] path.
///
/// Package bytes are private and cannot be replaced by a caller after
/// inspection. [sha256Hex] binds host approval and manager integrity checking.
final class GeneratedPluginInspection {
  GeneratedPluginInspection._({
    required this.ok,
    required LoadedPluginBundle? loaded,
    required this.permissions,
    required this.sha256Hex,
    required this.loadIssues,
    required this.issues,
    required Uint8List bytes,
  }) : _loaded = loaded == null ? null : snapshotLoadedPluginBundle(loaded),
       _bytes = bytes;

  final bool ok;
  final LoadedPluginBundle? _loaded;
  final Set<String> permissions;
  final String sha256Hex;
  final List<PluginLoadIssue> loadIssues;
  final List<GeneratedPluginIssue> issues;
  final Uint8List _bytes;

  /// Defensive view; mutating its byte arrays cannot alter approved state.
  LoadedPluginBundle? get loaded {
    final value = _loaded;
    return value == null ? null : snapshotLoadedPluginBundle(value);
  }

  PluginBundle? get bundle => loaded?.bundle;
}

/// A per-call host approval decision, not a replayable authorization token.
final class GeneratedPluginApproval {
  GeneratedPluginApproval({Set<String> grantedPermissions = const <String>{}})
    : grantedPermissions = Set<String>.unmodifiable(grantedPermissions);

  final Set<String> grantedPermissions;
}

/// Trusted host UI approval boundary. Returning null denies installation.
abstract interface class GeneratedPluginApprovalGate {
  Future<GeneratedPluginApproval?> approve(
    GeneratedPluginInspection inspection,
  );
}

/// Separate trusted user-gesture boundary. Agent calls cannot supply `true`.
abstract interface class GeneratedPluginUserGestureGate {
  Future<bool> confirm(GeneratedPluginInspection inspection);
}

/// A concrete session returned before readiness completes.
///
/// Returning the session synchronously lets timeout/crash rollback stop it even
/// when [ready] never completes. `ready` should fail for a startup crash.
abstract interface class GeneratedPluginSandboxSession {
  Future<void> get ready;
  Future<void> stop();
}

/// Platform adapter for WebView/declarative execution.
///
/// WebView implementations must still apply `PluginSandboxPolicy` and the
/// existing `PluginSandbox` session controls. Post-start crashes must be
/// reported through [PluginDynamic.reportCrash].
abstract interface class GeneratedPluginSandbox {
  GeneratedPluginSandboxSession start(LoadedPluginBundle loaded);
}

/// Terminal state for one install/start or crash-rollback request.
enum GeneratedPluginResultStatus {
  running,
  rejected,
  rolledBack,
  rollbackFailed,
}

/// Structured operation result. `ok` is true only for a ready, running session.
final class GeneratedPluginResult {
  const GeneratedPluginResult._({
    required this.status,
    required this.bundleId,
    required this.inspection,
    required this.session,
    required this.issues,
    required this.managerOutcome,
  });

  final GeneratedPluginResultStatus status;
  final String? bundleId;
  final GeneratedPluginInspection? inspection;
  final GeneratedPluginSandboxSession? session;
  final List<GeneratedPluginIssue> issues;
  final PluginInstallOutcome? managerOutcome;

  bool get ok => status == GeneratedPluginResultStatus.running;
}

final class _ActiveGeneratedPlugin {
  const _ActiveGeneratedPlugin(this.inspection, this.session);

  final GeneratedPluginInspection inspection;
  final GeneratedPluginSandboxSession? session;
}

/// Generated-package pipeline with fail-closed guards and explicit rollback.
final class PluginDynamic {
  PluginDynamic({
    required PluginManager manager,
    required String platform,
    required PluginOperationLock operationLock,
    required GeneratedPluginApprovalGate approvalGate,
    required GeneratedPluginUserGestureGate userGestureGate,
    required GeneratedPluginSandbox sandbox,
    this.startTimeout = const Duration(seconds: 30),
    int hostApiVersion = pluginApiVersion,
    PluginPackageLimits packageLimits = const PluginPackageLimits(),
    String hostRuntimeVersion = jingyuPluginRuntimeVersion,
  }) : assert(startTimeout > Duration.zero, 'startTimeout must be positive'),
       _manager = manager,
       _platform = platform,
       _operationLock = operationLock,
       _approvalGate = approvalGate,
       _userGestureGate = userGestureGate,
       _sandbox = sandbox,
       _hostApiVersion = hostApiVersion,
       _packageLimits = packageLimits,
       _hostRuntimeVersion = hostRuntimeVersion;

  final PluginManager _manager;
  final String _platform;
  final PluginOperationLock _operationLock;
  final GeneratedPluginApprovalGate _approvalGate;
  final GeneratedPluginUserGestureGate _userGestureGate;
  final GeneratedPluginSandbox _sandbox;
  final int _hostApiVersion;
  final PluginPackageLimits _packageLimits;
  final String _hostRuntimeVersion;

  /// Maximum time allowed for `GeneratedPluginSandboxSession.ready`.
  final Duration startTimeout;

  final Map<String, _ActiveGeneratedPlugin> _active =
      <String, _ActiveGeneratedPlugin>{};

  /// Active or rollback-repair-needed bundle ids, in installation order.
  List<String> get activeBundleIds => List<String>.unmodifiable(_active.keys);

  /// Inspect generated bytes without approval, installation, or execution.
  GeneratedPluginInspection inspect(
    Uint8List bytes, {
    String? expectedSha256Hex,
  }) {
    final retainedBytes = Uint8List.fromList(bytes);
    final result = loadPluginBundle(
      retainedBytes,
      platform: _platform,
      hostApiVersion: _hostApiVersion,
      installedVersions: _manager.installedVersions,
      packageLimits: _packageLimits,
      expectedSha256Hex: expectedSha256Hex,
      hostRuntimeVersion: _hostRuntimeVersion,
    );
    final sanitizedLoadIssues = List<PluginLoadIssue>.unmodifiable(
      result.issues.map(
        (issue) => PluginLoadIssue(
          issue.code,
          'Generated package load failed (${issue.code.name})',
        ),
      ),
    );
    final issues = <GeneratedPluginIssue>[];
    if (!result.ok) {
      for (final issue in sanitizedLoadIssues) {
        issues.add(
          GeneratedPluginIssue(
            GeneratedPluginIssueCode.loadFailed,
            issue.message,
          ),
        );
      }
      if (issues.isEmpty) {
        issues.add(
          const GeneratedPluginIssue(
            GeneratedPluginIssueCode.loadFailed,
            'Generated package validation failed',
          ),
        );
      }
    }

    final loaded = result.bundle;
    final permissions = <String>{};
    if (loaded != null) {
      for (final entry in loaded.entries) {
        permissions.addAll(entry.permissions);
        if (entry.runtime != PluginRuntime.webview &&
            entry.runtime != PluginRuntime.declarative) {
          issues.add(
            GeneratedPluginIssue(
              GeneratedPluginIssueCode.runtimeNotAllowed,
              'Generated runtime ${entry.runtime.name} is not allowed',
              path: entry.id,
            ),
          );
        }
        if (entry.network != 'deny') {
          issues.add(
            GeneratedPluginIssue(
              GeneratedPluginIssueCode.networkNotAllowed,
              'Generated host-gateway network access is denied',
              path: entry.id,
            ),
          );
        }
        if (_isMcpEntry(loaded, entry)) {
          issues.add(
            GeneratedPluginIssue(
              GeneratedPluginIssueCode.mcpNotAllowed,
              'Generated MCP declarations are denied',
              path: entry.id,
            ),
          );
        }
        for (final permission in entry.permissions) {
          if (!generatedPluginAllowedPermissions.contains(permission)) {
            issues.add(
              GeneratedPluginIssue(
                GeneratedPluginIssueCode.permissionNotAllowed,
                'Generated permission scope is not allowed: $permission',
                path: entry.id,
              ),
            );
          }
        }
      }
    }

    return GeneratedPluginInspection._(
      ok: result.ok && issues.isEmpty,
      loaded: loaded,
      permissions: Set<String>.unmodifiable(permissions),
      sha256Hex: result.sha256Hex,
      loadIssues: sanitizedLoadIssues,
      issues: List<GeneratedPluginIssue>.unmodifiable(issues),
      bytes: retainedBytes,
    );
  }

  /// Approve, install the privately retained bytes, and await sandbox readiness.
  Future<GeneratedPluginResult> installAndStart(
    GeneratedPluginInspection inspection,
  ) {
    return _operationLock.run(() => _installAndStart(inspection));
  }

  /// Report a post-start platform crash and roll back the generated package.
  ///
  /// The injected sandbox adapter owns crash detection and must await this
  /// method. A failed rollback remains in [activeBundleIds] for diagnosis/retry.
  Future<GeneratedPluginResult> reportCrash(String bundleId, {Object? error}) {
    return _operationLock.run(() {
      final active = _findActive(bundleId);
      if (active == null) {
        return Future<GeneratedPluginResult>.value(
          _rejected(
            GeneratedPluginIssue(
              GeneratedPluginIssueCode.notRunning,
              'No active generated package requires crash rollback',
              path: bundleId,
            ),
            bundleId: bundleId,
          ),
        );
      }
      return _rollback(
        inspection: active.inspection,
        bundleId: active.inspection.bundle!.id,
        session: active.session,
        cause: GeneratedPluginIssue(
          GeneratedPluginIssueCode.sandboxCrashed,
          'Generated sandbox crashed (${error.runtimeType})',
          path: bundleId,
        ),
      );
    });
  }

  Future<GeneratedPluginResult> _installAndStart(
    GeneratedPluginInspection inspection,
  ) async {
    final loaded = inspection.loaded;
    if (!inspection.ok || loaded == null) {
      return _rejected(
        const GeneratedPluginIssue(
          GeneratedPluginIssueCode.inspectionRequired,
          'A successful generated-package inspection is required',
        ),
        inspection: inspection,
        bundleId: inspection.bundle?.id,
      );
    }

    if (_findActive(loaded.bundle.id) != null) {
      return _rejected(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.repairRequired,
          'Generated bundle still has an active or repair-needed lifecycle',
          path: loaded.bundle.id,
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }

    final GeneratedPluginApproval? approval;
    try {
      approval = await _approvalGate.approve(inspection);
    } on Object catch (error) {
      return _rejected(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.approvalDenied,
          'Host approval gate failed closed (${error.runtimeType})',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }
    if (approval == null) {
      return _rejected(
        const GeneratedPluginIssue(
          GeneratedPluginIssueCode.approvalDenied,
          'Trusted host approval was denied',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }

    final bool gesture;
    try {
      gesture = await _userGestureGate.confirm(inspection);
    } on Object catch (error) {
      return _rejected(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.gestureDenied,
          'User gesture gate failed closed (${error.runtimeType})',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }
    if (!gesture) {
      return _rejected(
        const GeneratedPluginIssue(
          GeneratedPluginIssueCode.gestureDenied,
          'A trusted user gesture is required',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }

    final PluginInstallOutcome installed;
    try {
      installed = await _manager.install(
        inspection._bytes,
        source: PluginInstallSource.generated,
        grantedPermissions: approval.grantedPermissions,
        userApproved: true,
        expectedSha256Hex: inspection.sha256Hex,
      );
    } on Object catch (error) {
      return _rejected(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.installFailed,
          'Generated package install threw (${error.runtimeType})',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
      );
    }
    if (!installed.ok) {
      return _rejected(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.installFailed,
          'Generated package install was rejected '
          '(${installed.issue?.code.name ?? 'unknown'})',
        ),
        inspection: inspection,
        bundleId: loaded.bundle.id,
        managerOutcome: installed,
      );
    }

    final bundleId = installed.bundleId ?? loaded.bundle.id;
    // Track repair before any sandbox call, including a synchronous start throw.
    _active[bundleId] = _ActiveGeneratedPlugin(inspection, null);

    // Approval callbacks receive defensive views, but execution additionally
    // reloads the private digest-pinned bytes so no public object reaches start.
    final approved = loadPluginBundle(
      inspection._bytes,
      platform: _platform,
      hostApiVersion: _hostApiVersion,
      installedVersions: _manager.installedVersions,
      packageLimits: _packageLimits,
      expectedSha256Hex: inspection.sha256Hex,
      hostRuntimeVersion: _hostRuntimeVersion,
    );
    final startBundle = approved.bundle;
    if (!approved.ok || startBundle == null) {
      return _rollback(
        inspection: inspection,
        bundleId: bundleId,
        session: null,
        cause: const GeneratedPluginIssue(
          GeneratedPluginIssueCode.sandboxStartFailed,
          'Approved package failed private-byte reload before sandbox start',
        ),
        managerOutcome: installed,
      );
    }

    final GeneratedPluginSandboxSession session;
    try {
      session = _sandbox.start(startBundle);
    } on Object catch (error) {
      return _rollback(
        inspection: inspection,
        bundleId: bundleId,
        session: null,
        cause: GeneratedPluginIssue(
          GeneratedPluginIssueCode.sandboxStartFailed,
          'Generated sandbox start failed (${error.runtimeType})',
          path: bundleId,
        ),
        managerOutcome: installed,
      );
    }

    _active[bundleId] = _ActiveGeneratedPlugin(inspection, session);
    try {
      await session.ready.timeout(startTimeout);
    } on TimeoutException {
      return _rollback(
        inspection: inspection,
        bundleId: bundleId,
        session: session,
        cause: GeneratedPluginIssue(
          GeneratedPluginIssueCode.sandboxStartTimeout,
          'Generated sandbox readiness exceeded ${startTimeout.inMilliseconds}ms',
          path: bundleId,
        ),
        managerOutcome: installed,
      );
    } on Object catch (error) {
      return _rollback(
        inspection: inspection,
        bundleId: bundleId,
        session: session,
        cause: GeneratedPluginIssue(
          GeneratedPluginIssueCode.sandboxCrashed,
          'Generated sandbox crashed during startup (${error.runtimeType})',
          path: bundleId,
        ),
        managerOutcome: installed,
      );
    }

    return GeneratedPluginResult._(
      status: GeneratedPluginResultStatus.running,
      bundleId: bundleId,
      inspection: inspection,
      session: session,
      issues: const <GeneratedPluginIssue>[],
      managerOutcome: installed,
    );
  }

  Future<GeneratedPluginResult> _rollback({
    required GeneratedPluginInspection inspection,
    required String bundleId,
    required GeneratedPluginSandboxSession? session,
    required GeneratedPluginIssue cause,
    PluginInstallOutcome? managerOutcome,
  }) async {
    final issues = <GeneratedPluginIssue>[cause];
    if (session != null) {
      try {
        await session.stop();
      } on Object catch (error) {
        issues.add(
          GeneratedPluginIssue(
            GeneratedPluginIssueCode.rollbackFailed,
            'Rollback stop failed (${error.runtimeType})',
            path: bundleId,
          ),
        );
      }
    }

    try {
      final disabled = await _manager.setEnabled(bundleId, false);
      final alreadyAbsent =
          disabled.issue?.code == PluginManagerIssueCode.notFound &&
          !_containsBundle(bundleId);
      if (!disabled.ok && !alreadyAbsent) {
        issues.add(
          GeneratedPluginIssue(
            GeneratedPluginIssueCode.rollbackFailed,
            'Rollback disable failed '
            '(${disabled.issue?.code.name ?? 'unknown'})',
            path: bundleId,
          ),
        );
      }
    } on Object catch (error) {
      issues.add(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.rollbackFailed,
          'Rollback disable threw (${error.runtimeType})',
          path: bundleId,
        ),
      );
    }

    try {
      final uninstalled = await _manager.uninstall(bundleId);
      final alreadyAbsent =
          uninstalled.issue?.code == PluginManagerIssueCode.notFound &&
          !_containsBundle(bundleId);
      if (!uninstalled.ok && !alreadyAbsent) {
        issues.add(
          GeneratedPluginIssue(
            GeneratedPluginIssueCode.rollbackFailed,
            'Rollback uninstall failed '
            '(${uninstalled.issue?.code.name ?? 'unknown'})',
            path: bundleId,
          ),
        );
      }
    } on Object catch (error) {
      issues.add(
        GeneratedPluginIssue(
          GeneratedPluginIssueCode.rollbackFailed,
          'Rollback uninstall threw (${error.runtimeType})',
          path: bundleId,
        ),
      );
    }

    final clean = issues.length == 1;
    if (clean) _active.remove(bundleId);
    return GeneratedPluginResult._(
      status: clean
          ? GeneratedPluginResultStatus.rolledBack
          : GeneratedPluginResultStatus.rollbackFailed,
      bundleId: bundleId,
      inspection: inspection,
      session: session,
      issues: List<GeneratedPluginIssue>.unmodifiable(issues),
      managerOutcome: managerOutcome,
    );
  }

  GeneratedPluginResult _rejected(
    GeneratedPluginIssue issue, {
    GeneratedPluginInspection? inspection,
    String? bundleId,
    PluginInstallOutcome? managerOutcome,
  }) {
    return GeneratedPluginResult._(
      status: GeneratedPluginResultStatus.rejected,
      bundleId: bundleId,
      inspection: inspection,
      session: null,
      issues: <GeneratedPluginIssue>[issue],
      managerOutcome: managerOutcome,
    );
  }

  _ActiveGeneratedPlugin? _findActive(String bundleId) {
    final normalized = bundleId.toLowerCase();
    for (final entry in _active.entries) {
      if (entry.key.toLowerCase() == normalized) return entry.value;
    }
    return null;
  }

  bool _containsBundle(String bundleId) {
    final normalized = bundleId.toLowerCase();
    return _manager.installed.any(
      (bundle) => bundle.bundleId.toLowerCase() == normalized,
    );
  }
}

/// Conservative MCP recognition for the generated-code guard. No config is
/// imported or executed; explicit MCP markers and common transport shapes fail.
bool _isMcpEntry(LoadedPluginBundle loaded, LoadedPluginEntry entry) {
  if (entry.runtime != PluginRuntime.declarative) return false;
  final path = entry.entry;
  if (path == null) return false;
  final bytes = loaded.files[path];
  if (bytes == null) return false;
  try {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<Object?, Object?>) return false;
    if (decoded.containsKey('mcp') ||
        decoded.containsKey('mcpServer') ||
        decoded.containsKey('mcpServers')) {
      return true;
    }
    final type = decoded['type'];
    if (type is String &&
        (type.toLowerCase() == 'mcp' ||
            type.toLowerCase().startsWith('mcp.') ||
            type.toLowerCase() == 'mcp-server')) {
      return true;
    }
    final transport = decoded['transport'];
    if (transport is String &&
        (transport == 'stdio' || transport == 'streamable-http')) {
      return decoded.containsKey('command') ||
          decoded.containsKey('url') ||
          decoded.containsKey('endpoint') ||
          decoded.containsKey('server');
    }
  } on Object {
    return false;
  }
  return false;
}
