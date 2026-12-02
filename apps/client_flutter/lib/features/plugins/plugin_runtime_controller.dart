import 'dart:io';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';

import '../../data/plugin_state_store.dart';
import 'plugin_runtime_staging.dart';

/// 页面插件无法启动的可解释原因。
enum PluginLaunchProblem {
  unsupportedPlatform,
  stateUnreadable,
  notInstalled,
  disabled,
  noWebviewEntry,
  packageMissing,
  packageInvalid,
  stagingFailed,
}

/// 一次页面插件启动失败。
class PluginLaunchFailure {
  const PluginLaunchFailure(this.code, this.message);

  final PluginLaunchProblem code;
  final String message;

  @override
  String toString() => 'PluginLaunchFailure(${code.name}: $message)';
}

/// 已准备完成的页面插件：包已安全暂存，入口描述已生成。
class PluginPageTarget {
  const PluginPageTarget({
    required this.bundle,
    required this.loaded,
    required this.entry,
    required this.launch,
    required this.stagedRoot,
  });

  final InstalledPluginBundle bundle;
  final LoadedPluginBundle loaded;
  final LoadedPluginEntry entry;
  final PluginWebLaunch launch;
  final Directory stagedRoot;
}

/// 页面插件启动结果：成功带 target，失败带可读原因。
class PluginLaunchResult {
  const PluginLaunchResult.success(this.target) : failure = null;

  const PluginLaunchResult.failure(this.failure) : target = null;

  final PluginPageTarget? target;
  final PluginLaunchFailure? failure;

  bool get ok => target != null;
}

/// 把已安装 bundle 变为可交给 Android 页面宿主的启动目标。
///
/// 只做本机读取、校验和暂存；不创建 WebView，也不访问网络。真正的
/// 沙箱会话由页面 widget 在平台视图创建后打开。
class PluginRuntimeController {
  PluginRuntimeController({
    required this.manager,
    required this.packages,
    required this.stagingRoot,
    required this.platform,
    bool? supportedOverride,
    PluginOperationLock? operationLock,
  }) : supported = supportedOverride ?? Platform.isAndroid,
       _operationLock = operationLock ?? PluginOperationLock();

  final PluginManager manager;
  final PluginPackageStore packages;
  final Directory stagingRoot;
  final String platform;
  PluginOperationLock _operationLock;

  PluginOperationLock get operationLock => _operationLock;

  /// Called by the owning controller before any operation starts.
  void adoptOperationLock(PluginOperationLock lock) {
    if (identical(lock, _operationLock)) return;
    _operationLock = lock;
  }

  /// 当前平台是否具备页面运行适配器（Android 已接入；Windows 待接）。
  final bool supported;

  PluginLaunchResult _failure(PluginLaunchProblem code, String message) =>
      PluginLaunchResult.failure(PluginLaunchFailure(code, message));

  /// 读取、重新校验、解包并暂存指定 bundle。
  Future<PluginLaunchResult> prepare(String bundleId) =>
      _operationLock.run(() => _prepareUnlocked(bundleId));

