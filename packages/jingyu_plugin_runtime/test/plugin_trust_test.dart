import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_plugin_runtime/plugin_trust.dart';
import 'package:test/test.dart';

List<int> _keyBytes(String hex) => List<int>.generate(
  32,
  (index) => int.parse(hex.substring(index * 2, index * 2 + 2), radix: 16),
);

String _keyHex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

String _keyId(List<int> bytes) =>
    crypto.sha256.convert(List<int>.from(bytes)).toString();

/// 一个结构合法、内容可辨认的 v1 信任配置 JSON。
Map<String, Object?> _validJson() => <String, Object?>{
  'schemaVersion': 1,
  'trustedPublicKeys': <String>['a' * 64, 'b' * 64],
  'revokedKeyIds': <String>['c' * 64],
  'requireSignatures': true,
};

void main() {
  group('PluginTrustState 构造与规范化', () {
    test('空配置是 const、无公钥、无需签名', () {
      const state = PluginTrustState.empty;
      expect(state.trustedPublicKeys, isEmpty);
      expect(state.revokedKeyIds, isEmpty);
      expect(state.requireSignatures, isFalse);
      expect(state.isEmpty, isTrue);
      expect(state.toJson(), <String, Object?>{
        'schemaVersion': 1,
        'trustedPublicKeys': <String>[],
        'revokedKeyIds': <String>[],
        'requireSignatures': false,
      });
    });

    test('公钥按原始 hex 升序排序并去重，撤销 keyId 排序去重', () {
      final high = _keyBytes('f' * 64);
      final low = _keyBytes('0' * 64);
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[high, low, high],
        revokedKeyIds: <String>{'f' * 64, '0' * 64, '0' * 64},
        requireSignatures: true,
      );

      expect(state.trustedPublicKeys, hasLength(2));
      expect(_keyHex(state.trustedPublicKeys.first), '0' * 64);
      expect(_keyHex(state.trustedPublicKeys.last), 'f' * 64);
      expect(state.revokedKeyIds.toList(), <String>['0' * 64, 'f' * 64]);
      expect(state.requireSignatures, isTrue);
    });

    test('防御性复制：修改调用方字节不影响已建状态', () {
      final bytes = _keyBytes('1' * 64);
      final state = PluginTrustState(trustedPublicKeys: <List<int>>[bytes]);
      bytes[0] = 0xff;

      expect(state.trustedPublicKeys.single.first, 0x11);
    });

    test('列表与集合不可变', () {
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('2' * 64)],
        revokedKeyIds: <String>{'3' * 64},
      );

      expect(
        () => state.trustedPublicKeys.add(<int>[1]),
        throwsUnsupportedError,
      );
      expect(
        () => state.trustedPublicKeys.first.add(1),
        throwsUnsupportedError,
      );
      expect(() => state.revokedKeyIds.add('4' * 64), throwsUnsupportedError);
    });

    test('公钥字节数不是 32 时拒绝', () {
      expect(
        () => PluginTrustState(
          trustedPublicKeys: <List<int>>[
            <int>[1, 2, 3],
          ],
        ),
        throwsFormatException,
      );
      expect(
        () => PluginTrustState(
          trustedPublicKeys: <List<int>>[List<int>.filled(33, 0)],
        ),
        throwsFormatException,
      );
    });

    test('公钥字节超出 0–255 时拒绝', () {
      final bytes = _keyBytes('0' * 64);
      bytes[0] = 256;
      expect(
        () => PluginTrustState(trustedPublicKeys: <List<int>>[bytes]),
        throwsFormatException,
      );
    });

    test('撤销 keyId 不是 64 位小写 hex 时拒绝', () {
      for (final id in <String>['A' * 64, 'a' * 63, 'a' * 65, 'g' * 64, '']) {
        expect(
          () => PluginTrustState(revokedKeyIds: <String>{id}),
          throwsFormatException,
          reason: '应拒绝 $id',
        );
      }
    });

    test('trustedKeyIds 是原始公钥的 SHA-256 小写 hex', () {
      final bytes = _keyBytes('5' * 64);
      final state = PluginTrustState(trustedPublicKeys: <List<int>>[bytes]);
      expect(state.trustedKeyIds, <String>{_keyId(bytes)});
      expect(state.trustedKeyIds.single, hasLength(64));
      expect(state.trustedKeyIds.single, isNot(_keyHex(bytes)));
    });

    test('相等性按规范内容比较', () {
      final a = PluginTrustState(
        trustedPublicKeys: <List<int>>[
          _keyBytes('a' * 64),
          _keyBytes('b' * 64),
        ],
        revokedKeyIds: <String>{'c' * 64},
        requireSignatures: true,
      );
      final b = PluginTrustState(
        trustedPublicKeys: <List<int>>[
          _keyBytes('b' * 64),
          _keyBytes('a' * 64),
        ],
        revokedKeyIds: <String>{'c' * 64},
        requireSignatures: true,
      );
      final c = a.copyWith(requireSignatures: false);

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });

  group('toJson / fromJson 往返', () {
    test('toJson 输出规范、固定的 v1 结构', () {
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[
          _keyBytes('b' * 64),
          _keyBytes('a' * 64),
        ],
        revokedKeyIds: <String>{'d' * 64, 'c' * 64},
        requireSignatures: true,
      );

      expect(state.toJson(), <String, Object?>{
        'schemaVersion': 1,
        'trustedPublicKeys': <String>['a' * 64, 'b' * 64],
        'revokedKeyIds': <String>['c' * 64, 'd' * 64],
        'requireSignatures': true,
      });
    });

    test('fromJson(toJson()) 往返相等', () {
      final original = PluginTrustState(
        trustedPublicKeys: <List<int>>[
          _keyBytes('a' * 64),
          _keyBytes('b' * 64),
        ],
        revokedKeyIds: <String>{'c' * 64},
        requireSignatures: true,
      );
      final restored = PluginTrustState.fromJson(original.toJson());
      expect(restored, original);
    });

    test('fromJson 接受文档示例形状并排序', () {
      final state = PluginTrustState.fromJson(_validJson());
      expect(state.trustedPublicKeys.map(_keyHex), <String>[
        'a' * 64,
        'b' * 64,
      ]);
      expect(state.revokedKeyIds, <String>{'c' * 64});
      expect(state.requireSignatures, isTrue);
    });

    test('fromJson 输入乱序时输出规范排序', () {
      final state = PluginTrustState.fromJson(<String, Object?>{
        'schemaVersion': 1,
        'trustedPublicKeys': <String>['f' * 64, '0' * 64],
        'revokedKeyIds': <String>['f' * 64, '0' * 64],
        'requireSignatures': false,
      });
      expect(state.trustedPublicKeys.map(_keyHex), <String>[
        '0' * 64,
        'f' * 64,
      ]);
      expect(state.revokedKeyIds.toList(), <String>['0' * 64, 'f' * 64]);
    });

    test('空数组是合法的未配置快照', () {
      final state = PluginTrustState.fromJson(<String, Object?>{
        'schemaVersion': 1,
        'trustedPublicKeys': <String>[],
        'revokedKeyIds': <String>[],
        'requireSignatures': false,
      });
      expect(state, PluginTrustState.empty);
      expect(state, PluginTrustState.fromJson(state.toJson()));
    });

    test('toJson 每次返回新 map，Mutation 不污染状态', () {
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
      );
      final json = state.toJson();
      (json['trustedPublicKeys']! as List<String>).clear();
      expect(state.trustedPublicKeys, hasLength(1));
      expect(state.toJson()['trustedPublicKeys'], hasLength(1));
    });
  });

  group('copyWith', () {
    test('替换单个字段并保留其它字段', () {
      final base = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
        revokedKeyIds: <String>{'b' * 64},
        requireSignatures: true,
      );

      final clearedKeys = base.copyWith(trustedPublicKeys: <List<int>>[]);
      expect(clearedKeys.trustedPublicKeys, isEmpty);
      expect(clearedKeys.revokedKeyIds, base.revokedKeyIds);
      expect(clearedKeys.requireSignatures, isTrue);

      final noRevocations = base.copyWith(revokedKeyIds: <String>{});
      expect(noRevocations.revokedKeyIds, isEmpty);
      expect(noRevocations.trustedPublicKeys, base.trustedPublicKeys);

      final unsignedAllowed = base.copyWith(requireSignatures: false);
      expect(unsignedAllowed.requireSignatures, isFalse);
      expect(unsignedAllowed, isNot(base));
    });

    test('无参数 copyWith 与原状态相等', () {
      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
        revokedKeyIds: <String>{'b' * 64},
        requireSignatures: true,
      );
      expect(state.copyWith(), state);
    });
  });

  group('fromJson 严格拒绝', () {
    test('未知字段被拒绝', () {
      final json = _validJson()..['trustedKeys'] = <String>[];
      expect(() => PluginTrustState.fromJson(json), throwsFormatException);
    });

    test('缺少任一字段都被拒绝', () {
      for (final field in <String>[
        'schemaVersion',
        'trustedPublicKeys',
        'revokedKeyIds',
        'requireSignatures',
      ]) {
        final json = _validJson()..remove(field);
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝缺少 $field',
        );
      }
    });

    test('schemaVersion 必须恰好是整数 1', () {
      for (final value in <Object?>[0, 2, -1, '1', 1.0, true, null]) {
        final json = _validJson()..['schemaVersion'] = value;
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝 schemaVersion=$value',
        );
      }
    });

    test('trustedPublicKeys 必须是字符串数组', () {
      for (final value in <Object?>[
        null,
        'a' * 64,
        <Object?>[1],
        <Object?>[null],
        <String, Object?>{'a': 'b'},
      ]) {
        final json = _validJson()..['trustedPublicKeys'] = value;
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝 trustedPublicKeys=$value',
        );
      }
    });

    test('revokedKeyIds 必须是字符串数组', () {
      for (final value in <Object?>[
        null,
        'a' * 64,
        <Object?>[1],
        <Object?>[null],
        <String, Object?>{'a': 'b'},
      ]) {
        final json = _validJson()..['revokedKeyIds'] = value;
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝 revokedKeyIds=$value',
        );
      }
    });

    test('trustedPublicKeys 的每一项必须是 64 位小写 hex', () {
      for (final value in <String>[
        'A' * 64,
        'a' * 63,
        'a' * 65,
        'g' * 64,
        'a' * 62,
        '',
      ]) {
        final json = _validJson()..['trustedPublicKeys'] = <String>[value];
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝公钥 $value',
        );
      }
    });

    test('revokedKeyIds 的每一项必须是 64 位小写 hex', () {
      for (final value in <String>['A' * 64, 'a' * 63, 'a' * 65, 'g' * 64]) {
        final json = _validJson()..['revokedKeyIds'] = <String>[value];
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝撤销 id $value',
        );
      }
    });

    test('重复公钥被拒绝', () {
      final json = _validJson()
        ..['trustedPublicKeys'] = <String>['a' * 64, 'a' * 64];
      expect(() => PluginTrustState.fromJson(json), throwsFormatException);
    });

    test('重复撤销 keyId 被拒绝', () {
      final json = _validJson()
        ..['revokedKeyIds'] = <String>['c' * 64, 'c' * 64];
      expect(() => PluginTrustState.fromJson(json), throwsFormatException);
    });

    test('requireSignatures 必须是布尔值', () {
      for (final value in <Object?>[0, 1, 'true', null, <Object?>[]]) {
        final json = _validJson()..['requireSignatures'] = value;
        expect(
          () => PluginTrustState.fromJson(json),
          throwsFormatException,
          reason: '应拒绝 requireSignatures=$value',
        );
      }
    });

    test('空对象不是合法快照', () {
      expect(
        () => PluginTrustState.fromJson(<String, Object?>{}),
        throwsFormatException,
      );
    });

    test('解析失败的异常信息不含原始配置值', () {
      final json = _validJson()..['trustedPublicKeys'] = <String>['A' * 64];
      try {
        PluginTrustState.fromJson(json);
        fail('应抛 FormatException');
      } on FormatException catch (error) {
        expect(error.message, isNot(contains('A' * 64)));
        expect(error.message, isNot(contains('a' * 64)));
      }
    });
  });

  group('InMemoryPluginTrustStore', () {
    test('未配置时 load 返回 null，save 后往返', () async {
      final store = InMemoryPluginTrustStore();
      expect(await store.load(), isNull);

      final state = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
        requireSignatures: true,
      );
      await store.save(state);
      expect(await store.load(), state);
      expect(store.state, state);
      expect(store.saveCount, 1);
    });

    test('可注入初始状态', () async {
      final initial = PluginTrustState(revokedKeyIds: <String>{'b' * 64});
      final store = InMemoryPluginTrustStore(initial: initial);
      expect(await store.load(), initial);
    });

    test('可注入保存失败；失败时不改变已存状态', () async {
      final initial = PluginTrustState(
        trustedPublicKeys: <List<int>>[_keyBytes('a' * 64)],
      );
      final store = InMemoryPluginTrustStore(
        initial: initial,
        saveError: StateError('磁盘不可写'),
      );

      final next = initial.copyWith(requireSignatures: true);
      await expectLater(store.save(next), throwsStateError);
      expect(store.state, initial);
      expect(await store.load(), initial);
    });

    test('可注入读取失败', () async {
      final store = InMemoryPluginTrustStore(loadError: StateError('损坏'));
      await expectLater(store.load(), throwsStateError);
    });
  });
}
