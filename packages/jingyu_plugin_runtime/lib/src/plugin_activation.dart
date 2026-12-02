/// 生产激活服务：受信任 Host 扩展与 MCP 工具的统一生命周期边界。
///
/// 该模块保持纯 Dart：不 import Flutter / `dart:io`，也不求值、编译或动态加载
/// 包内代码。包字节必须由注入的 [PluginPackageBytesReader] 按安装记录的固定
/// sha256 重新读取，再由 `loadPluginBundle` 以 `expectedSha256Hex` 复核；只有
/// 宿主编译期预注册的 [PluginHostExtensionResolver] 能激活 `runtime: dart` 行。
///
/// 全部公开异步方法共享一条 FIFO 串行链，激活、停用、调用与释放不会交错。
/// [snapshot]、[tools] 与诊断都是不可变、有界、无正文的只读视图；问题与诊断
/// 只包含 bundle/plugin 标识与稳定问题码，不含工具参数、提示词、工具结果、
/// MCP 配置值或异常正文。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_host_extension.dart';
import 'plugin_loader.dart';
import 'plugin_manager.dart';
import 'plugin_mcp.dart';
import 'plugin_operation_lock.dart';

/// 读取已安装包的真实字节；键是安装记录中的固定 sha256。
typedef PluginPackageBytesReader = Future<Uint8List?> Function(String sha256Hex);

/// 宿主激活策略：额外授予的 scope、MCP 进程白名单与保留工具名。
final class PluginActivationPolicy {
  const PluginActivationPolicy({
    this.grantedScopes = const <String>{},
    this.allowedProcesses = const <McpAllowedProcess>[],
    this.reservedToolNames = const <String>{},
  });

  /// 宿主当前实际授予的 scope；与安装记录、入口声明取交集。
  final Set<String> grantedScopes;

  /// stdio MCP 的精确进程启动白名单。
  final List<McpAllowedProcess> allowedProcesses;

  /// 宿主保留的工具名，MCP 注册阶段拒绝冲突。
  final Set<String> reservedToolNames;
}

/// 单个 bundle 的激活状态。
enum PluginActivationState { inactive, activating, active, failed }

/// 单个入口的贡献类型。
enum PluginEntryActivationKind { hostExtension, mcp, page }

/// 激活问题代码；[PluginActivationIssue.message] 只承载这些稳定码的默认文案。
enum PluginActivationIssueCode {
  disposed,
  stateUnreadable,
  notInstalled,
  disabled,
  packageMissing,
  packageInvalid,
  sha256Mismatch,
  identityMismatch,
  unsupportedRuntime,
  missingEntry,
  factoryNotFound,
  permissionDenied,
  missingDependency,
  activationFailed,
  callbackFailed,
  timeout,
  duplicateRegistration,
  invalidResult,
  mcpConfigInvalid,
  mcpPermissionDenied,
  mcpNetworkDenied,
  mcpProcessDenied,
  mcpUnsupportedPlatform,
  mcpTransport,
  mcpConflict,
  mcpClosed,
  mcpLimitExceeded,
  mcpMalformedResponse,
  mcpRemoteError,
  mcpTimeout,
  mcpUnknownTool,
  deactivationFailed,
}

/// 一条无正文的激活问题：只有稳定码与默认文案。
final class PluginActivationIssue {
  const PluginActivationIssue(this.code, this.message);

  final PluginActivationIssueCode code;
  final String message;

  @override
  String toString() => 'PluginActivationIssue(${code.name}): $message';
}

/// 一个入口的只读激活状态。
final class PluginEntryActivationStatus {
  const PluginEntryActivationStatus({
    required this.pluginId,
    required this.runtime,
    required this.entry,
    required this.kind,
    required this.state,
    this.issue,
    this.toolCount = 0,
  });

  final String pluginId;
  final PluginRuntime runtime;
  final String? entry;
  final PluginEntryActivationKind kind;
  final PluginActivationState state;
  final PluginActivationIssue? issue;
  final int toolCount;
}

/// 一个 bundle 的只读激活状态；入口列表是防御性不可变副本。
final class PluginBundleActivationStatus {
  PluginBundleActivationStatus({
    required this.bundleId,
    required this.sha256Hex,
    required this.enabled,
    required this.state,
    required List<PluginEntryActivationStatus> entries,
    this.issue,
  }) : entries = List<PluginEntryActivationStatus>.unmodifiable(entries);

  final String bundleId;
  final String sha256Hex;
  final bool enabled;
  final PluginActivationState state;
  final PluginActivationIssue? issue;
  final List<PluginEntryActivationStatus> entries;

  /// 本 bundle 已提交的 Host 扩展 / MCP 工具总数。
  int get toolCount {
    var count = 0;
    for (final entry in entries) {
      count += entry.toolCount;
    }
    return count;
  }

  /// 至少一个入口已提交并可见。
  bool get anyActive =>
      entries.any((entry) => entry.state == PluginActivationState.active);
}

/// 一个时间点上的激活快照；不包含包内容、配置、参数或工具结果。
final class PluginActivationSnapshot {
  PluginActivationSnapshot({
    required List<PluginBundleActivationStatus> bundles,
    List<PluginHostExtensionDiagnostic> hostDiagnostics =
        const <PluginHostExtensionDiagnostic>[],
  }) : bundles = List<PluginBundleActivationStatus>.unmodifiable(bundles),
       hostDiagnostics = List<PluginHostExtensionDiagnostic>.unmodifiable(
         hostDiagnostics,
       );

  /// 已安装 bundle（按安装顺序）及其激活状态。
  final List<PluginBundleActivationStatus> bundles;

  /// Host 扩展运行时的有界诊断；不包含任何正文。
  final List<PluginHostExtensionDiagnostic> hostDiagnostics;

  int get activeBundleCount => bundles
      .where((bundle) => bundle.state == PluginActivationState.active)
      .length;

  int get failedBundleCount => bundles
      .where((bundle) => bundle.state == PluginActivationState.failed)
      .length;

