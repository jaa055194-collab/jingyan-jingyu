/// Transactional, generation-based hot reload for plugin pages and config.
///
/// This module does not execute Dart or provide a platform WebView. A host
/// supplies [PluginHmrTarget], which applies a candidate generation and can
/// restore the previous one. The active generation is replaced only after the
/// target and (when supplied) [PluginManager] configuration save both succeed.
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show PluginDependency, PluginRuntime;

import 'plugin_loader.dart';
import 'plugin_loaded_snapshot.dart';
import 'plugin_manager.dart';
import 'plugin_operation_lock.dart';

/// The observable result of a hot-reload attempt.
enum PluginHmrStatus { applied, restartRequired, failed }

/// A diagnostic category for an unsuccessful reload.
enum PluginHmrIssueCode {
  invalidCandidate,
  staleGeneration,
  applyFailed,
  configFailed,
  rollbackFailed,
}

/// A content-free HMR diagnostic. Error details are limited to type and stage.
final class PluginHmrIssue {
  const PluginHmrIssue(this.code, this.message, {this.path});

  final PluginHmrIssueCode code;
  final String message;
  final String? path;

  @override
  String toString() =>
      path == null ? '${code.name}: $message' : '${code.name}($path): $message';
}

/// An immutable runtime generation.
///
/// [number] is local to the caller's reload chain; the initial generation is
/// normally zero. Configuration is defensively JSON-copied and frozen.
final class PluginHmrGeneration {
  factory PluginHmrGeneration({
    required LoadedPluginBundle loaded,
    int number = 0,
    Map<String, Object?> config = const <String, Object?>{},
  }) {
    if (number < 0) {
      throw ArgumentError.value(number, 'number', 'must not be negative');
    }
    return PluginHmrGeneration._(
      loaded: loaded,
      number: number,
      config: copyPluginJsonObject(config),
    );
  }

  PluginHmrGeneration._({
    required LoadedPluginBundle loaded,
    required this.number,
    required this.config,
  }) : _loaded = snapshotLoadedPluginBundle(loaded);

  final LoadedPluginBundle _loaded;
  final int number;
  final Map<String, Object?> config;

  /// Return an independent snapshot so mutable legacy byte arrays cannot
  /// corrupt the retained generation, an applied target, or a later rollback.
  LoadedPluginBundle get loaded => snapshotLoadedPluginBundle(_loaded);
}

/// Platform boundary for applying and restoring a runtime generation.
abstract interface class PluginHmrTarget {
  /// Apply a candidate page/data/configuration generation.
  FutureOr<void> apply(PluginHmrGeneration generation);

  /// Restore the previous generation after any apply or config-save failure.
  FutureOr<void> restore(PluginHmrGeneration generation);
}

/// The result retains the old generation on failure and on restart-required.
final class PluginHmrResult {
  const PluginHmrResult._({
    required this.status,
    required this.generation,
    required this.restartReasons,
    required this.issues,
  });

  final PluginHmrStatus status;
  final PluginHmrGeneration generation;
  final List<String> restartReasons;
  final List<PluginHmrIssue> issues;

  bool get ok => status == PluginHmrStatus.applied;
}

/// Coordinates transactional reloads and serializes them with other plugin
/// operations through a caller-owned [PluginOperationLock].
final class PluginHmr {
  PluginHmr({
    required PluginOperationLock operationLock,
    required PluginHmrTarget target,
    PluginManager? manager,
  }) : _operationLock = operationLock,
       _target = target,
       _manager = manager;

  final PluginOperationLock _operationLock;
  final PluginHmrTarget _target;
  final PluginManager? _manager;
  final Map<String, PluginHmrGeneration> _latest =
      <String, PluginHmrGeneration>{};

  /// Reload page/data contents and optionally replace bundle configuration.
  ///
  /// A candidate with Dart, MCP, runtime, slot, permission, network, or
  /// dependency changes is reported as `restartRequired` without touching the
  /// target. Page entry contents and declarative non-MCP data are reloadable.
  Future<PluginHmrResult> reload({
    required PluginHmrGeneration current,
    required LoadedPluginBundle candidate,
    Map<String, Object?>? config,
  }) {
    return _operationLock.run(
      () => _reload(current: current, candidate: candidate, config: config),
    );
  }

