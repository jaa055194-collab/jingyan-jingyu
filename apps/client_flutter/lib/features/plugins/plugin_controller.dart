import 'package:flutter/foundation.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';

import '../../data/plugin_market_repository.dart';
import '../../data/plugin_state_store.dart';
import 'plugin_runtime_controller.dart';
import 'plugin_production_service.dart';

/// 从平台文件选择器拿到的一个插件包（已读入内存）。
class PickedPluginPackage {
  const PickedPluginPackage({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;

  int get sizeBytes => bytes.length;
}

/// 插件选择回调，测试可注入；生产环境由 `NativePlatform.pickAttachment('file')`
/// 读取本地路径后构造。
typedef PluginPackagePicker = Future<PickedPluginPackage?> Function();

/// 插件中心 UI 控制器：组合 [PluginManager] 与 [PrivatePluginMarket]。
///
/// 所有变更都走管理器/市场的业务规则（版本递增、依赖、权限、原子保存），
/// controller 只负责 UI 需要的编排、错误汇总与 `notifyListeners()`。
class PluginController extends ChangeNotifier {
  PluginController({
    required this.manager,
    required this.market,
    required this.packages,
    required this.platform,
    this.packageFiles,
    this.packagePicker,
    this.runtime,
    PluginSlotRegistry? slotRegistry,
    PluginProductionService? production,
  }) : slots = slotRegistry ?? PluginSlotRegistry(),
       production =
           production ??
           PluginProductionService(
             manager: manager,
             platform: platform,
             packageFiles: packageFiles,
           ) {
    slots.onChanged = _notify;
    runtime?.adoptOperationLock(_operationLock);
  }

  final PluginProductionService production;
  final PluginOperationLock _operationLock = PluginOperationLock();

  /// Shared with page preparation and future runtime adapters.
  PluginOperationLock get operationLock => _operationLock;

  /// Host-owned registry for schema-driven and constrained WebView slots.
  final PluginSlotRegistry slots;

  final PluginManager manager;
  final PrivatePluginMarket market;
  final PluginMarketPackageRepository packages;
  final String platform;

  /// 安装成功后落盘的插件包字节存储（可选；为空时只保存元数据）。
  final PluginPackageStore? packageFiles;

  /// 页面插件运行编排（可选；测试和未接入平台时为空）。
  final PluginRuntimeController? runtime;

  /// 可选的文件选择注入（测试用）。
  final PluginPackagePicker? packagePicker;

  /// 当前平台是否可运行 Android WebView 页面插件。
  bool get canLaunchPlugins => runtime?.supported ?? false;

  /// 读取、校验并暂存页面插件；失败返回可读原因，不抛给 UI。
  Future<PluginLaunchResult?> prepareLaunch(String bundleId) async {
    final controller = runtime;
    if (controller == null) return null;
    return controller.prepare(bundleId);
  }

  bool _initializing = false;
  bool _ready = false;
  bool _started = false;
  bool _disposed = false;
  String? _packageFileNotice;

  /// 初始化进行中。
  bool get initializing => _initializing;

  /// 管理器与市场均已尝试恢复（即使恢复失败也为 true）。
  bool get ready => _ready;

  /// 管理器或市场恢复时的错误（坏快照等）。
  String? get loadError {
    final managerError = manager.lastLoadError;
    final marketError = market.lastLoadError;
    if (managerError == null) return marketError;
    if (marketError == null) return managerError;
    return '插件状态：$managerError\n市场状态：$marketError';
  }

  /// 状态不可读（坏快照等）时禁止写操作，避免静默覆盖原文件。
  bool get canWrite => loadError == null;

  /// 是否注入了文件选择器；未注入时 UI 显示不可用，不能静默无响应。
  bool get canPick => packagePicker != null;

  /// 最近一次安装后包文件落盘失败的提示（成功后仍保留管理器结果）。
  String? get packageFileNotice => _packageFileNotice;

  List<InstalledPluginBundle> get installed => manager.installed;

  List<PrivatePluginMarketEntry> get marketEntries => market.entries;

  InstalledPluginBundle? installedBundle(String bundleId) {
    final normalized = bundleId.toLowerCase();
    for (final bundle in manager.installed) {
      if (bundle.bundleId.toLowerCase() == normalized) return bundle;
    }
    return null;
  }

  Map<String, Object?> configFor(String bundleId) =>
      manager.configFor(bundleId);

  Map<String, Object?> configDefaults(String bundleId) =>
      manager.configDefaults(bundleId);

  PluginConfigSchema? configSchemaFor(String bundleId) =>
      manager.configSchemaFor(bundleId);

  /// Save schema-validated bundle config and refresh every listening surface.
  Future<PluginInstallOutcome> setConfig(
    String bundleId,
    Map<String, Object?> value,
  ) => _operationLock.run(() => _setConfigUnlocked(bundleId, value));

  Future<PluginInstallOutcome> _setConfigUnlocked(
    String bundleId,
    Map<String, Object?> value,
  ) async {
    if (!canWrite) {
      return const PluginInstallOutcome(
        ok: false,
        issue: PluginManagerIssue(
          PluginManagerIssueCode.invalidState,
          '插件状态不可读，未写入配置',
        ),
      );
    }
    final outcome = await manager.setConfig(bundleId, value);
    if (outcome.ok) _notify();
    return outcome;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 恢复管理器与市场状态；可重复调用，但只执行一次真正的 restore。
  Future<void> initialize() async {
    if (_started || _disposed) return;
    _started = true;
    _initializing = true;
    _notify();
    try {
      await manager.restore();
      await market.restore();
    } finally {
      _initializing = false;
      _ready = true;
      _notify();
    }
  }

  Future<PluginInstallOutcome> setEnabled(String bundleId, bool enabled) =>
      _operationLock.run(() => _setEnabledUnlocked(bundleId, enabled));

  Future<PluginInstallOutcome> _setEnabledUnlocked(
    String bundleId,
    bool enabled,
  ) async {
    final bundle = installedBundle(bundleId);
    final outcome = await manager.setEnabled(bundleId, enabled);
    if (outcome.ok) {
      if (!enabled && bundle != null) {
        for (final entry in bundle.entries) {
          await slots.endSession(entry.id);
        }
      }
      _notify();
    }
    return outcome;
  }

  Future<PluginInstallOutcome> uninstall(String bundleId) =>
      _operationLock.run(() => _uninstallUnlocked(bundleId));

  Future<PluginInstallOutcome> _uninstallUnlocked(String bundleId) async {
    final bundle = installedBundle(bundleId);
    final outcome = await manager.uninstall(bundleId);
    if (outcome.ok) {
      if (bundle != null) {
        for (final entry in bundle.entries) {
          await slots.endSession(entry.id);
        }
      }
      if (!_disposed && bundle != null && packageFiles != null) {
        try {
          await packageFiles!.deletePackage(bundle.sha256Hex);
        } catch (_) {
          // 删除包文件失败不改变管理器结果；仅提示，元数据为准。
          _packageFileNotice = '插件已卸载，但包文件删除失败；可稍后手动清理。';
        }
      }
      _notify();
    }
    return outcome;
  }

  void configureRemoteIndex(Uri uri, bool enabled) {
    production.configureRemoteIndex(uri, enabled);
    _notify();
  }

  void disableRemoteIndex() {
    production.disableRemoteIndex();
    _notify();
  }

  Future<PluginMarketIndexPage> searchRemote({
    String query = '',
    int offset = 0,
    int limit = 50,
    bool refresh = false,
  }) => production.searchRemote(
    query: query,
    offset: offset,
    limit: limit,
    refresh: refresh,
  );

  Future<PluginPreparedInstallation> inspectRemote(
    PluginMarketIndexEntry entry, {
    bool update = false,
  }) =>
      _operationLock.run(() => production.inspectRemote(entry, update: update));

  void configureTrust({
    required Iterable<TrustedPublisherKey> trustedKeys,
    Set<String> revokedKeyIds = const <String>{},
    bool requireSignatures = false,
  }) {
    production.configureTrust(
      trustedKeys: trustedKeys,
      revokedKeyIds: revokedKeyIds,
      requireSignatures: requireSignatures,
    );
    _notify();
  }

  Future<PluginApplyResult> applyPrepared(
    PluginPreparedInstallation prepared, {
    Set<String>? grantedPermissions,
  }) => _operationLock.run(
    () => _applyPreparedUnlocked(
      prepared,
      grantedPermissions: grantedPermissions,
    ),
  );

  Future<PluginApplyResult> _applyPreparedUnlocked(
    PluginPreparedInstallation prepared, {
    Set<String>? grantedPermissions,
  }) async {
    if (prepared.inspection.source.kind ==
            PluginInstallationSourceKind.remotePackage &&
        !production.remoteEnabled) {
      return const PluginApplyResult(
        ok: false,
        issue: PluginInstallationIssue(
          PluginInstallationIssueCode.approvalRequired,
          '远程索引已停用，请重新启用并检查插件包',
        ),
      );
    }
    final previous = installedBundle(prepared.inspection.bundle?.id ?? '');
    final result = await prepared.apply(
      userApproved: true,
      grantedPermissions: grantedPermissions,
    );
    if (result.ok) {
      _packageFileNotice = result.packageWriteFailed
          ? '插件已安装，但插件包文件保存失败；请重新导入后再运行。'
          : null;
      if (!_disposed &&
          !result.packageWriteFailed &&
          previous != null &&
          previous.sha256Hex != prepared.inspection.sha256Hex &&
          packageFiles != null) {
        try {
          await packageFiles!.deletePackage(previous.sha256Hex);
        } catch (_) {
          _packageFileNotice = '旧版本插件包文件删除失败；可稍后手动清理。';
        }
      }
      _notify();
    }
    return result;
  }

  /// 安装或更新插件包。
  ///
  /// [update] 为 true 时调用 [PluginManager.update]，否则 [PluginManager.install]。
  /// 成功后把整包字节写入 `<appData>/plugins/packages/<sha256>.jingyu-plugin`，
  /// 更新时尽力删除旧 sha 的包文件。
  Future<PluginInstallOutcome> installPackage(
    Uint8List bytes, {
    required PluginInstallSource source,
    required Set<String> grantedPermissions,
    String? expectedSha256Hex,
    Object? signatureEnvelope,
    bool update = false,
  }) => _operationLock.run(
    () => _installPackageUnlocked(
      bytes,
      source: source,
      grantedPermissions: grantedPermissions,
      expectedSha256Hex: expectedSha256Hex,
      signatureEnvelope: signatureEnvelope,
      update: update,
    ),
  );

  Future<PluginInstallOutcome> _installPackageUnlocked(
    Uint8List bytes, {
    required PluginInstallSource source,
    required Set<String> grantedPermissions,
    String? expectedSha256Hex,
    Object? signatureEnvelope,
    bool update = false,
  }) async {
    final prepared = await production.inspectLocal(
      bytes,
      source: source,
      signatureEnvelope: signatureEnvelope,
      expectedSha256Hex: expectedSha256Hex,
      update: update,
    );
    final result = await _applyPreparedUnlocked(
      prepared,
      grantedPermissions: grantedPermissions,
    );
    final outcome =
        result.managerOutcome ??
        PluginInstallOutcome(
          ok: false,
          issue: PluginManagerIssue(
            result.issue?.code == PluginInstallationIssueCode.approvalRequired
                ? PluginManagerIssueCode.approvalRequired
                : PluginManagerIssueCode.loadFailed,
            result.issue?.message ?? '插件检查失败',
          ),
        );
    return outcome;
  }

  Future<PrivateMarketOutcome> addToMarket(
    Uint8List bytes, {
    String? description,
    String? publisher,
  }) => _operationLock.run(
    () => _addToMarketUnlocked(
      bytes,
      description: description,
      publisher: publisher,
    ),
  );

  Future<PrivateMarketOutcome> _addToMarketUnlocked(
    Uint8List bytes, {
    String? description,
    String? publisher,
  }) async {
    final previousEntries = <String, PrivatePluginMarketEntry>{
      for (final entry in market.entries) entry.bundleId.toLowerCase(): entry,
    };
    final outcome = await market.addPackage(
      bytes,
      description: description,
      publisher: publisher,
    );
    if (!outcome.ok) return outcome;
    final entry = outcome.entry!;
    try {
      await packages.writePackage(entry.sha256Hex, bytes);
    } catch (error) {
      // 回滚市场元数据，避免出现“有条目但无包文件”的坏状态。
      final rollback = await market.removePackage(entry.sha256Hex);
      final rollbackNote = rollback.ok
          ? '市场元数据已回滚'
          : '市场元数据回滚失败（${rollback.issue?.message ?? '未知原因'}）';
      return PrivateMarketOutcome(
        ok: false,
        issue: PrivateMarketIssue(
          PrivateMarketIssueCode.storeFailed,
          '$rollbackNote；写入插件包文件失败（$error）',
          path: entry.packageFileName,
        ),
      );
    }
    final previous = previousEntries[entry.bundleId.toLowerCase()];
    if (previous != null && previous.sha256Hex != entry.sha256Hex) {
      try {
        await packages.deletePackage(previous.sha256Hex);
      } catch (_) {
        _packageFileNotice = '已加入市场，但旧版本包文件删除失败；可稍后手动清理。';
      }
    }
    _notify();
    return outcome;
  }

  Future<PrivateMarketOutcome> removeFromMarket(String sha256Hex) =>
      _operationLock.run(() => _removeFromMarketUnlocked(sha256Hex));

  Future<PrivateMarketOutcome> _removeFromMarketUnlocked(
    String sha256Hex,
  ) async {
    final outcome = await market.removePackage(sha256Hex);
    if (outcome.ok) {
      try {
        await packages.deletePackage(sha256Hex);
      } catch (_) {
        // 元数据删除成功即视为移出；包文件删除为 best-effort。
      }
      _notify();
    }
    return outcome;
  }

  /// 读取市场条目对应的包字节；文件缺失或损坏时抛异常，由 UI 显示错误。
  Future<Uint8List?> readMarketPackage(PrivatePluginMarketEntry entry) async {
    try {
      return await packages.readPackage(entry.sha256Hex);
    } catch (_) {
      return null;
    }
  }

  /// 与运行时同一套校验的预览。
  PluginBundleLoadResult preview(Uint8List bytes) => loadPluginBundle(
    bytes,
    platform: platform,
    installedVersions: manager.installedVersions,
  );

  /// 调用注入的平台文件选择器；未注入时返回 null（UI 显示不可用）。
  Future<PickedPluginPackage?> pickPackage() async {
    final picker = packagePicker;
    if (picker == null || _disposed) return null;
    final picked = await picker();
    if (_disposed || picked == null || picked.bytes.isEmpty) return null;
    return picked;
  }

  /// 查询已安装包字节是否已落盘（详情页显示“包文件已保存/缺失”）。
  Future<bool> hasPackageFile(String sha256Hex) async {
    final store = packageFiles;
    if (store == null) return false;
    try {
      return await store.hasPackage(sha256Hex);
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    production.dispose();
    slots.dispose();
    super.dispose();
  }
}