  /// 全部已提交工具数量（Host 扩展 + MCP）。
  int get toolCount {
    var count = 0;
    for (final bundle in bundles) {
      count += bundle.toolCount;
    }
    return count;
  }

  /// 只记录页面运行入口数量；它不代表 Agent/MCP 已激活。
  int get pageRuntimeEntryCount {
    var count = 0;
    for (final bundle in bundles) {
      for (final entry in bundle.entries) {
        if (entry.kind == PluginEntryActivationKind.page) count++;
      }
    }
    return count;
  }

  /// 按 bundle id（不区分大小写）查找状态。
  PluginBundleActivationStatus? forBundle(String bundleId) {
    final normalized = bundleId.toLowerCase();
    for (final bundle in bundles) {
      if (bundle.bundleId.toLowerCase() == normalized) return bundle;
    }
    return null;
  }
}

/// 工具箱中的工具来源类型。
enum PluginAgentToolKind { hostExtension, mcp }

/// 暴露给 Agent 适配器的工具元数据。
///
/// [description] 与 [inputSchema] 是来自包或 MCP server 的不可信、有界元数据，
/// 只能作为数据展示，不构成授权或系统提示。
final class PluginAgentTool {
  const PluginAgentTool({
    required this.name,
    required this.bundleId,
    required this.pluginId,
    required this.kind,
    this.description,
    this.inputSchema = const <String, Object?>{},
  });

  final String name;
  final String bundleId;
  final String pluginId;
  final PluginAgentToolKind kind;
  final String? description;

  /// 深不可变的 JSON 元数据；超限时为空对象。
  final Map<String, Object?> inputSchema;
}

/// 统一工具箱的调用结果。
final class PluginAgentToolCallResult {
  const PluginAgentToolCallResult({this.value, this.issue});

  final Object? value;
  final PluginActivationIssue? issue;

  bool get ok => issue == null;
}

/// 宿主编译期预注册的受信任 Host 扩展目录。
///
/// 键为 `bundleId/pluginId/entry`（不区分大小写）；未登记时 [resolve] 返回
/// null，激活据此 fail-closed。各段由包清单约束，不允许再含 `/`。
final class PluginHostExtensionCatalog {
  PluginHostExtensionCatalog([
    Map<String, PluginHostExtension> factories =
        const <String, PluginHostExtension>{},
  ]) : _factories = _normalizeFactories(factories);

  final Map<String, PluginHostExtension> _factories;

  PluginHostExtension? resolve(PluginHostExtensionDescriptor descriptor) {
    final key =
        '${descriptor.bundleId}/${descriptor.pluginId}/${descriptor.entry}'
            .toLowerCase();
    return _factories[key];
  }

  static Map<String, PluginHostExtension> _normalizeFactories(
    Map<String, PluginHostExtension> factories,
  ) {
    final normalized = <String, PluginHostExtension>{};
    for (final entry in factories.entries) {
      final key = _normalizeKey(entry.key);
      if (normalized.containsKey(key)) {
        throw ArgumentError.value(
          entry.key,
          'factories',
          'Host 扩展目录键重复（不区分大小写）',
        );
      }
      normalized[key] = entry.value;
    }
    return Map<String, PluginHostExtension>.unmodifiable(normalized);
  }

  static String _normalizeKey(String key) {
    final parts = key.split('/');
    if (parts.length != 3 || parts.any((part) => part.isEmpty)) {
      throw ArgumentError.value(
        key,
        'factories',
        'Host 扩展目录键必须是 bundleId/pluginId/entry',
      );
    }
    return key.toLowerCase();
  }
}

/// 生产激活服务：受信任 Host 扩展与 MCP 会话的统一生命周期所有者。
final class PluginActivationService {
  PluginActivationService({
    required PluginManager manager,
    required String platform,
    required PluginPackageBytesReader readPackage,
    required PluginHostExtensionResolver hostExtensionResolver,
    required McpTransportFactory mcpTransportFactory,
    PluginActivationPolicy policy = const PluginActivationPolicy(),
    Map<String, Object> hostServices = const <String, Object>{},
    PluginHostExtensionLimits hostLimits = const PluginHostExtensionLimits(),
    McpClientLimits mcpLimits = const McpClientLimits(),
    void Function(PluginActivationSnapshot snapshot)? onChanged,
    void Function(PluginHostExtensionDiagnostic diagnostic)? onDiagnostic,
  }) : _manager = manager,
       _platform = platform,
       _readPackage = readPackage,
       _mcpTransportFactory = mcpTransportFactory,
       _policy = policy,
       _mcpLimits = mcpLimits,
       _onChanged = onChanged,
       _reservedToolNames = <String>{
         for (final name in policy.reservedToolNames) name.toLowerCase(),
       } {
    _hostRuntime = PluginHostExtensionRuntime(
      factoryResolver: hostExtensionResolver,
      services: hostServices,
      limits: hostLimits,
      onDiagnostic: onDiagnostic,
    );
  }

  static const int _maxToolDescriptionLength = 4096;
  static const int _maxToolSchemaBytes = 64 * 1024;
  static const int _maxToolSchemaDepth = 16;
  static const int _maxToolSchemaNodes = 512;

  final PluginManager _manager;
  final String _platform;
  final PluginPackageBytesReader _readPackage;
  final McpTransportFactory _mcpTransportFactory;
  final PluginActivationPolicy _policy;
  final McpClientLimits _mcpLimits;
  final void Function(PluginActivationSnapshot snapshot)? _onChanged;
  final Set<String> _reservedToolNames;
  final PluginOperationLock _operationLock = PluginOperationLock();
  final Map<String, _BundleRuntime> _bundles = <String, _BundleRuntime>{};

  late final PluginHostExtensionRuntime _hostRuntime;

  Map<String, _ToolRegistration> _toolIndex = <String, _ToolRegistration>{};
  List<PluginAgentTool> _tools = const <PluginAgentTool>[];
  bool _disposed = false;

