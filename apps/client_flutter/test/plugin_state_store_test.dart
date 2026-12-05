import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'package:client_flutter/data/plugin_state_store.dart';

import 'plugin_test_support.dart';

void main() {
  group('JsonFilePluginManagerStore', () {
    late Directory temp;
    late File stateFile;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('plugin_state_store_test_');
      stateFile = File('${temp.path}${Platform.pathSeparator}state.json');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('文件不存在时返回 null（首次运行）', () async {
      final store = JsonFilePluginManagerStore(stateFile);
      expect(await store.load(), isNull);
    });

    test('save 后 load 往返真实 PluginManagerState', () async {
      final manager = PluginManager(
        store: JsonFilePluginManagerStore(stateFile),
        platform: 'android',
      );
      await manager.restore();
      final built = buildTestPluginPackage();
      final outcome = await manager.install(
        built.bytes,
        source: PluginInstallSource.imported,
        grantedPermissions: const {'storage'},
        userApproved: true,
      );
      expect(outcome.ok, isTrue);

      final reloaded = await JsonFilePluginManagerStore(stateFile).load();
      expect(reloaded, isNotNull);
      expect(reloaded!.bundles, hasLength(1));
      expect(reloaded.bundles.single.bundleId, 'jingyu.demo.plugin');
      expect(reloaded.bundles.single.version, '1.0.0');
      expect(reloaded.bundles.single.grantedPermissions, {'storage'});
    });

    test('坏数据抛 FormatException（不静默当空状态）', () async {
      await stateFile.writeAsString('{not-json', flush: true);
      final store = JsonFilePluginManagerStore(stateFile);
      await expectLater(store.load(), throwsFormatException);
    });

    test('未知字段按严格解析拒绝', () async {
      await stateFile.writeAsString(
        '{"schemaVersion":1,"bundles":[],"config":{},"unknown":1}',
        flush: true,
      );
      final store = JsonFilePluginManagerStore(stateFile);
      await expectLater(store.load(), throwsFormatException);
    });

    test('空对象不是合法快照（不能当首次运行）', () async {
      await stateFile.writeAsString('{}', flush: true);
      final store = JsonFilePluginManagerStore(stateFile);
      await expectLater(store.load(), throwsFormatException);
    });
  });

  group('PluginPackageFileStore', () {
    late Directory temp;
    late PluginPackageFileStore store;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('plugin_package_store_test_');
      store = PluginPackageFileStore(
        Directory('${temp.path}${Platform.pathSeparator}packages'),
      );
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('写入、读取、存在性与删除', () async {
      final sha = 'a' * 64;
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      expect(await store.hasPackage(sha), isFalse);
      await store.writePackage(sha, bytes);
      expect(await store.hasPackage(sha), isTrue);
      expect(await store.readPackage(sha), bytes);
      await store.deletePackage(sha);
      expect(await store.hasPackage(sha), isFalse);
      expect(await store.readPackage(sha), isNull);
    });

    test('非法 sha256 文件名被拒绝', () async {
      expect(() => store.fileFor('../../evil'), throwsFormatException);
      await expectLater(
        store.writePackage('XYZ', Uint8List.fromList([1])),
        throwsFormatException,
      );
    });

    test('读取缺失文件返回 null', () async {
      expect(await store.readPackage('b' * 64), isNull);
    });

    test('覆盖同名包不经过删除窗口，且不残留 .tmp', () async {
      final sha = 'd' * 64;
      final first = Uint8List.fromList([1, 2, 3]);
      final second = Uint8List.fromList([4, 5, 6]);
      await store.writePackage(sha, first);
      await store.writePackage(sha, second);
      expect(await store.readPackage(sha), second);
      expect(File('${store.fileFor(sha).path}.tmp').existsSync(), isFalse);
    });

    test('rename 失败时清理临时文件并抛原始错误', () async {
      final sha = 'e' * 64;
      final target = store.fileFor(sha);
      await target.parent.create(recursive: true);
      await Directory(target.path).create();
      await expectLater(
        store.writePackage(sha, Uint8List.fromList([7, 8, 9])),
        throwsA(isA<FileSystemException>()),
      );
      expect(File('${target.path}.tmp').existsSync(), isFalse);
    });
  });
}
