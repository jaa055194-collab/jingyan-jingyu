/// 插件 inventory：把管理器快照投影为可展示的只读状态。
///
/// 这里不伪造运行状态：页面可运行只有在“已启用、兼容、Android WebView、
/// 包文件证据存在”同时成立时才标为 pageReady；其余为 metadataOnly。
library;

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_compatibility.dart';
import 'plugin_manager.dart';

/// 插件当前可解释状态。
enum PluginInventoryPhase {
  /// 已停用。
  disabled,

  /// 宿主运行时不兼容。
  incompatible,

  /// 包文件证据明确缺失。
  missingPackage,

  /// 具备 Android 页面启动所需的全部本机前置条件。
  pageReady,

  /// 只有元数据，不能据此声称插件正在运行。
  metadataOnly,
}

/// 一个 bundle 的只读 inventory 行。
class PluginInventoryRow {
  const PluginInventoryRow({
    required this.bundle,
    required this.compatibility,
    required this.packageAvailable,
    required this.phase,
  });

  final InstalledPluginBundle bundle;
  final PluginCompatibility compatibility;

  /// 包文件存在证据；未读取文件系统时为 null。
  final bool? packageAvailable;

  final PluginInventoryPhase phase;

  /// 只有 [phase] 为 pageReady 才可被平台启动；不等于当前已经运行。
  bool get pageRuntimeAvailable => phase == PluginInventoryPhase.pageReady;

  String? get runtimeRequirement => compatibility.requirement;
}

/// 一个时间点上的插件 inventory 快照。
class PluginInventorySnapshot {
  const PluginInventorySnapshot({required this.rows, required this.readError});

  final List<PluginInventoryRow> rows;

  /// 管理器读取失败（如坏快照）；不能把错误当作空状态。
  final String? readError;

  int get installedCount => rows.length;
  int get enabledCount => rows.where((row) => row.bundle.enabled).length;
  int get incompatibleCount =>
      rows.where((row) => !row.compatibility.allowed).length;
  int get pageReadyCount => rows.where((row) => row.pageRuntimeAvailable).length;
}

/// 从 [PluginManager] 当前快照构造只读 inventory。
PluginInventorySnapshot buildPluginInventory(
  PluginManager manager, {
  String runtimeVersion = jingyuPluginRuntimeVersion,
  Map<String, List<String>> exemptions = const <String, List<String>>{},
  String platform = 'android',
  Map<String, bool> packageAvailability = const <String, bool>{},
}) {
  final rows = <PluginInventoryRow>[];
  for (final bundle in manager.installed) {
    final compatibility = evaluatePluginCompatibilityValues(
      bundleId: bundle.bundleId,
      version: bundle.version,
      runtimeVersion: runtimeVersion,
      requirement: bundle.hostVersionConstraintRaw,
      exemptions: exemptions,
    );
    final packageAvailable = packageAvailability[bundle.bundleId.toLowerCase()] ??
        packageAvailability[bundle.bundleId];
    final hasWebview = bundle.entries.any(
      (entry) => entry.runtime == PluginRuntime.webview,
    );
    final PluginInventoryPhase phase;
    if (!bundle.enabled) {
      phase = PluginInventoryPhase.disabled;
    } else if (!compatibility.allowed) {
      phase = PluginInventoryPhase.incompatible;
    } else if (packageAvailable == false) {
      phase = PluginInventoryPhase.missingPackage;
    } else if (platform == 'android' &&
        hasWebview &&
        packageAvailable == true) {
      phase = PluginInventoryPhase.pageReady;
    } else {
      phase = PluginInventoryPhase.metadataOnly;
    }
    rows.add(
      PluginInventoryRow(
        bundle: bundle,
        compatibility: compatibility,
        packageAvailable: packageAvailable,
        phase: phase,
      ),
    );
  }
  return PluginInventorySnapshot(
    rows: List<PluginInventoryRow>.unmodifiable(rows),
    readError: manager.lastLoadError,
  );
}