  /// 当前激活状态快照（含全部已安装 bundle）。同步读取，不进入串行链。
  PluginActivationSnapshot get snapshot {
    List<InstalledPluginBundle> installed;
    try {
      installed = _manager.installed;
    } on Object {
      installed = const <InstalledPluginBundle>[];
    }
    return PluginActivationSnapshot(
      bundles: <PluginBundleActivationStatus>[
        for (final bundle in installed) _statusFor(bundle),
      ],
      hostDiagnostics: _hostRuntime.diagnostics,
    );
  }

  /// 当前全部已提交工具（Host 扩展 + MCP），按名称稳定排序。
  List<PluginAgentTool> get tools => _tools;

  /// 指定 bundle（不区分大小写）的已提交工具。
  List<PluginAgentTool> toolsForBundle(String bundleId) {
    final normalized = bundleId.toLowerCase();
    final result = <PluginAgentTool>[
      for (final tool in _tools)
        if (tool.bundleId.toLowerCase() == normalized) tool,
    ];
    return List<PluginAgentTool>.unmodifiable(result);
  }

  /// 激活全部已安装 bundle；停用的 bundle 会被撤销并标记为 disabled。
  Future<void> activateAll() => _operationLock.run(() async {
    if (_disposed) return;
    List<InstalledPluginBundle> installed;
    try {
      installed = _manager.installed;
    } on Object {
      return;
    }
    final known = <String>{};
    for (final bundle in installed) {
      known.add(bundle.bundleId.toLowerCase());
      await _activateLocked(bundle);
    }
    for (final key in _bundles.keys.toList()) {
      if (!known.contains(key)) {
        await _deactivateRuntime(key);
      }
    }
    _rebuildTools();
    _emitChanged();
  });

  /// 激活一个已安装 bundle；已激活时幂等返回当前状态。
  Future<PluginBundleActivationStatus> activateBundle(String bundleId) =>
      _operationLock.run(() async {
        if (_disposed) return _disposedStatus(bundleId);
        final found = _findInstalled(bundleId);
        if (found.unreadable) {
          return _failedStatus(
            bundleId,
            '',
            false,
            PluginActivationIssueCode.stateUnreadable,
          );
        }
        final installed = found.bundle;
        if (installed == null) {
          // 安装记录已消失：清理可能残留的运行期贡献，避免继续暴露工具。
          await _deactivateRuntime(bundleId.toLowerCase());
          _rebuildTools();
          _emitChanged();
          return _failedStatus(
            bundleId,
            '',
            false,
            PluginActivationIssueCode.notInstalled,
          );
        }
        return _activateLocked(installed);
      });

  /// 停用一个 bundle：先关闭 MCP 会话，再撤销 Host 贡献；清理失败继续。
  Future<PluginBundleActivationStatus> deactivateBundle(String bundleId) =>
      _operationLock.run(() async {
        final found = _findInstalled(bundleId);
        if (found.unreadable) {
          return _failedStatus(
            bundleId,
            '',
            false,
            PluginActivationIssueCode.stateUnreadable,
          );
        }
        final installed = found.bundle;
        if (installed == null) {
          await _deactivateRuntime(bundleId.toLowerCase());
          _rebuildTools();
          _emitChanged();
          return _failedStatus(
            bundleId,
            '',
            false,
            PluginActivationIssueCode.notInstalled,
          );
        }
        await _deactivateRuntime(installed.bundleId.toLowerCase());
        _rebuildTools();
        _emitChanged();
        return _statusFor(installed);
      });

  /// 停用全部有运行期状态的 bundle。
  Future<void> deactivateAll() => _operationLock.run(() async {
    for (final key in _bundles.keys.toList()) {
      await _deactivateRuntime(key);
    }
    _rebuildTools();
    _emitChanged();
  });

  /// 调用统一工具箱中的工具。`mcp__*` 路由到所属注册表，其余走 Host 扩展。
  Future<PluginAgentToolCallResult> callTool(
    String name,
    Map<String, Object?> arguments,
  ) => _operationLock.run(() async {
    if (_disposed) return _callFailure(PluginActivationIssueCode.disposed);
    final registration = _toolIndex[name.toLowerCase()];
    if (registration == null) {
      return _callFailure(PluginActivationIssueCode.mcpUnknownTool);
    }
    final runtime = _bundles[registration.bundleKey];
    if (runtime == null || runtime.state != PluginActivationState.active) {
      return _callFailure(PluginActivationIssueCode.mcpClosed);
    }
    final found = _findInstalled(runtime.installed.bundleId);
    final installed = found.bundle;
    if (found.unreadable ||
        installed == null ||
        !installed.enabled ||
        installed.sha256Hex.toLowerCase() != runtime.sha256Hex.toLowerCase()) {
      return _callFailure(PluginActivationIssueCode.mcpClosed);
    }
    _EntryRuntime? entry;
    for (final candidate in runtime.entries) {
      if (candidate.entry.id == registration.pluginId) {
        entry = candidate;
        break;
      }
    }
    if (entry == null || entry.state != PluginActivationState.active) {
      return _callFailure(PluginActivationIssueCode.mcpClosed);
    }
    if (registration.kind == PluginAgentToolKind.mcp) {
      final registry = entry.registry;
      if (registry == null) {
        return _callFailure(PluginActivationIssueCode.mcpClosed);
      }
      try {
        final value = await registry.call(name, arguments);
        return _callSuccess(value);
      } on McpException catch (error) {
        return _callFailure(_mcpIssueCode(error.code));
      } on Object {
        return _callFailure(PluginActivationIssueCode.mcpTransport);
      }
    }
    final PluginHostExtensionCallResult result;
    try {
      result = await _hostRuntime.invokeTool(name, arguments);
    } on Object {
      return _callFailure(PluginActivationIssueCode.callbackFailed);
    }
    final errorCode = result.errorCode;
    if (errorCode != null) return _callFailure(_hostCallIssueCode(errorCode));
    return _callSuccess(result.value);
  });

