import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';

import 'package:client_flutter/data/plugin_market_repository.dart';
import 'package:client_flutter/data/plugin_state_store.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:client_flutter/features/plugins/plugin_production_service.dart';

/// 构造一个可通过 `loadPluginBundle` 校验的真实插件包。
BuiltPluginPackage buildTestPluginPackage({
  String bundleId = 'jingyu.demo.plugin',
  String name = '示例插件',
  String version = '1.0.0',
  String? description = '测试用插件包',
  List<String> permissions = const ['storage'],
  List<String> slots = const ['settings.section'],
  String entry = 'index.html',
  Map<String, Object?> extraManifest = const {},
  Map<String, List<int>> extraFiles = const {},
}) {
  return buildPluginPackage(
    manifest: {
      'id': bundleId,
      'name': name,
      'version': version,
      'apiVersion': 1,
      'type': 'bundle',
      'description': description,
      'platforms': const ['android', 'windows'],
      'plugins': [
        {
          'id': '$bundleId.main',
          'runtime': 'webview',
          'entry': entry,
          'slots': slots,
          'permissions': permissions,
        },
      ],
      ...extraManifest,
    },
    files: {
      entry: utf8.encode('<html><body>demo</body></html>'),
      ...extraFiles,
    },
  );
}

/// 内存版市场包仓储（widget 测试用，避免真实文件 IO 干扰帧调度）。
class InMemoryMarketPackageRepository implements PluginMarketPackageRepository {
  final Map<String, Uint8List> packages = {};

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async {
    packages[sha256Hex] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List> readPackage(String sha256Hex) async {
    final bytes = packages[sha256Hex];
    if (bytes == null) throw FileSystemException('未找到市场包 $sha256Hex');
    return Uint8List.fromList(bytes);
  }

  @override
  Future<void> deletePackage(String sha256Hex) async {
    packages.remove(sha256Hex);
  }
}

/// 内存版已安装包存储（widget 测试用）。
class InMemoryPluginPackageStore implements PluginPackageStore {
  final Map<String, Uint8List> packages = {};

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async {
    packages[sha256Hex] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List?> readPackage(String sha256Hex) async {
    final bytes = packages[sha256Hex];
    return bytes == null ? null : Uint8List.fromList(bytes);
  }

  @override
  Future<bool> hasPackage(String sha256Hex) async =>
      packages.containsKey(sha256Hex);

  @override
  Future<void> deletePackage(String sha256Hex) async {
    packages.remove(sha256Hex);
  }
}

/// 测试装配：真实 PluginManager / PrivatePluginMarket。
///
/// 默认使用真实临时目录（controller/data 测试）；[memory] 为 true 时改用内存
/// 存储，适合 widget 测试（真实文件 IO 不参与帧调度）。
class PluginTestRig {
  PluginTestRig({
    PluginManagerStore? managerStore,
    PrivatePluginMarketStore? marketStore,
    PluginMarketPackageRepository? packages,
    PluginPackageStore? packageFiles,
    bool memory = false,
    bool allowPicker = true,
    bool runtimeSupported = false,
    PluginHttpTransport? httpTransport,
    PluginSignatureVerifier? signatureVerifier,
    PluginTrustStore? trustStore,
    PluginActivationFactory? activationFactory,
  }) : temp = Directory.systemTemp.createTempSync('plugin_ui_test_') {
    manager = PluginManager(
      store: managerStore ?? InMemoryPluginManagerStore(),
      platform: 'windows',
    );
    final marketRepository = memory
        ? InMemoryMarketPackageRepository()
        : DirectoryPluginMarketRepository(
            Directory('${temp.path}${Platform.pathSeparator}market'),
          );
    market = PrivatePluginMarket(
      store:
          marketStore ??
          (memory
              ? InMemoryPrivatePluginMarketStore()
              : marketRepository as PrivatePluginMarketStore),
      platform: 'windows',
    );
    this.marketRepository = marketRepository;
    this.packages = packages ?? marketRepository;
    this.packageFiles =
        packageFiles ??
        (memory
            ? InMemoryPluginPackageStore()
            : PluginPackageFileStore(
                Directory('${temp.path}${Platform.pathSeparator}packages'),
              ));
    runtime = runtimeSupported
        ? PluginRuntimeController(
            manager: manager,
            packages: this.packageFiles,
            stagingRoot: Directory(
              '${temp.path}${Platform.pathSeparator}runtime',
            ),
            platform: 'android',
            supportedOverride: true,
          )
        : null;
    controller = PluginController(
      manager: manager,
      market: market,
      packages: this.packages,
      packageFiles: this.packageFiles,
      platform: 'windows',
      packagePicker: allowPicker ? () async => nextPick : null,
      runtime: runtime,
      production:
          httpTransport == null && signatureVerifier == null
          ? null
          : PluginProductionService(
              manager: manager,
              platform: 'windows',
              packageFiles: this.packageFiles,
              httpTransport: httpTransport,
              signatureVerifier: signatureVerifier,
            ),
      trustStore: trustStore,
      activationFactory: activationFactory,
    );
  }

