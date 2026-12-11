import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';

import '../../data/plugin_market_repository.dart';
import '../../data/plugin_state_store.dart';
import 'agent_capability_settings.dart';
import 'plugin_activation_section.dart';
import 'plugin_runtime_controller.dart';
import 'plugin_production_service.dart';
import 'plugin_trust_section.dart';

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

/// 在 controller 构造后把通知回调接入激活服务；由运行时装配方提供。
///
/// 激活服务需要在启动、启停、更新、卸载和退出时被驱动，而它自身的状态变化
/// 又要刷新插件界面，所以装配方拿到 [PluginController.notifyListeners] 后再
/// 创建服务，避免在 controller 内部硬编码平台 IO 与可信工厂表。
typedef PluginActivationFactory = PluginActivationService Function(
  VoidCallback onChanged,
);

/// 插件中心 UI 控制器：组合 [PluginManager] 与 [PrivatePluginMarket]。
///
/// 所有变更都走管理器/市场的业务规则（版本递增、依赖、权限、原子保存），
/// controller 只负责 UI 需要的编排、错误汇总与 `notifyListeners()`。
///
/// 本控制器同时实现 [PluginTrustView] 与 [PluginActivationView]：发布者信任
/// 配置持久化到设备本地，Agent/MCP 激活状态来自注入的
/// [PluginActivationService]；没有注入激活服务时界面显示诚实的“未接入”状态。
class PluginController extends ChangeNotifier
    implements PluginTrustView, PluginActivationView {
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
    this.trustStore,
    AgentCapabilityStore? agentCapabilityStore,
    PluginActivationService? activation,
    PluginActivationFactory? activationFactory,
  }) : slots = slotRegistry ?? PluginSlotRegistry(),
       _agentCapabilityStore =
           agentCapabilityStore ?? defaultAgentCapabilityStore(packageFiles),
       production =
           production ??
           PluginProductionService(
             manager: manager,
             platform: platform,
             packageFiles: packageFiles,
           ) {
    slots.onChanged = _notify;
    runtime?.adoptOperationLock(_operationLock);
    _activation = activation ?? activationFactory?.call(_notify);
  }

  final PluginProductionService production;
  final PluginOperationLock _operationLock = PluginOperationLock();

  /// 发布者信任配置的设备本地存储（可选；为空时信任只在本进程生效）。
  final PluginTrustStore? trustStore;

  final AgentCapabilityStore? _agentCapabilityStore;
  bool _agentEnabled = false;
  bool _agentSettingsLoaded = false;
  bool _agentSettingsReadFailed = false;
  String? _agentSettingsError;

  /// Agent 总开关。未恢复、读取失败或已释放时一律按关闭处理。
  bool get agentEnabled => _agentSettingsLoaded && !_disposed && _agentEnabled;

  /// 设置不可读或写入失败的可读提示；不包含路径或异常正文。
  String? get agentSettingsError => _agentSettingsError;

  /// 读取失败时禁止覆盖坏快照；单次写入失败仍允许重试。
  bool get agentSettingsCanChange =>
      !_disposed && _agentSettingsLoaded && !_agentSettingsReadFailed;

  PluginActivationService? _activation;
  PluginTrustState _trust = PluginTrustState.empty;
  String? _trustLoadError;
  bool _activationBusy = false;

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

  // ---------------------------------------------------------------------------
  // 发布者信任（PluginTrustView）：设备本地持久化，不因重启丢失。
  // ---------------------------------------------------------------------------

  /// 当前生效的信任配置（未配置时为空信任：可选签名、无密钥）。
  @override
  PluginTrustState get trust => _trust;

  /// 信任文件不可读时的可读提示；非空时禁止覆盖写入，避免吞掉坏文件。
  @override
  String? get trustLoadError => _trustLoadError;

  /// 校验、保存并应用新的信任配置（设备本地持久化）。
  ///
  /// 先写盘成功再替换内存与安装检查使用的 verifier：写盘失败时旧配置继续
  /// 生效，并在返回值里如实说明。没有注入 [trustStore] 时只在本进程生效。
  @override
  Future<PluginTrustSaveResult> saveTrust({
    required List<List<int>> trustedPublicKeys,
    Set<String> revokedKeyIds = const <String>{},
    required bool requireSignatures,
  }) => _operationLock.run(
    () => _saveTrustUnlocked(
      trustedPublicKeys: trustedPublicKeys,
      revokedKeyIds: revokedKeyIds,
      requireSignatures: requireSignatures,
    ),
  );

  Future<PluginTrustSaveResult> _saveTrustUnlocked({
    required List<List<int>> trustedPublicKeys,
    required Set<String> revokedKeyIds,
    required bool requireSignatures,
  }) async {
    if (_trustLoadError != null) {
      return const PluginTrustSaveResult(
        ok: false,
        message: '信任配置不可读：请先修复或从 trust.json.bak 恢复，再重新保存',
      );
    }
    final PluginTrustState next;
    try {
      next = PluginTrustState(
        trustedPublicKeys: trustedPublicKeys,
        revokedKeyIds: revokedKeyIds,
        requireSignatures: requireSignatures,
      );
    } on FormatException catch (error) {
      return PluginTrustSaveResult(ok: false, message: error.message);
    }
    final store = trustStore;
    if (store != null) {
      try {
        await store.save(next);
      } catch (_) {
        return const PluginTrustSaveResult(
          ok: false,
          message: '信任配置保存失败，旧配置继续生效；请检查本机磁盘后重试',
        );
      }
    }
    _trust = next;
    _trustLoadError = null;
    _applyTrust(next);
    _notify();
    return const PluginTrustSaveResult(ok: true);
  }

  Future<void> _restoreTrust() async {
    final store = trustStore;
    if (store == null) return;
    try {
      final loaded = await store.load();
      _trust = loaded ?? PluginTrustState.empty;
      _trustLoadError = null;
      _applyTrust(_trust);
    } catch (_) {
      // 坏快照不静默当空：界面显示不可读，修复前拒绝覆盖写入。
      _trustLoadError = 'trust.json 不可读；兼容格式见文档，旧文件可能仍保留在 .bak';
    }
  }

  void _applyTrust(PluginTrustState state) {
    production.configureTrust(
      trustedKeys: <TrustedPublisherKey>[
        for (final key in state.trustedPublicKeys)
          TrustedPublisherKey(publicKeyBytes: List<int>.unmodifiable(key)),
      ],
      revokedKeyIds: Set<String>.from(state.revokedKeyIds),
      // W-7: the remote market always requires a trusted signature; the stored
      // preference only makes the local import path stricter.
      requireSignatures: true,
      requireLocalSignatures: state.requireSignatures,
    );
  }

  // ---------------------------------------------------------------------------
  // Agent / MCP 激活（PluginActivationView）：状态来自注入的激活服务。
  // ---------------------------------------------------------------------------

  Future<void> _restoreAgentCapability() async {
    final store = _agentCapabilityStore;
    if (store == null) {
      _agentSettingsLoaded = true;
      return;
    }
    try {
      _agentEnabled = await store.load() ?? false;
      _agentSettingsError = null;
    } on Object {
      // A corrupt or unreadable preference must never become an implicit opt-in.
      _agentEnabled = false;
      _agentSettingsReadFailed = true;
      _agentSettingsError = 'Agent 能力设置不可读；请修复本机设置文件后再开启。';
    } finally {
      _agentSettingsLoaded = true;
    }
  }

  /// Saves first, then publishes the new value. A failed write keeps the old
  /// setting and never turns an unreadable snapshot into a fresh authorization.
  Future<bool> setAgentEnabled(bool enabled) => _operationLock.run(() async {
    if (!agentSettingsCanChange) return false;
    try {
      await _agentCapabilityStore?.save(enabled);
    } on Object {
      _agentSettingsError = 'Agent 能力设置保存失败，原设置保持不变。';
      _notify();
      return false;
    }
    _agentEnabled = enabled;
    _agentSettingsError = null;
    _notify();
    return true;
  });

  /// 最近一次激活快照；未注入激活服务时为空快照（界面显示未接入）。
  @override
  PluginActivationSnapshot get activation =>
      _activation?.snapshot ?? _emptyActivation;

  static final PluginActivationSnapshot _emptyActivation =
      PluginActivationSnapshot(
        bundles: const <PluginBundleActivationStatus>[],
        hostDiagnostics: const <PluginHostExtensionDiagnostic>[],
      );

  /// 是否有激活/撤销操作在进行。
  @override
  bool get activationBusy => _activationBusy;

  /// 全部已激活插件提供的 Agent/MCP 工具（只读快照）。
  @override
  List<PluginAgentTool> get agentTools =>
      _activation?.tools ?? const <PluginAgentTool>[];

  /// 是否注入了生产激活服务。
  bool get hasActivation => _activation != null;

  /// 调用统一工具箱中的工具（Host 扩展工具或 `mcp__*`）。
  ///
  /// 这是后续模型/Agent 适配器的接线入口；当前模型适配器尚未调用插件工具。
  Future<PluginAgentToolCallResult> callAgentTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    final service = _activation;
    if (service == null) {
      return const PluginAgentToolCallResult(
        issue: PluginActivationIssue(
          PluginActivationIssueCode.disposed,
          '当前版本未接入 Agent/MCP 激活服务',
        ),
      );
    }
    return _operationLock.run(() => service.callTool(name, arguments));
  }

  /// 重新尝试激活全部已启用插件。
  @override
  Future<void> activateAll() =>
      _runActivation(() async => _activation?.activateAll());

  /// 撤销全部已激活插件（贡献与 MCP 会话）。
  @override
  Future<void> deactivateAll() =>
      _runActivation(() async => _activation?.deactivateAll());

  Future<void> _runActivation(Future<void>? Function() action) async {
    if (_activation == null || _disposed) return;
    _activationBusy = true;
    _notify();
    try {
      await _operationLock.run(() async => action());
    } finally {
      if (!_disposed) {
        _activationBusy = false;
        _notify();
      }
    }
  }

  /// 启用/安装/更新后让激活服务跟随管理器状态。
  ///
  /// 调用方必须已经在操作锁内；激活服务自身串行化内部状态，但这里不再重复
  /// 进入控制器操作锁（锁不可重入）。
  Future<void> _activateBundleUnlocked(String bundleId) async {
    final service = _activation;
    if (service == null || _disposed) return;
    try {
      await service.activateBundle(bundleId);
    } catch (_) {
      // 激活失败以快照状态呈现；不把异常当成管理器操作失败。
    }
  }

  /// 停用/卸载前撤销该 bundle 的贡献与 MCP 会话。调用方必须已持有操作锁。
  Future<void> _deactivateBundleUnlocked(String bundleId) async {
    final service = _activation;
    if (service == null || _disposed) return;
    try {
      await service.deactivateBundle(bundleId);
    } catch (_) {
      // 撤销失败体现在快照诊断中；管理器结果不受影响。
    }
  }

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

  /// 恢复管理器、市场与信任状态；可重复调用，但只执行一次真正的 restore。
  ///
  /// 恢复完成后驱动一次 Agent/MCP 激活：已启用插件的 Host 扩展与 MCP 会话
  /// 在这里真正启动，而不是靠 `enabled` 元数据假装已运行。
  Future<void> initialize() async {
    if (_started || _disposed) return;
    _started = true;
    _initializing = true;
    _notify();
    try {
      await manager.restore();
      await market.restore();
      await _restoreTrust();
      await _restoreAgentCapability();
    } finally {
      _initializing = false;
      _ready = true;
      _notify();
    }
    if (_activation != null && !_disposed) {
      try {
        await _operationLock.run(() => _activation!.activateAll());
      } catch (_) {
        // 激活失败以快照状态呈现，不阻塞管理器初始化。
      }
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
      if (enabled) {
        await _activateBundleUnlocked(bundleId);
      } else {
        if (bundle != null) {
          for (final entry in bundle.entries) {
            await slots.endSession(entry.id);
          }
        }
        await _deactivateBundleUnlocked(bundleId);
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
      await _deactivateBundleUnlocked(bundleId);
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

  /// 程序化设置信任（**仅本进程**，不写盘）。
  ///
  /// 保留给测试与一次性预览；插件中心界面必须用 [saveTrust]，否则重启后
  /// 配置会丢失。持久化入口见 [PluginTrustSection]。
  void configureTrust({
    required Iterable<TrustedPublisherKey> trustedKeys,
    Set<String> revokedKeyIds = const <String>{},
    bool requireSignatures = true,
    bool requireLocalSignatures = false,
  }) {
    production.configureTrust(
      trustedKeys: trustedKeys,
      revokedKeyIds: revokedKeyIds,
      requireSignatures: requireSignatures,
      requireLocalSignatures: requireLocalSignatures,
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
      // 更新会替换包字节，旧激活必须撤销后按新清单重新激活。
      final installedId =
          result.bundleId ?? prepared.inspection.bundle?.id ?? '';
      if (installedId.isNotEmpty) {
        await _deactivateBundleUnlocked(installedId);
        await _activateBundleUnlocked(installedId);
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
    final activation = _activation;
    _activation = null;
    if (activation != null) {
      // 退出时撤销 Host 扩展贡献并关闭 MCP 会话；失败不应阻塞界面销毁。
      unawaited(activation.dispose());
    }
    production.dispose();
    slots.dispose();
    super.dispose();
  }
}