  /// 停用全部贡献、释放 Host 运行时；幂等且之后拒绝再激活。
  Future<void> dispose() => _operationLock.run(() async {
    if (_disposed) return;
    for (final key in _bundles.keys.toList()) {
      await _deactivateRuntime(key);
    }
    _bundles.clear();
    _disposed = true;
    _rebuildTools();
    try {
      await _hostRuntime.dispose();
    } on Object {
      // 释放失败不改变“已释放”语义，避免重复清理或继续暴露工具。
    }
    _emitChanged();
  });

  Future<PluginBundleActivationStatus> _activateLocked(
    InstalledPluginBundle installed,
  ) async {
    final key = installed.bundleId.toLowerCase();
    if (!installed.enabled) {
      final cleanupFailed = await _deactivateRuntime(key);
      final runtime = _bundles[key];
      if (runtime != null) {
        runtime.state = PluginActivationState.inactive;
        runtime.issue = _issue(
          cleanupFailed
              ? PluginActivationIssueCode.deactivationFailed
              : PluginActivationIssueCode.disabled,
        );
      }
      _rebuildTools();
      _emitChanged();
      return _statusFor(installed);
    }

    final existing = _bundles[key];
    if (existing != null &&
        existing.sha256Hex.toLowerCase() == installed.sha256Hex.toLowerCase() &&
        existing.state == PluginActivationState.active) {
      return _statusFor(installed);
    }
    if (existing != null) {
      await _deactivateRuntime(key);
    }

    final runtime = _BundleRuntime(installed: installed);
    _bundles[key] = runtime;
    _emitChanged();
    try {
      return await _activateRuntime(runtime);
    } on Object {
      return _failRuntime(runtime, PluginActivationIssueCode.activationFailed);
    }
  }

  Future<PluginBundleActivationStatus> _activateRuntime(
    _BundleRuntime runtime,
  ) async {
    final installed = runtime.installed;
    Uint8List? bytes;
    try {
      bytes = await _readPackage(installed.sha256Hex);
    } on Object {
      bytes = null;
    }
    if (bytes == null) {
      return _failRuntime(runtime, PluginActivationIssueCode.packageMissing);
    }

    PluginBundleLoadResult? loadResult;
    try {
      loadResult = loadPluginBundle(
        bytes,
        platform: _platform,
        expectedSha256Hex: installed.sha256Hex,
        installedVersions: _manager.installedVersions,
      );
    } on Object {
      loadResult = null;
    }
    if (loadResult == null) {
      return _failRuntime(runtime, PluginActivationIssueCode.packageInvalid);
    }
    if (!loadResult.ok) {
      final actual = loadResult.sha256Hex.toLowerCase();
      final expected = installed.sha256Hex.toLowerCase();
      return _failRuntime(
        runtime,
        actual == expected
            ? PluginActivationIssueCode.packageInvalid
            : PluginActivationIssueCode.sha256Mismatch,
      );
    }
    final loaded = loadResult.bundle;
    if (loaded == null) {
      return _failRuntime(runtime, PluginActivationIssueCode.packageInvalid);
    }
    if (!_identityMatches(loaded, installed)) {
      return _failRuntime(runtime, PluginActivationIssueCode.identityMismatch);
    }
    runtime.loaded = loaded;
    runtime.state = PluginActivationState.activating;

    for (final entry in loaded.entries) {
      final entryRuntime = _EntryRuntime(
        entry: entry,
        kind: _entryKind(entry),
      );
      runtime.entries.add(entryRuntime);
      switch (entryRuntime.kind) {
        case PluginEntryActivationKind.hostExtension:
          await _activateHostEntry(runtime, entryRuntime);
        case PluginEntryActivationKind.mcp:
          await _activateMcpEntry(runtime, entryRuntime);
        case PluginEntryActivationKind.page:
          entryRuntime.state = PluginActivationState.inactive;
      }
    }

    _aggregate(runtime);
    _rebuildTools();
    _emitChanged();
    return _statusFor(installed);
  }

  Future<void> _activateHostEntry(
    _BundleRuntime runtime,
    _EntryRuntime entryRuntime,
  ) async {
    final entry = entryRuntime.entry;
    final effective = _effectivePermissions(runtime.installed, entry);
    final Map<String, Object?> config;
    try {
      config = _manager.configFor(runtime.installed.bundleId);
    } on Object {
      entryRuntime.fail(PluginActivationIssueCode.activationFailed);
      return;
    }
    final PluginHostExtensionActivationResult result;
    try {
      result = await _hostRuntime.activate(
        bundleId: runtime.installed.bundleId,
        entry: entry,
        grantedPermissions: effective,
        config: config,
      );
    } on Object {
      entryRuntime.fail(PluginActivationIssueCode.activationFailed);
      return;
    }
    final errorCode = result.errorCode;
    if (errorCode != null) {
      entryRuntime.fail(_hostActivationIssueCode(errorCode));
      return;
    }
    entryRuntime.hostActivated = true;
    final names = _hostToolNames(runtime, entryRuntime);
    final conflict = names.any((name) {
      final normalized = name.toLowerCase();
      return _reservedToolNames.contains(normalized) ||
          _toolIndex.containsKey(normalized) ||
          runtime.claimedToolNames.contains(normalized);
    });
    if (conflict) {
      try {
        await _hostRuntime.deactivate(
          bundleId: runtime.installed.bundleId,
          pluginId: entry.id,
        );
      } on Object {
        // 冲突路径只关心撤销可见贡献；清理失败不改变本次拒绝结论。
      }
      entryRuntime.hostActivated = false;
      entryRuntime.fail(PluginActivationIssueCode.duplicateRegistration);
      return;
    }
    runtime.claimedToolNames.addAll(names.map((name) => name.toLowerCase()));
    entryRuntime.toolCount = names.length;
    entryRuntime.state = PluginActivationState.active;
  }