  Future<PluginLaunchResult> _prepareUnlocked(String bundleId) async {
    if (!supported) {
      return _failure(
        PluginLaunchProblem.unsupportedPlatform,
        '当前平台尚未接入插件页面运行适配器',
      );
    }
    if (manager.lastLoadError != null) {
      return _failure(
        PluginLaunchProblem.stateUnreadable,
        '插件状态不可读：${manager.lastLoadError}',
      );
    }
    final normalized = bundleId.toLowerCase();
    InstalledPluginBundle? installed;
    for (final bundle in manager.installed) {
      if (bundle.bundleId.toLowerCase() == normalized) {
        installed = bundle;
        break;
      }
    }
    if (installed == null) {
      return _failure(PluginLaunchProblem.notInstalled, '插件未安装');
    }
    if (!installed.enabled) {
      return _failure(PluginLaunchProblem.disabled, '插件已停用，请先启用');
    }
    final webEntries = installed.entries
        .where((entry) => entry.runtime == PluginRuntime.webview)
        .toList(growable: false);
    if (webEntries.isEmpty) {
      return _failure(PluginLaunchProblem.noWebviewEntry, '该插件没有 WebView 页面入口');
    }

    final bytes = await packages.readPackage(installed.sha256Hex);
    if (bytes == null) {
      return _failure(PluginLaunchProblem.packageMissing, '插件包文件缺失；请重新导入该插件');
    }

    final loadedResult = loadPluginBundle(
      bytes,
      platform: platform,
      installedVersions: manager.installedVersions,
      expectedSha256Hex: installed.sha256Hex,
    );
    if (!loadedResult.ok || loadedResult.bundle == null) {
      final message = loadedResult.issues.isEmpty
          ? '插件包校验失败'
          : loadedResult.issues.first.message;
      return _failure(PluginLaunchProblem.packageInvalid, message);
    }
    final loaded = loadedResult.bundle!;
    LoadedPluginEntry? entry;
    for (final candidate in loaded.entries) {
      if (candidate.id.toLowerCase() == webEntries.first.id.toLowerCase() &&
          candidate.runtime == PluginRuntime.webview) {
        entry = candidate;
        break;
      }
    }
    if (entry == null) {
      return _failure(
        PluginLaunchProblem.noWebviewEntry,
        '插件包内的 WebView 入口已不存在',
      );
    }

    Directory staged;
    try {
      staged = await PluginRuntimeStager(stagingRoot).stage(loaded);
    } on Object catch (error) {
      return _failure(PluginLaunchProblem.stagingFailed, '插件资源暂存失败：$error');
    }

    final PluginWebLaunch launch;
    try {
      launch = PluginWebLaunch.forEntry(
        bundle: loaded,
        entry: entry,
        grantedPermissions: installed.grantedPermissions,
      );
    } on ArgumentError catch (error) {
      return _failure(
        PluginLaunchProblem.packageInvalid,
        '插件入口不合法：${error.message}',
      );
    }
    return PluginLaunchResult.success(
      PluginPageTarget(
        bundle: installed,
        loaded: loaded,
        entry: entry,
        launch: launch,
        stagedRoot: staged,
      ),
    );
  }

  /// Resolve a registered slot to an entry in the same already validated bundle.
  /// A host component uses the plugin's normal page entry; a WebView slot may
  /// select another safe package file, which is checked against loaded.files.
  Future<PluginLaunchResult> prepareSlot(PluginSlotRegistration registration) =>
      _operationLock.run(() => _prepareSlotUnlocked(registration));

  Future<PluginLaunchResult> _prepareSlotUnlocked(
    PluginSlotRegistration registration,
  ) async {
    final prepared = await _prepareUnlocked(registration.bundleId);
    if (!prepared.ok) return prepared;
    final target = prepared.target!;
    LoadedPluginEntry? source;
    for (final candidate in target.loaded.entries) {
      if (candidate.id.toLowerCase() == registration.pluginId.toLowerCase()) {
        source = candidate;
        break;
      }
    }
    if (source == null) {
      return _failure(
        PluginLaunchProblem.noWebviewEntry,
        'slot owner 在插件包内不存在',
      );
    }
    final selectedEntry = registration.kind == PluginSlotRegistry.webviewKind
        ? registration.entryUrl
        : source.entry;
    if (selectedEntry == null ||
        !target.loaded.files.containsKey(selectedEntry)) {
      return _failure(
        PluginLaunchProblem.packageInvalid,
        'slot 入口文件不存在：${selectedEntry ?? '(null)'}',
      );
    }
    final entry = LoadedPluginEntry(
      id: source.id,
      runtime: source.runtime,
      entry: selectedEntry,
      slots: source.slots,
      permissions: source.permissions,
      configSchema: source.configSchema,
      configSchemaJson: source.configSchemaJson,
      network: source.network,
    );
    try {
      return PluginLaunchResult.success(
        PluginPageTarget(
          bundle: target.bundle,
          loaded: target.loaded,
          entry: entry,
          launch: PluginWebLaunch.forEntry(
            bundle: target.loaded,
            entry: entry,
            grantedPermissions: target.bundle.grantedPermissions,
          ),
          stagedRoot: target.stagedRoot,
        ),
      );
    } on ArgumentError catch (error) {
      return _failure(
        PluginLaunchProblem.packageInvalid,
        'slot 入口不合法：${error.message}',
      );
    }
  }
}
