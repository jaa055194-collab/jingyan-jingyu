import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'package:client_flutter/data/plugin_market_repository.dart';
import 'package:client_flutter/data/plugin_state_store.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';

import 'plugin_test_support.dart';

void main() {
  group('PluginController', () {
    late PluginTestRig rig;

    setUp(() async {
      rig = PluginTestRig();
      await rig.initialize();
    });

    tearDown(() => rig.dispose());

    test('initialize 后 ready 且计数正确', () async {
      expect(rig.controller.ready, isTrue);
      expect(rig.controller.initializing, isFalse);
      expect(rig.controller.installed, isEmpty);
      expect(rig.controller.marketEntries, isEmpty);
      expect(rig.controller.loadError, isNull);
    });

    test('initialize 恢复已持久化的管理器与市场状态', () async {
      final temp = Directory.systemTemp.createTempSync(
        'plugin_controller_restore_',
      );
      try {
        final stateFile = File(
          '${temp.path}${Platform.pathSeparator}state.json',
        );
        final firstManager = PluginManager(
          store: JsonFilePluginManagerStore(stateFile),
          platform: 'android',
        );
        await firstManager.restore();
        final installedPackage = buildTestPluginPackage();
        expect(
          (await firstManager.install(
            installedPackage.bytes,
            source: PluginInstallSource.imported,
            grantedPermissions: const {'storage'},
            userApproved: true,
          )).ok,
          isTrue,
        );
        final marketRepo = DirectoryPluginMarketRepository(
          Directory('${temp.path}${Platform.pathSeparator}market'),
        );
        final firstMarket = PrivatePluginMarket(
          store: marketRepo,
          platform: 'android',
        );
        await firstMarket.restore();
        final marketPackage = buildTestPluginPackage(
          bundleId: 'jingyu.demo.market',
          name: '市场包',
        );
        expect((await firstMarket.addPackage(marketPackage.bytes)).ok, isTrue);
        await marketRepo.writePackage(
          marketPackage.sha256Hex,
          marketPackage.bytes,
        );

        final controller = PluginController(
          manager: PluginManager(
            store: JsonFilePluginManagerStore(stateFile),
            platform: 'android',
          ),
          market: PrivatePluginMarket(store: marketRepo, platform: 'android'),
          packages: marketRepo,
          packageFiles: PluginPackageFileStore(
            Directory('${temp.path}${Platform.pathSeparator}packages'),
          ),
          platform: 'android',
        );
        await controller.initialize();
        expect(controller.ready, isTrue);
        expect(controller.installed, hasLength(1));
        expect(controller.installed.single.bundleId, 'jingyu.demo.plugin');
        expect(controller.marketEntries, hasLength(1));
        expect(controller.marketEntries.single.bundleId, 'jingyu.demo.market');
        controller.dispose();
      } finally {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      }
    });

    test('安装成功后管理器有记录且插件包字节落盘', () async {
      final built = buildTestPluginPackage();
      await rig.install(built);
      expect(rig.controller.installed, hasLength(1));
      final bundle = rig.controller.installed.single;
      expect(bundle.bundleId, 'jingyu.demo.plugin');
      expect(bundle.enabled, isTrue);
      expect(bundle.source, PluginInstallSource.imported);
      expect(bundle.grantedPermissions, {'storage'});
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isTrue);
      expect(await rig.packageFiles.readPackage(built.sha256Hex), built.bytes);
      expect(await rig.controller.hasPackageFile(built.sha256Hex), isTrue);
    });

    test('包含旧 Windows 平台的清单即使同时声明 Android 也拒绝安装', () async {
      final built = buildTestPluginPackage(
        extraManifest: const <String, Object?>{
          'platforms': <String>['android', 'windows'],
        },
      );

      final outcome = await rig.controller.installPackage(
        built.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {'storage'},
        expectedSha256Hex: built.sha256Hex,
      );

      expect(outcome.ok, isFalse);
      expect(outcome.issue?.code, PluginManagerIssueCode.loadFailed);
      expect(rig.controller.installed, isEmpty);
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isFalse);
    });

    test('更新包走 manager.update 且版本递增、旧包文件删除', () async {
      final v1 = buildTestPluginPackage();
      await rig.install(v1);
      final v11 = buildTestPluginPackage(
        version: '1.1.0',
        permissions: const ['storage', 'chat.send'],
      );
      final outcome = await rig.controller.installPackage(
        v11.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {'storage', 'chat.send'},
        expectedSha256Hex: v11.sha256Hex,
        update: true,
      );
      expect(outcome.ok, isTrue, reason: '${outcome.issue}');
      expect(rig.controller.installed.single.version, '1.1.0');
      expect(rig.controller.installed.single.grantedPermissions, {
        'storage',
        'chat.send',
      });
      expect(await rig.packageFiles.hasPackage(v11.sha256Hex), isTrue);
      expect(
        await rig.packageFiles.hasPackage(v1.sha256Hex),
        isFalse,
        reason: '旧 sha 包文件应在更新成功后删除',
      );
    });

    test('更新到同版本被管理器拒绝，内存不变', () async {
      final v1 = buildTestPluginPackage();
      await rig.install(v1);
      final outcome = await rig.controller.installPackage(
        v1.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {'storage'},
        update: true,
      );
      expect(outcome.ok, isFalse);
      expect(outcome.issue?.code, PluginManagerIssueCode.versionNotNewer);
      expect(rig.controller.installed.single.version, '1.0.0');
    });

    test('非法包返回 loadFailed 且不落盘', () async {
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final outcome = await rig.controller.installPackage(
        bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {},
      );
      expect(outcome.ok, isFalse);
      expect(outcome.issue?.code, PluginManagerIssueCode.loadFailed);
      expect(rig.controller.installed, isEmpty);
    });

    test('未授予声明权限时管理器拒绝安装', () async {
      final built = buildTestPluginPackage(permissions: const ['storage']);
      final outcome = await rig.controller.installPackage(
        built.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {},
      );
      expect(outcome.ok, isFalse);
      expect(outcome.issue?.code, PluginManagerIssueCode.permissionNotGranted);
      expect(rig.controller.installed, isEmpty);
    });

    test('启停与卸载：卸载后包文件删除', () async {
      final built = buildTestPluginPackage();
      await rig.install(built);
      final disabled = await rig.controller.setEnabled(
        'jingyu.demo.plugin',
        false,
      );
      expect(disabled.ok, isTrue);
      expect(rig.controller.installed.single.enabled, isFalse);

      final removed = await rig.controller.uninstall('jingyu.demo.plugin');
      expect(removed.ok, isTrue);
      expect(rig.controller.installed, isEmpty);
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isFalse);
    });

    test('市场加入/读取/移出：元数据与包文件一致', () async {
      final built = buildTestPluginPackage();
      final added = await rig.controller.addToMarket(
        built.bytes,
        description: '本地测试包',
        publisher: '本机',
      );
      expect(added.ok, isTrue, reason: '${added.issue}');
      expect(rig.controller.marketEntries, hasLength(1));
      final entry = rig.controller.marketEntries.single;
      expect(entry.description, '本地测试包');
      expect(entry.publisher, '本机');
      expect(
        await rig.marketRepository.readPackage(built.sha256Hex),
        built.bytes,
      );
      final read = await rig.controller.readMarketPackage(entry);
      expect(read, built.bytes);

      final removed = await rig.controller.removeFromMarket(built.sha256Hex);
      expect(removed.ok, isTrue);
      expect(rig.controller.marketEntries, isEmpty);
      await expectLater(
        rig.marketRepository.readPackage(built.sha256Hex),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('市场原位替换后删除旧 sha 的市场包文件', () async {
      final v1 = buildTestPluginPackage();
      final added = await rig.controller.addToMarket(v1.bytes);
      expect(added.ok, isTrue, reason: '${added.issue}');
      final v11 = buildTestPluginPackage(version: '1.1.0');
      final replaced = await rig.controller.addToMarket(v11.bytes);
      expect(replaced.ok, isTrue, reason: '${replaced.issue}');
      expect(rig.controller.marketEntries, hasLength(1));
      expect(rig.controller.marketEntries.single.version, '1.1.0');
      expect(await rig.marketRepository.readPackage(v11.sha256Hex), v11.bytes);
      expect(
        await rig.hasMarketPackage(v1.sha256Hex),
        isFalse,
        reason: '市场原位替换后旧 sha 包文件应删除',
      );
    });

    test('市场包文件写入失败时回滚市场元数据', () async {
      final failing = PluginTestRig(packages: const FailingPackageRepository());
      try {
        await failing.initialize();
        final built = buildTestPluginPackage();
        final outcome = await failing.controller.addToMarket(built.bytes);
        expect(outcome.ok, isFalse);
        expect(outcome.issue?.code, PrivateMarketIssueCode.storeFailed);
        expect(failing.controller.marketEntries, isEmpty);
      } finally {
        failing.dispose();
      }
    });

    test('回滚也失败时返回 issue 写明回滚失败原因', () async {
      final store = FailAfterSaveMarketStore(failFromSave: 2);
      final failing = PluginTestRig(
        packages: const FailingPackageRepository(),
        marketStore: store,
      );
      try {
        await failing.initialize();
        final built = buildTestPluginPackage();
        final outcome = await failing.controller.addToMarket(built.bytes);
        expect(outcome.ok, isFalse);
        expect(outcome.issue?.code, PrivateMarketIssueCode.storeFailed);
        expect(outcome.issue?.message, contains('回滚失败'));
        expect(store.saveCalls, greaterThanOrEqualTo(2));
      } finally {
        failing.dispose();
      }
    });

    test('市场包缺失时 readMarketPackage 返回 null', () async {
      final built = buildTestPluginPackage();
      await rig.controller.addToMarket(built.bytes);
      final entry = rig.controller.marketEntries.single;
      await rig.marketRepository.deletePackage(built.sha256Hex);
      expect(await rig.controller.readMarketPackage(entry), isNull);
    });

    test('preview 使用管理器已安装版本做依赖检查', () async {
      final built = buildTestPluginPackage();
      final result = rig.controller.preview(built.bytes);
      expect(result.ok, isTrue);
      expect(result.bundle?.bundle.id, 'jingyu.demo.plugin');
      final invalid = rig.controller.preview(Uint8List.fromList([0]));
      expect(invalid.ok, isFalse);
      expect(invalid.issues, isNotEmpty);
    });

    test('坏快照时 canWrite=false 且保留 loadError', () async {
      final corrupt = PluginTestRig(managerStore: CorruptManagerStore());
      try {
        await corrupt.initialize();
        expect(corrupt.controller.loadError, isNotNull);
        expect(corrupt.controller.loadError, contains('模拟插件状态快照损坏'));
        expect(corrupt.controller.canWrite, isFalse);
      } finally {
        corrupt.dispose();
      }
      final badMarket = PluginTestRig(marketStore: CorruptMarketStore());
      try {
        await badMarket.initialize();
        expect(badMarket.controller.loadError, isNotNull);
        expect(badMarket.controller.canWrite, isFalse);
      } finally {
        badMarket.dispose();
      }
    });

    test('未注入 picker 时 canPick=false 且不静默返回内容', () async {
      final noPicker = PluginTestRig(allowPicker: false);
      try {
        await noPicker.initialize();
        expect(noPicker.controller.canPick, isFalse);
        expect(await noPicker.controller.pickPackage(), isNull);
      } finally {
        noPicker.dispose();
      }
    });

    test('dispose 后异步完成不再 notifyListeners', () async {
      final built = buildTestPluginPackage();
      var notifications = 0;
      rig.controller.addListener(() => notifications++);
      rig.controller.dispose();
      final outcome = await rig.controller.installPackage(
        built.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {'storage'},
        expectedSha256Hex: built.sha256Hex,
      );
      expect(outcome.ok, isTrue);
      expect(notifications, 0);
    });
  });
}