  Future<void> _activateMcpEntry(
    _BundleRuntime runtime,
    _EntryRuntime entryRuntime,
  ) async {
    final entry = entryRuntime.entry;
    final loaded = runtime.loaded;
    if (loaded == null) {
      entryRuntime.fail(PluginActivationIssueCode.activationFailed);
      return;
    }
    final effective = _effectivePermissions(runtime.installed, entry);
    final List<McpServerConfig> configs;
    try {
      configs = parseDeclarativeMcpConfig(entry: entry, files: loaded.files);
    } on McpException catch (error) {
      entryRuntime.fail(_mcpIssueCode(error.code));
      return;
    } on Object {
      entryRuntime.fail(PluginActivationIssueCode.mcpConfigInvalid);
      return;
    }
    final McpToolRegistry registry;
    try {
      registry = await McpToolRegistry.connect(
        entry: entry,
        configs: configs,
        policy: McpSecurityPolicy(
          grantedPermissions: effective,
          allowedProcesses: _policy.allowedProcesses,
        ),
        transportFactory: _mcpTransportFactory,
        limits: _mcpLimits,
        reservedToolNames: _policy.reservedToolNames,
      );
    } on McpException catch (error) {
      entryRuntime.fail(_mcpIssueCode(error.code));
      return;
    } on Object {
      entryRuntime.fail(PluginActivationIssueCode.mcpTransport);
      return;
    }
    final names = <String>[
      for (final tool in registry.tools) tool.qualifiedName,
    ];
    final conflict = names.any((name) {
      final normalized = name.toLowerCase();
      return runtime.claimedToolNames.contains(normalized) ||
          _toolIndex.containsKey(normalized);
    });
    if (conflict) {
      try {
        await registry.close();
      } on Object {
        // 冲突路径只关心撤销本次注册；关闭失败不改变拒绝结论。
      }
      entryRuntime.fail(PluginActivationIssueCode.mcpConflict);
      return;
    }
    runtime.claimedToolNames.addAll(names.map((name) => name.toLowerCase()));
    entryRuntime.registry = registry;
    entryRuntime.toolCount = names.length;
    entryRuntime.state = PluginActivationState.active;
  }

  void _aggregate(_BundleRuntime runtime) {
    var anyActive = false;
    var anyFailed = false;
    PluginActivationIssue? firstFailure;
    for (final entry in runtime.entries) {
      if (entry.state == PluginActivationState.active) anyActive = true;
      if (entry.state == PluginActivationState.failed) {
        anyFailed = true;
        firstFailure ??= entry.issue;
      }
    }
    if (anyActive) {
      runtime.state = PluginActivationState.active;
    } else if (anyFailed) {
      runtime.state = PluginActivationState.failed;
    } else {
      runtime.state = PluginActivationState.inactive;
    }
    runtime.issue = firstFailure;
  }

  Future<PluginBundleActivationStatus> _failRuntime(
    _BundleRuntime runtime,
    PluginActivationIssueCode code,
  ) async {
    await _cleanupRuntime(runtime);
    runtime.state = PluginActivationState.failed;
    runtime.issue = _issue(code);
    _rebuildTools();
    _emitChanged();
    return _statusFor(runtime.installed);
  }

  Future<bool> _deactivateRuntime(String key) async {
    final runtime = _bundles[key];
    if (runtime == null) return false;
    final cleanupFailed = await _cleanupRuntime(runtime);
    runtime.state = PluginActivationState.inactive;
    runtime.issue = cleanupFailed
        ? _issue(PluginActivationIssueCode.deactivationFailed)
        : null;
    return cleanupFailed;
  }

  Future<bool> _cleanupRuntime(_BundleRuntime runtime) async {
    var cleanupFailed = false;
    runtime.claimedToolNames.clear();
    // 先关闭 MCP 会话（可能持有进程/网络），再撤销 Host 扩展贡献；
    // 两类内部都按入口逆序清理，单个失败不阻断其余清理。
    for (final entry in runtime.entries.reversed) {
      if (entry.kind != PluginEntryActivationKind.mcp) continue;
      final registry = entry.registry;
      entry.registry = null;
      if (registry != null) {
        try {
          await registry.close();
        } on Object {
          cleanupFailed = true;
        }
      }
      if (entry.state == PluginActivationState.active) {
        entry.state = PluginActivationState.inactive;
      }
      entry.toolCount = 0;
    }
    for (final entry in runtime.entries.reversed) {
      if (entry.kind != PluginEntryActivationKind.hostExtension ||
          !entry.hostActivated) {
        continue;
      }
      entry.hostActivated = false;
      // Host 运行时把 effect 清理失败隔离为诊断而不抛出；先记下旧诊断，
      // 再从新增诊断里识别本 owner 的 cleanupFailed/timeout。
      final diagnosticsBefore = List<PluginHostExtensionDiagnostic>.of(
        _hostRuntime.diagnostics,
      );
      try {
        await _hostRuntime.deactivate(
          bundleId: runtime.installed.bundleId,
          pluginId: entry.entry.id,
        );
      } on Object {
        cleanupFailed = true;
      }
      for (final diagnostic in _hostRuntime.diagnostics) {
        if (diagnosticsBefore.any(
          (existing) => identical(existing, diagnostic),
        )) {
          continue;
        }
        if (diagnostic.bundleId.toLowerCase() == runtime.key &&
            diagnostic.pluginId == entry.entry.id &&
            (diagnostic.code ==
                    PluginHostExtensionDiagnosticCode.cleanupFailed ||
                diagnostic.code == PluginHostExtensionDiagnosticCode.timeout)) {
          cleanupFailed = true;
        }
      }
      if (entry.state == PluginActivationState.active) {
        entry.state = PluginActivationState.inactive;
      }
      entry.toolCount = 0;
    }
    return cleanupFailed;
  }

