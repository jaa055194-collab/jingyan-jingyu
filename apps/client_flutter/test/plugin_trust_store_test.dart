import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/data/plugin_trust_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';

List<int> _keyBytes(int fill) => List<int>.filled(32, fill);

String _keyHex(int fill) => List<int>.filled(
  32,
  fill,
).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

PluginTrustState _state({bool requireSignatures = false}) => PluginTrustState(
  trustedPublicKeys: <List<int>>[_keyBytes(0x11)],
  revokedKeyIds: <String>{'c' * 64},
  requireSignatures: requireSignatures,
);

void main() {
  group('JsonFilePluginTrustStore', () {
    late Directory temp;
    late File file;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('plugin_trust_store_test_');
      file = File('${temp.path}${Platform.pathSeparator}trust.json');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('文件不存在（含 .bak）时返回 null（首次运行）', () async {
      final store = JsonFilePluginTrustStore(file);
      expect(await store.load(), isNull);
      expect(file.existsSync(), isFalse);
    });

    test('save 后 load 往返真实 PluginTrustState', () async {
      final store = JsonFilePluginTrustStore(file);
      final state = _state(requireSignatures: true);
      await store.save(state);

      final reloaded = await JsonFilePluginTrustStore(file).load();
      expect(reloaded, state);
      expect(reloaded!.trustedPublicKeys, hasLength(1));
      expect(reloaded.trustedKeyIds, hasLength(1));
      expect(reloaded.revokedKeyIds, <String>{'c' * 64});
      expect(reloaded.requireSignatures, isTrue);
    });

    test('落盘内容是规范 v1 JSON（字段固定、数组排序）', () async {
      final store = JsonFilePluginTrustStore(file);
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes(0xff), _keyBytes(0x00)],
        revokedKeyIds: <String>{'d' * 64, 'a' * 64},
      );
      await store.save(state);

      final raw = jsonDecode(await file.readAsString());
      expect(raw, isA<Map<String, dynamic>>());
      final json = (raw! as Map<String, dynamic>).cast<String, Object?>();
      expect(json.keys.toSet(), <String>{
        'schemaVersion',
        'trustedPublicKeys',
        'revokedKeyIds',
        'requireSignatures',
      });
      expect(json, state.toJson());
      expect(json['trustedPublicKeys'], <String>[_keyHex(0x00), _keyHex(0xff)]);
      expect(json['revokedKeyIds'], <String>['a' * 64, 'd' * 64]);
    });

    test('第二次保存保留 .bak，主文件损坏时从 .bak 恢复', () async {
      final store = JsonFilePluginTrustStore(file);
      final first = _state();
      final second = _state(requireSignatures: true);
      await store.save(first);
      await store.save(second);

      final backup = File('${file.path}.bak');
      expect(backup.existsSync(), isTrue);
      expect(await JsonFilePluginTrustStore(backup).load(), first);

      await file.writeAsString('{not-json', flush: true);
      final recovered = await JsonFilePluginTrustStore(file).load();
      expect(recovered, first);
    });

    test('文件缺失但 .bak 存在时从 .bak 读取', () async {
      final store = JsonFilePluginTrustStore(file);
      final state = _state();
      await store.save(state);
      await store.save(state.copyWith(requireSignatures: true));

      expect(file.existsSync(), isTrue);
      await file.delete();
      expect(await JsonFilePluginTrustStore(file).load(), state);
    });

    test('主文件损坏且没有 .bak 时抛 FormatException（不静默当空状态）', () async {
      await file.writeAsString('{not-json', flush: true);
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('主文件与 .bak 都损坏时抛 FormatException', () async {
      await file.writeAsString('{not-json', flush: true);
      await File('${file.path}.bak').writeAsString('[1,2,3]', flush: true);
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('空对象不是合法快照（不能当首次运行）', () async {
      await file.writeAsString('{}', flush: true);
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('未知字段按严格解析拒绝', () async {
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'trustedPublicKeys': <String>[],
          'revokedKeyIds': <String>[],
          'requireSignatures': false,
          'privateKey': 'x',
        }),
        flush: true,
      );
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('schemaVersion 不是 1 时拒绝', () async {
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 2,
          'trustedPublicKeys': <String>[],
          'revokedKeyIds': <String>[],
          'requireSignatures': false,
        }),
        flush: true,
      );
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('重复公钥/非法 hex 时拒绝', () async {
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 1,
          'trustedPublicKeys': <String>['A' * 64],
          'revokedKeyIds': <String>[],
          'requireSignatures': false,
        }),
        flush: true,
      );
      final store = JsonFilePluginTrustStore(file);
      await expectLater(store.load(), throwsFormatException);
    });

    test('写入使用临时文件 + rename，不残留 .tmp 并自动建父目录', () async {
      final nested = File(
        '${temp.path}${Platform.pathSeparator}plugins'
        '${Platform.pathSeparator}trust.json',
      );
      final store = JsonFilePluginTrustStore(nested);
      await store.save(_state());

      expect(nested.existsSync(), isTrue);
      expect(File('${nested.path}.tmp').existsSync(), isFalse);
    });

    test('可作为 PluginTrustStore 使用', () async {
      final PluginTrustStore store = JsonFilePluginTrustStore(file);
      await store.save(_state());
      expect(await store.load(), isNotNull);
    });
  });
}