  Future<PluginHmrResult> _reload({
    required PluginHmrGeneration current,
    required LoadedPluginBundle candidate,
    required Map<String, Object?>? config,
  }) async {
    if (current.loaded.bundle.id.toLowerCase() !=
        candidate.bundle.id.toLowerCase()) {
      return _withoutRestore(
        current,
        PluginHmrStatus.failed,
        issue: PluginHmrIssue(
          PluginHmrIssueCode.invalidCandidate,
          'Candidate bundle id does not match the active generation',
          path: candidate.bundle.id,
        ),
      );
    }

    final bundleKey = current.loaded.bundle.id.toLowerCase();
    final latest = _latest[bundleKey];
    if (latest != null && !identical(latest, current)) {
      return _withoutRestore(
        latest,
        PluginHmrStatus.failed,
        issue: PluginHmrIssue(
          PluginHmrIssueCode.staleGeneration,
          'Reload base is stale; use the latest applied generation',
          path: current.loaded.bundle.id,
        ),
      );
    }

    final reasons = _restartReasons(current.loaded, candidate);
    if (reasons.isNotEmpty) {
      return PluginHmrResult._(
        status: PluginHmrStatus.restartRequired,
        generation: current,
        restartReasons: List<String>.unmodifiable(reasons),
        issues: const <PluginHmrIssue>[],
      );
    }

    final PluginHmrGeneration next;
    try {
      next = PluginHmrGeneration(
        loaded: candidate,
        number: current.number + 1,
        config: config ?? current.config,
      );
    } on Object {
      return _withoutRestore(
        current,
        PluginHmrStatus.failed,
        issue: const PluginHmrIssue(
          PluginHmrIssueCode.configFailed,
          'Configuration is not a JSON object',
        ),
      );
    }

    try {
      await _target.apply(next);
    } on Object catch (error) {
      return _withRestore(
        current,
        PluginHmrIssue(
          PluginHmrIssueCode.applyFailed,
          'Target apply failed (${error.runtimeType})',
          path: candidate.bundle.id,
        ),
      );
    }

    final manager = _manager;
    if (config != null && manager != null) {
      try {
        final outcome = await manager.setConfig(
          candidate.bundle.id,
          next.config,
        );
        if (!outcome.ok) {
          return await _withRestore(
            current,
            PluginHmrIssue(
              PluginHmrIssueCode.configFailed,
              'Configuration save was rejected '
              '(${outcome.issue?.code.name ?? 'unknown'})',
              path: outcome.issue?.path ?? candidate.bundle.id,
            ),
          );
        }
      } on Object catch (error) {
        return _withRestore(
          current,
          PluginHmrIssue(
            PluginHmrIssueCode.configFailed,
            'Configuration save failed (${error.runtimeType})',
            path: candidate.bundle.id,
          ),
        );
      }
    }

    _latest[bundleKey] = next;
    return PluginHmrResult._(
      status: PluginHmrStatus.applied,
      generation: next,
      restartReasons: const <String>[],
      issues: const <PluginHmrIssue>[],
    );
  }

  Future<PluginHmrResult> _withRestore(
    PluginHmrGeneration current,
    PluginHmrIssue issue,
  ) async {
    final issues = <PluginHmrIssue>[issue];
    try {
      await _target.restore(current);
    } on Object catch (error) {
      issues.add(
        PluginHmrIssue(
          PluginHmrIssueCode.rollbackFailed,
          'Target restore failed (${error.runtimeType}); runtime state needs repair',
          path: current.loaded.bundle.id,
        ),
      );
    }
    return PluginHmrResult._(
      status: PluginHmrStatus.failed,
      generation: current,
      restartReasons: const <String>[],
      issues: List<PluginHmrIssue>.unmodifiable(issues),
    );
  }

  PluginHmrResult _withoutRestore(
    PluginHmrGeneration current,
    PluginHmrStatus status, {
    required PluginHmrIssue issue,
  }) {
    return PluginHmrResult._(
      status: status,
      generation: current,
      restartReasons: const <String>[],
      issues: <PluginHmrIssue>[issue],
    );
  }
}

List<String> _restartReasons(
  LoadedPluginBundle current,
  LoadedPluginBundle candidate,
) {
  final reasons = <String>[];
  final oldEntries = <String, LoadedPluginEntry>{
    for (final entry in current.entries) entry.id.toLowerCase(): entry,
  };
  final newEntries = <String, LoadedPluginEntry>{
    for (final entry in candidate.entries) entry.id.toLowerCase(): entry,
  };
  final ids = <String>{...oldEntries.keys, ...newEntries.keys};

  for (final id in ids) {
    final oldEntry = oldEntries[id];
    final newEntry = newEntries[id];
    if (oldEntry == null || newEntry == null) {
      reasons.add('entry set changed; a restart is required for $id');
      continue;
    }
    if (oldEntry.runtime != newEntry.runtime) {
      reasons.add('runtime changed for ${newEntry.id}; restart is required');
    }
    if (!_listEquals(oldEntry.slots, newEntry.slots) ||
        !_setEquals(oldEntry.permissions, newEntry.permissions) ||
        oldEntry.network != newEntry.network) {
      reasons.add(
        'slot, permission, or network policy changed for ${newEntry.id}; '
        'restart is required',
      );
    }
    if (!_configSchemaEquals(oldEntry, newEntry)) {
      reasons.add(
        'configSchema changed for ${newEntry.id}; restart is required',
      );
    }
  }

  if (!_dependenciesEqual(
    current.bundle.dependencies,
    candidate.bundle.dependencies,
  )) {
    reasons.add('plugin dependencies changed; restart is required');
  }

  for (final entry in <LoadedPluginEntry>[
    ...current.entries,
    ...candidate.entries,
  ]) {
    if (entry.runtime == PluginRuntime.dart) {
      reasons.add('dart runtime cannot be hot reloaded: ${entry.id}');
    }
    if (_isMcpEntry(current, entry) || _isMcpEntry(candidate, entry)) {
      reasons.add('MCP declarations cannot be hot reloaded: ${entry.id}');
    }
  }
  return reasons;
}

bool _configSchemaEquals(
  LoadedPluginEntry oldEntry,
  LoadedPluginEntry newEntry,
) {
  if (oldEntry.configSchema != newEntry.configSchema) return false;
  try {
    return jsonEncode(oldEntry.configSchemaJson) ==
        jsonEncode(newEntry.configSchemaJson);
  } on Object {
    return false;
  }
}

bool _dependenciesEqual(
  List<PluginDependency> oldDependencies,
  List<PluginDependency> newDependencies,
) {
  if (oldDependencies.length != newDependencies.length) return false;
  for (var index = 0; index < oldDependencies.length; index++) {
    if (oldDependencies[index].id != newDependencies[index].id ||
        oldDependencies[index].raw != newDependencies[index].raw) {
      return false;
    }
  }
  return true;
}

bool _listEquals(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

bool _setEquals(Set<String> left, Set<String> right) =>
    left.length == right.length && left.containsAll(right);

/// MCP is intentionally recognized conservatively without importing or
/// executing its declarative configuration. Unknown JSON remains ordinary
/// declarative data; explicit MCP markers and transport shapes are blocked.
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