  void _rebuildTools() {
    final tools = <PluginAgentTool>[];
    final index = <String, _ToolRegistration>{};
    final hostSnapshot = _hostRuntime.snapshot;
    for (final runtime in _bundles.values) {
      if (runtime.state != PluginActivationState.active) continue;
      for (final entry in runtime.entries) {
        if (entry.state != PluginActivationState.active) continue;
        switch (entry.kind) {
          case PluginEntryActivationKind.mcp:
            final registry = entry.registry;
            if (registry == null) continue;
            for (final tool in registry.tools) {
              final normalized = tool.qualifiedName.toLowerCase();
              if (index.containsKey(normalized)) continue;
              index[normalized] = _ToolRegistration(
                bundleKey: runtime.key,
                pluginId: entry.entry.id,
                kind: PluginAgentToolKind.mcp,
              );
              tools.add(
                PluginAgentTool(
                  name: tool.qualifiedName,
                  bundleId: runtime.installed.bundleId,
                  pluginId: entry.entry.id,
                  kind: PluginAgentToolKind.mcp,
                  description: _boundedDescription(tool.description),
                  inputSchema: _boundedToolSchema(tool.inputSchema),
                ),
              );
            }
          case PluginEntryActivationKind.hostExtension:
            if (!entry.hostActivated) continue;
            for (final registration in hostSnapshot.tools) {
              if (registration.bundleId.toLowerCase() != runtime.key ||
                  registration.pluginId != entry.entry.id) {
                continue;
              }
              final normalized = registration.name.toLowerCase();
              if (index.containsKey(normalized)) continue;
              index[normalized] = _ToolRegistration(
                bundleKey: runtime.key,
                pluginId: entry.entry.id,
                kind: PluginAgentToolKind.hostExtension,
              );
              tools.add(
                PluginAgentTool(
                  name: registration.name,
                  bundleId: runtime.installed.bundleId,
                  pluginId: entry.entry.id,
                  kind: PluginAgentToolKind.hostExtension,
                ),
              );
            }
          case PluginEntryActivationKind.page:
            break;
        }
      }
    }
    tools.sort((left, right) => left.name.compareTo(right.name));
    _tools = List<PluginAgentTool>.unmodifiable(tools);
    _toolIndex = Map<String, _ToolRegistration>.unmodifiable(index);
  }

  List<String> _hostToolNames(
    _BundleRuntime runtime,
    _EntryRuntime entryRuntime,
  ) {
    final snapshot = _hostRuntime.snapshot;
    return <String>[
      for (final registration in snapshot.tools)
        if (registration.bundleId.toLowerCase() == runtime.key &&
            registration.pluginId == entryRuntime.entry.id)
          registration.name,
    ];
  }

  Set<String> _effectivePermissions(
    InstalledPluginBundle installed,
    LoadedPluginEntry entry,
  ) {
    final granted = <String>{};
    for (final permission in entry.permissions) {
      if (installed.grantedPermissions.contains(permission) &&
          _policy.grantedScopes.contains(permission)) {
        granted.add(permission);
      }
    }
    return Set<String>.unmodifiable(granted);
  }

  PluginBundleActivationStatus _statusFor(InstalledPluginBundle installed) {
    final runtime = _bundles[installed.bundleId.toLowerCase()];
    if (runtime != null) {
      return PluginBundleActivationStatus(
        bundleId: installed.bundleId,
        sha256Hex: installed.sha256Hex,
        enabled: installed.enabled,
        state: runtime.state,
        issue: runtime.issue,
        entries: runtime.entries.isEmpty
            ? _deriveEntries(installed)
            : <PluginEntryActivationStatus>[
                for (final entry in runtime.entries) entry.toStatus(),
              ],
      );
    }
    return PluginBundleActivationStatus(
      bundleId: installed.bundleId,
      sha256Hex: installed.sha256Hex,
      enabled: installed.enabled,
      state: PluginActivationState.inactive,
      issue: installed.enabled
          ? null
          : _issue(PluginActivationIssueCode.disabled),
      entries: _deriveEntries(installed),
    );
  }

  List<PluginEntryActivationStatus> _deriveEntries(
    InstalledPluginBundle installed,
  ) => <PluginEntryActivationStatus>[
    for (final entry in installed.entries)
      PluginEntryActivationStatus(
        pluginId: entry.id,
        runtime: entry.runtime,
        entry: entry.entry,
        kind: _entryKind(entry),
        state: PluginActivationState.inactive,
      ),
  ];

  ({InstalledPluginBundle? bundle, bool unreadable}) _findInstalled(
    String bundleId,
  ) {
    final List<InstalledPluginBundle> installed;
    try {
      installed = _manager.installed;
    } on Object {
      return (bundle: null, unreadable: true);
    }
    final normalized = bundleId.toLowerCase();
    for (final bundle in installed) {
      if (bundle.bundleId.toLowerCase() == normalized) {
        return (bundle: bundle, unreadable: false);
      }
    }
    return (bundle: null, unreadable: false);
  }

  PluginBundleActivationStatus _failedStatus(
    String bundleId,
    String sha256Hex,
    bool enabled,
    PluginActivationIssueCode code,
  ) => PluginBundleActivationStatus(
    bundleId: bundleId,
    sha256Hex: sha256Hex,
    enabled: enabled,
    state: PluginActivationState.failed,
    issue: _issue(code),
    entries: const <PluginEntryActivationStatus>[],
  );

  PluginBundleActivationStatus _disposedStatus(String bundleId) =>
      _failedStatus(bundleId, '', false, PluginActivationIssueCode.disposed);

  PluginAgentToolCallResult _callSuccess(Object? value) =>
      PluginAgentToolCallResult(value: value);

  PluginAgentToolCallResult _callFailure(PluginActivationIssueCode code) =>
      PluginAgentToolCallResult(issue: _issue(code));

  void _emitChanged() {
    final callback = _onChanged;
    if (callback == null) return;
    try {
      callback(snapshot);
    } on Object {
      // 观察者异常隔离：状态已经提交，回调不得反向影响服务。
    }
  }

  String? _boundedDescription(String? description) {
    if (description == null || description.isEmpty) return null;
    return description.length <= _maxToolDescriptionLength ? description : null;
  }