  final Directory temp;
  late final PluginManager manager;
  late final PrivatePluginMarket market;
  late final PluginMarketPackageRepository marketRepository;
  late final PluginMarketPackageRepository packages;
  late final PluginPackageStore packageFiles;
  late final PluginRuntimeController? runtime;
  late final PluginController controller;

  /// 下一次 `pickPackage()` 返回的值。
  PickedPluginPackage? nextPick;
  bool _disposed = false;

  Future<void> initialize() => controller.initialize();

  Future<bool> hasMarketPackage(String sha256Hex) async {
    try {
      await marketRepository.readPackage(sha256Hex);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> install(
    BuiltPluginPackage built, {
    PluginInstallSource source = PluginInstallSource.imported,
  }) async {
    final preview = controller.preview(built.bytes);
    final permissions = preview.bundle == null
        ? const <String>{}
        : <String>{
            for (final entry in preview.bundle!.entries) ...entry.permissions,
          };
    final outcome = await controller.installPackage(
      built.bytes,
      source: source,
      grantedPermissions: permissions,
      expectedSha256Hex: built.sha256Hex,
    );
    if (!outcome.ok) {
      throw StateError('测试安装失败：${outcome.issue}');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.dispose();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }
}

/// 永远写失败的包仓储，用于验证市场加入时的回滚。
class FailingPackageRepository implements PluginMarketPackageRepository {
  const FailingPackageRepository();

  @override
  Future<void> deletePackage(String sha256Hex) async {}

  @override
  Future<Uint8List> readPackage(String sha256Hex) async =>
      throw const FileSystemException('模拟读取失败');

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) async =>
      throw const FileSystemException('模拟写入失败');
}

/// 恢复时抛坏数据错误的管理器 store（用于验证 loadError/canWrite）。
class CorruptManagerStore implements PluginManagerStore {
  @override
  Future<PluginManagerState?> load() async =>
      throw const FormatException('模拟插件状态快照损坏');

  @override
  Future<void> save(PluginManagerState state) async =>
      throw const FormatException('模拟保存失败');
}

/// 恢复时抛坏数据错误的市场 store（用于验证 loadError/canWrite）。
class CorruptMarketStore implements PrivatePluginMarketStore {
  @override
  Future<PrivatePluginMarketState?> load() async =>
      throw const FormatException('模拟市场快照损坏');

  @override
  Future<void> save(PrivatePluginMarketState state) async =>
      throw const FormatException('模拟保存失败');
}

/// 第 N 次 save 起失败的 store（用于验证“回滚也失败”提示）。
class FailAfterSaveMarketStore implements PrivatePluginMarketStore {
  FailAfterSaveMarketStore({required this.failFromSave});

  final int failFromSave;
  int saveCalls = 0;
  PrivatePluginMarketState? state;

  @override
  Future<PrivatePluginMarketState?> load() async => state;

  @override
  Future<void> save(PrivatePluginMarketState state) async {
    saveCalls++;
    if (saveCalls >= failFromSave) {
      throw const FileSystemException('模拟市场保存失败');
    }
    this.state = state;
  }
}

/// 加载被挂起的市场 store（用于验证 initializing 加载态）。
class BlockingMarketStore implements PrivatePluginMarketStore {
  final Completer<PrivatePluginMarketState?> gate = Completer();

  @override
  Future<PrivatePluginMarketState?> load() => gate.future;

  @override
  Future<void> save(PrivatePluginMarketState state) async {}
}

/// 供测试读取 `PickedPluginPackage` 的便捷构造。
PickedPluginPackage pickedPackage(BuiltPluginPackage built) =>
    PickedPluginPackage(name: 'demo.jingyu-plugin', bytes: built.bytes);
