import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import 'package:client_flutter/data/plugin_market_repository.dart';

import 'plugin_test_support.dart';

void main() {
  group('DirectoryPluginMarketRepository', () {
    late Directory temp;
    late DirectoryPluginMarketRepository repository;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('plugin_market_repo_test_');
      repository = DirectoryPluginMarketRepository(
        Directory('${temp.path}${Platform.pathSeparator}market'),
      );
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('初始 load 返回 null', () async {
      expect(await repository.load(), isNull);
    });

    test('市场状态经目录保存后可被新实例恢复', () async {
      final market = PrivatePluginMarket(
        store: repository,
        platform: 'windows',
      );
      await market.restore();
      final built = buildTestPluginPackage();
      final outcome = await market.addPackage(
        built.bytes,
        description: '本地包',
        publisher: '测试发布者',
      );
      expect(outcome.ok, isTrue, reason: '${outcome.issue}');
      await repository.writePackage(built.sha256Hex, built.bytes);

      final reopened = DirectoryPluginMarketRepository(repository.directory);
      final state = await reopened.load();
      expect(state, isNotNull);
      expect(state!.entries, hasLength(1));
      expect(state.entries.single.bundleId, 'jingyu.demo.plugin');
      expect(state.entries.single.description, '本地包');
      expect(state.entries.single.publisher, '测试发布者');
      expect(state.entries.single.permissions, {'storage'});
      expect(state.entries.single.platforms, {'android', 'windows'});
      expect(await reopened.readPackage(built.sha256Hex), built.bytes);
    });

    test('坏 market.json 抛 FormatException', () async {
      final marketDir = repository.directory;
      await marketDir.create(recursive: true);
      await File('${marketDir.path}${Platform.pathSeparator}market.json')
          .writeAsString('not json');
      await expectLater(repository.load(), throwsFormatException);
    });

    test('未知字段按严格解析拒绝', () async {
      final marketDir = repository.directory;
      await marketDir.create(recursive: true);
      await File('${marketDir.path}${Platform.pathSeparator}market.json')
          .writeAsString('{"schemaVersion":1,"entries":[],"extra":true}');
      await expectLater(repository.load(), throwsFormatException);
    });

    test('空对象不是合法市场快照（不能当首次运行）', () async {
      final marketDir = repository.directory;
      await marketDir.create(recursive: true);
      await File('${marketDir.path}${Platform.pathSeparator}market.json')
          .writeAsString('{}');
      await expectLater(repository.load(), throwsFormatException);
    });

    test('包文件写入、读取、删除与非法 sha 名', () async {
      final sha = 'c' * 64;
      final bytes = Uint8List.fromList([9, 8, 7]);
      await repository.writePackage(sha, bytes);
      expect(await repository.readPackage(sha), bytes);
      await repository.deletePackage(sha);
      await expectLater(
        repository.readPackage(sha),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => repository.writePackage('../escape', bytes),
        throwsFormatException,
      );
    });

    test('覆盖同名市场包不经过删除窗口，且不残留 .tmp', () async {
      final sha = 'd' * 64;
      final first = Uint8List.fromList([1, 2, 3]);
      final second = Uint8List.fromList([4, 5, 6]);
      await repository.writePackage(sha, first);
      await repository.writePackage(sha, second);
      expect(await repository.readPackage(sha), second);
      final tmp = File(
        '${repository.directory.path}${Platform.pathSeparator}$sha.jingyu-plugin.tmp',
      );
      expect(tmp.existsSync(), isFalse);
    });

    test('rename 失败时清理临时文件并抛原始错误', () async {
      final sha = 'e' * 64;
      final marketDir = repository.directory;
      await marketDir.create(recursive: true);
      final targetPath =
          '${marketDir.path}${Platform.pathSeparator}$sha.jingyu-plugin';
      await Directory(targetPath).create();
      await expectLater(
        repository.writePackage(sha, Uint8List.fromList([7, 8, 9])),
        throwsA(isA<FileSystemException>()),
      );
      expect(File('$targetPath.tmp').existsSync(), isFalse);
    });
  });
}