  Map<String, Object?> _boundedToolSchema(Map<String, Object?> schema) {
    try {
      var nodes = 0;
      Object? freeze(Object? current, int depth) {
        if (depth > _maxToolSchemaDepth ||
            ++nodes > _maxToolSchemaNodes) {
          throw const FormatException('工具元数据超出边界');
        }
        if (current == null || current is String || current is bool) {
          return current;
        }
        if (current is num) {
          if (!current.isFinite) {
            throw const FormatException('工具元数据数字必须有限');
          }
          return current;
        }
        if (current is Map<Object?, Object?>) {
          final result = <String, Object?>{};
          for (final entry in current.entries) {
            final key = entry.key;
            if (key is! String) {
              throw const FormatException('工具元数据键必须是字符串');
            }
            result[key] = freeze(entry.value, depth + 1);
          }
          return Map<String, Object?>.unmodifiable(result);
        }
        if (current is List<Object?>) {
          return List<Object?>.unmodifiable(
            current.map((item) => freeze(item, depth + 1)),
          );
        }
        throw const FormatException('工具元数据必须是 JSON');
      }

      final frozen = freeze(schema, 0);
      final encoded = jsonEncode(frozen);
      if (utf8.encode(encoded).length > _maxToolSchemaBytes) {
        return const <String, Object?>{};
      }
      return frozen! as Map<String, Object?>;
    } on Object {
      return const <String, Object?>{};
    }
  }
}

PluginEntryActivationKind _entryKind(LoadedPluginEntry entry) {
  switch (entry.runtime) {
    case PluginRuntime.dart:
      return PluginEntryActivationKind.hostExtension;
    case PluginRuntime.declarative:
      if (entry.permissions.contains('mcp')) {
        return PluginEntryActivationKind.mcp;
      }
      return PluginEntryActivationKind.page;
    case PluginRuntime.webview:
      return PluginEntryActivationKind.page;
  }
}

bool _identityMatches(
  LoadedPluginBundle loaded,
  InstalledPluginBundle installed,
) {
  if (loaded.bundle.id.toLowerCase() != installed.bundleId.toLowerCase()) {
    return false;
  }
  final loadedIds = <String>{
    for (final entry in loaded.entries) entry.id.toLowerCase(),
  };
  final installedIds = <String>{
    for (final entry in installed.entries) entry.id.toLowerCase(),
  };
  if (loadedIds.length != installedIds.length) return false;
  return loadedIds.containsAll(installedIds);
}

PluginActivationIssue _issue(PluginActivationIssueCode code) =>
    PluginActivationIssue(code, _issueMessage(code));

String _issueMessage(PluginActivationIssueCode code) => switch (code) {
  PluginActivationIssueCode.disposed => '激活服务已释放',
  PluginActivationIssueCode.stateUnreadable => '无法读取插件安装状态',
  PluginActivationIssueCode.notInstalled => '插件未安装',
  PluginActivationIssueCode.disabled => '插件已停用',
  PluginActivationIssueCode.packageMissing => '插件包文件缺失',
  PluginActivationIssueCode.packageInvalid => '插件包校验失败',
  PluginActivationIssueCode.sha256Mismatch => '插件包 sha256 与安装记录不一致',
  PluginActivationIssueCode.identityMismatch => '插件包身份与安装记录不一致',
  PluginActivationIssueCode.unsupportedRuntime => '插件入口运行档位不受支持',
  PluginActivationIssueCode.missingEntry => '插件入口缺失',
  PluginActivationIssueCode.factoryNotFound => '未找到受信任的宿主扩展工厂',
  PluginActivationIssueCode.permissionDenied => '插件权限不足',
  PluginActivationIssueCode.missingDependency => '缺少宿主注入的依赖服务',
  PluginActivationIssueCode.activationFailed => '插件激活失败',
  PluginActivationIssueCode.callbackFailed => '插件回调失败',
  PluginActivationIssueCode.timeout => '插件操作超时',
  PluginActivationIssueCode.duplicateRegistration => '插件贡献名称重复',
  PluginActivationIssueCode.invalidResult => '插件输入或返回结果不是合法 JSON',
  PluginActivationIssueCode.mcpConfigInvalid => 'MCP 配置无效',
  PluginActivationIssueCode.mcpPermissionDenied => 'MCP 权限不足',
  PluginActivationIssueCode.mcpNetworkDenied => 'MCP 网络授权不足',
  PluginActivationIssueCode.mcpProcessDenied => 'MCP 进程启动未获精确授权',
  PluginActivationIssueCode.mcpUnsupportedPlatform => '当前平台不支持该 MCP 传输',
  PluginActivationIssueCode.mcpTransport => 'MCP 传输失败',
  PluginActivationIssueCode.mcpConflict => 'MCP 工具名称冲突',
  PluginActivationIssueCode.mcpClosed => 'MCP 会话已关闭',
  PluginActivationIssueCode.mcpLimitExceeded => 'MCP 配置或结果超出限制',
  PluginActivationIssueCode.mcpMalformedResponse => 'MCP 响应不合法',
  PluginActivationIssueCode.mcpRemoteError => 'MCP 服务器返回错误',
  PluginActivationIssueCode.mcpTimeout => 'MCP 请求超时',
  PluginActivationIssueCode.mcpUnknownTool => '未找到可调用的插件工具',
  PluginActivationIssueCode.deactivationFailed => '插件停用时清理失败',
};

PluginActivationIssueCode _hostActivationIssueCode(
  PluginHostExtensionErrorCode code,
) {
  switch (code) {
    case PluginHostExtensionErrorCode.inactive:
      return PluginActivationIssueCode.activationFailed;
    case PluginHostExtensionErrorCode.unsupportedRuntime:
      return PluginActivationIssueCode.unsupportedRuntime;
    case PluginHostExtensionErrorCode.missingEntry:
      return PluginActivationIssueCode.missingEntry;
    case PluginHostExtensionErrorCode.factoryNotFound:
      return PluginActivationIssueCode.factoryNotFound;
    case PluginHostExtensionErrorCode.duplicateOwner:
      return PluginActivationIssueCode.duplicateRegistration;
    case PluginHostExtensionErrorCode.permissionDenied:
      return PluginActivationIssueCode.permissionDenied;
    case PluginHostExtensionErrorCode.missingDependency:
      return PluginActivationIssueCode.missingDependency;
    case PluginHostExtensionErrorCode.invalidInput:
      return PluginActivationIssueCode.activationFailed;
    case PluginHostExtensionErrorCode.invalidResult:
      return PluginActivationIssueCode.invalidResult;
    case PluginHostExtensionErrorCode.duplicateRegistration:
      return PluginActivationIssueCode.duplicateRegistration;
    case PluginHostExtensionErrorCode.activationFailed:
      return PluginActivationIssueCode.activationFailed;
    case PluginHostExtensionErrorCode.callbackFailed:
      return PluginActivationIssueCode.callbackFailed;
    case PluginHostExtensionErrorCode.timeout:
      return PluginActivationIssueCode.timeout;
    case PluginHostExtensionErrorCode.notFound:
      return PluginActivationIssueCode.activationFailed;
  }
}

PluginActivationIssueCode _hostCallIssueCode(
  PluginHostExtensionErrorCode code,
) {
  switch (code) {
    case PluginHostExtensionErrorCode.permissionDenied:
      return PluginActivationIssueCode.mcpPermissionDenied;
    case PluginHostExtensionErrorCode.invalidInput:
      return PluginActivationIssueCode.invalidResult;
    case PluginHostExtensionErrorCode.invalidResult:
      return PluginActivationIssueCode.invalidResult;
    case PluginHostExtensionErrorCode.duplicateRegistration:
      return PluginActivationIssueCode.duplicateRegistration;
    case PluginHostExtensionErrorCode.callbackFailed:
      return PluginActivationIssueCode.callbackFailed;
    case PluginHostExtensionErrorCode.timeout:
      return PluginActivationIssueCode.timeout;
    case PluginHostExtensionErrorCode.notFound:
      return PluginActivationIssueCode.mcpUnknownTool;
    case PluginHostExtensionErrorCode.inactive:
      return PluginActivationIssueCode.mcpClosed;
    case PluginHostExtensionErrorCode.unsupportedRuntime:
    case PluginHostExtensionErrorCode.missingEntry:
    case PluginHostExtensionErrorCode.factoryNotFound:
    case PluginHostExtensionErrorCode.duplicateOwner:
    case PluginHostExtensionErrorCode.activationFailed:
      return PluginActivationIssueCode.callbackFailed;
    case PluginHostExtensionErrorCode.missingDependency:
      return PluginActivationIssueCode.missingDependency;
  }
}

PluginActivationIssueCode _mcpIssueCode(McpIssueCode code) {
  switch (code) {
    case McpIssueCode.invalidConfig:
      return PluginActivationIssueCode.mcpConfigInvalid;
    case McpIssueCode.invalidParams:
      return PluginActivationIssueCode.invalidResult;
    case McpIssueCode.permissionDenied:
      return PluginActivationIssueCode.mcpPermissionDenied;
    case McpIssueCode.networkDenied:
      return PluginActivationIssueCode.mcpNetworkDenied;
    case McpIssueCode.processDenied:
      return PluginActivationIssueCode.mcpProcessDenied;
    case McpIssueCode.unsupportedPlatform:
      return PluginActivationIssueCode.mcpUnsupportedPlatform;
    case McpIssueCode.malformedResponse:
      return PluginActivationIssueCode.mcpMalformedResponse;
    case McpIssueCode.remoteError:
      return PluginActivationIssueCode.mcpRemoteError;
    case McpIssueCode.timeout:
      return PluginActivationIssueCode.mcpTimeout;
    case McpIssueCode.tooLarge:
      return PluginActivationIssueCode.mcpLimitExceeded;
    case McpIssueCode.limitExceeded:
      return PluginActivationIssueCode.mcpLimitExceeded;
    case McpIssueCode.conflict:
      return PluginActivationIssueCode.mcpConflict;
    case McpIssueCode.unknownTool:
      return PluginActivationIssueCode.mcpUnknownTool;
    case McpIssueCode.closed:
      return PluginActivationIssueCode.mcpClosed;
    case McpIssueCode.httpFailure:
      return PluginActivationIssueCode.mcpTransport;
    case McpIssueCode.transport:
      return PluginActivationIssueCode.mcpTransport;
  }
}

final class _BundleRuntime {
  _BundleRuntime({required this.installed}) : sha256Hex = installed.sha256Hex;

  final InstalledPluginBundle installed;
  final String sha256Hex;
  final List<_EntryRuntime> entries = <_EntryRuntime>[];
  final Set<String> claimedToolNames = <String>{};
  LoadedPluginBundle? loaded;
  PluginActivationState state = PluginActivationState.activating;
  PluginActivationIssue? issue;

  String get key => installed.bundleId.toLowerCase();
}

final class _EntryRuntime {
  _EntryRuntime({required this.entry, required this.kind});

  final LoadedPluginEntry entry;
  final PluginEntryActivationKind kind;
  PluginActivationState state = PluginActivationState.inactive;
  PluginActivationIssue? issue;
  int toolCount = 0;
  McpToolRegistry? registry;
  bool hostActivated = false;

  void fail(PluginActivationIssueCode code) {
    state = PluginActivationState.failed;
    issue = _issue(code);
  }

  PluginEntryActivationStatus toStatus() => PluginEntryActivationStatus(
    pluginId: entry.id,
    runtime: entry.runtime,
    entry: entry.entry,
    kind: kind,
    state: state,
    issue: issue,
    toolCount: toolCount,
  );
}

final class _ToolRegistration {
  const _ToolRegistration({
    required this.bundleKey,
    required this.pluginId,
    required this.kind,
  });

  final String bundleKey;
  final String pluginId;
  final PluginAgentToolKind kind;
}
