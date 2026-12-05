/// 私有插件市场测试：快照序列化 / restore / addPackage / removePackage。
///
/// 统一使用真实 `buildPluginPackage` 构造插件包、真实 `loadPluginBundle` 加载，
/// 不使用 fake loader。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:jingyu_plugin_runtime/src/plugin_market.dart';
import 'package:test/test.dart';

const String _alpha = 'com.example.alpha';
const String _beta = 'com.example.beta';
const String _app = 'com.example.app';

DateTime _fixedClock() => DateTime.utc(2026, 1, 2, 3, 4, 5);

PrivatePluginMarket _newMarket({
  PrivatePluginMarketStore? store,
  DateTime Function()? clock,
  String platform = 'android',
}) {
  return PrivatePluginMarket(
    store: store ?? InMemoryPrivatePluginMarketStore(),
    platform: platform,
    clock: clock ?? _fixedClock,
  );
}

Map<String, Object?> _entry({
  String? id,
  String runtime = 'webview',
  String? entry = 'index.html',
  List<String> slots = const <String>[],
  List<String> permissions = const <String>[],
  String network = 'deny',
}) {
  final map = <String, Object?>{
    'runtime': runtime,
    'slots': slots,
    'permissions': permissions,
    'network': network,
  };
  if (id != null) map['id'] = id;
  if (entry != null) map['entry'] = entry;
  return map;
}

BuiltPluginPackage _buildPackage({
  required String bundleId,
  String version = '1.0.0',
  String name = '测试插件',
  List<Map<String, Object?>>? plugins,
  List<Object?> dependencies = const <Object?>[],
  Map<String, List<int>>? files,
  int apiVersion = 1,
  List<String> platforms = const <String>['android'],
}) {
  final entries =
      plugins ?? <Map<String, Object?>>[_entry(id: '$bundleId.plugin')];
  final defaultFiles = <String, List<int>>{
    'index.html': utf8.encode('<html><body>ok</body></html>'),
  };
  return buildPluginPackage(
    manifest: <String, Object?>{
      'id': bundleId,
      'name': name,
      'version': version,
      'apiVersion': apiVersion,
      'type': 'bundle',
      'plugins': entries,
      'dependencies': dependencies,
      'platforms': platforms,
    },
    files: files ?? defaultFiles,
  );
}

PrivatePluginMarketEntry _sampleEntry({
  String bundleId = 'com.example.demo',
  String version = '1.2.3',
  String sha256Hex =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
}) {
  return PrivatePluginMarketEntry(
    bundleId: bundleId,
    name: '演示插件',
    version: version,
    sha256Hex: sha256Hex,
    sizeBytes: 1234,
    addedAt: DateTime.utc(2026, 5, 6, 7, 8, 9),
    description: '用于演示',
    publisher: '鲸言鲸语',
    permissions: const <String>{'chat.send', 'storage'},
    platforms: const <String>{'android'},
  );
}

Map<String, Object?> _jsonRoundtrip(Map<String, Object?> value) {
  return jsonDecode(jsonEncode(value)) as Map<String, Object?>;
}

/// 可注入失败的测试 store。
class _TestStore implements PrivatePluginMarketStore {
  _TestStore({this.initial});

  PrivatePluginMarketState? initial;
  PrivatePluginMarketState? lastSaved;
  int loadCalls = 0;
  int saveCalls = 0;
  bool failSave = false;
  bool throwFormatLoad = false;
  bool throwGenericLoad = false;

  @override
  Future<PrivatePluginMarketState?> load() async {
    loadCalls++;
    if (throwFormatLoad) throw const FormatException('坏快照');
    if (throwGenericLoad) throw StateError('磁盘读取失败');
    return initial;
  }

  @override
  Future<void> save(PrivatePluginMarketState state) async {
    saveCalls++;
    if (failSave) throw StateError('磁盘写入失败');
    initial = state;
    lastSaved = state;
  }
}

void main() {
  group('快照序列化', () {
    test('PrivatePluginMarketEntry.toJson/fromJson 往返保留全部字段', () {
      final entry = _sampleEntry();
      final restored = PrivatePluginMarketEntry.fromJson(
        _jsonRoundtrip(entry.toJson()),
      );

      expect(restored.bundleId, entry.bundleId);
      expect(restored.name, entry.name);
      expect(restored.version, entry.version);
      expect(restored.sha256Hex, entry.sha256Hex);
      expect(restored.sizeBytes, entry.sizeBytes);
      expect(restored.addedAt, entry.addedAt);
      expect(restored.description, entry.description);
      expect(restored.publisher, entry.publisher);
      expect(restored.permissions, <String>{'chat.send', 'storage'});
      expect(restored.platforms, <String>{'android'});
      expect(restored.packageFileName, '${entry.sha256Hex}.jingyu-plugin');
    });

    test('PrivatePluginMarketEntry 未填写可选字段时往返为 null / 空集合', () {
      final entry = PrivatePluginMarketEntry(
        bundleId: 'com.example.minimal',
        name: '最小插件',
        version: '0.1.0',
        sha256Hex:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        sizeBytes: 0,
        addedAt: DateTime.utc(2026, 1, 1),
      );
      final restored = PrivatePluginMarketEntry.fromJson(
        _jsonRoundtrip(entry.toJson()),
      );

      expect(restored.description, isNull);
      expect(restored.publisher, isNull);
      expect(restored.permissions, isEmpty);
      expect(restored.platforms, isEmpty);
      expect(restored.packageFileName, endsWith('.jingyu-plugin'));
    });

    test('PrivatePluginMarketState.toJson/fromJson 往返 entries', () {
      final state = PrivatePluginMarketState(
        entries: <PrivatePluginMarketEntry>[
          _sampleEntry(),
          _sampleEntry(
            bundleId: 'com.example.other',
            sha256Hex:
                'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
          ),
        ],
      );
      final restored = PrivatePluginMarketState.fromJson(
        _jsonRoundtrip(state.toJson()),
      );

      expect(restored.schemaVersion, 1);
      expect(restored.entries, hasLength(2));
      expect(restored.entries[0].bundleId, 'com.example.demo');
      expect(restored.entries[1].bundleId, 'com.example.other');
    });

    test('fromJson 拒绝未知字段', () {
      final entryJson = _jsonRoundtrip(_sampleEntry().toJson())
        ..['extra'] = true;
      expect(
        () => PrivatePluginMarketEntry.fromJson(entryJson),
        throwsFormatException,
      );

      final stateJson = _jsonRoundtrip(
        PrivatePluginMarketState(
          entries: <PrivatePluginMarketEntry>[_sampleEntry()],
        ).toJson(),
      )..['extra'] = true;
      expect(
        () => PrivatePluginMarketState.fromJson(stateJson),
        throwsFormatException,
      );
    });

    test('fromJson 拒绝坏版本号', () {
      final json = _jsonRoundtrip(_sampleEntry().toJson())..['version'] = '1.0';
      expect(
        () => PrivatePluginMarketEntry.fromJson(json),
        throwsFormatException,
      );
    });

    test('fromJson 拒绝 Windows 客户端平台', () {
      final json = _jsonRoundtrip(_sampleEntry().toJson())
        ..['platforms'] = <String>['android', 'windows'];

      expect(
        () => PrivatePluginMarketEntry.fromJson(json),
        throwsFormatException,
      );
    });

    test('fromJson 拒绝坏 sha256Hex', () {
      for (final bad in <String>['xyz', 'A' * 64, 'a' * 63]) {
        final json = _jsonRoundtrip(_sampleEntry().toJson())
          ..['sha256Hex'] = bad;
        expect(
          () => PrivatePluginMarketEntry.fromJson(json),
          throwsFormatException,
          reason: '应为非法 sha256：$bad',
        );
      }
    });

    test('fromJson 拒绝坏 sizeBytes / 坏 addedAt', () {
      final badSize = _jsonRoundtrip(_sampleEntry().toJson())
        ..['sizeBytes'] = -1;
      expect(
        () => PrivatePluginMarketEntry.fromJson(badSize),
        throwsFormatException,
      );

      final badTime = _jsonRoundtrip(_sampleEntry().toJson())
        ..['addedAt'] = 'not-a-time';
      expect(
        () => PrivatePluginMarketEntry.fromJson(badTime),
        throwsFormatException,
      );
    });

    test('PrivatePluginMarketState.fromJson 拒绝重复 bundleId / sha256', () {
      final duplicateBundle = PrivatePluginMarketState(
        entries: <PrivatePluginMarketEntry>[
          _sampleEntry(),
          _sampleEntry(
            sha256Hex:
                'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
          ),
        ],
      );
      expect(
        () => PrivatePluginMarketState.fromJson(
          _jsonRoundtrip(duplicateBundle.toJson()),
        ),
        throwsFormatException,
      );

      final duplicateSha = PrivatePluginMarketState(
        entries: <PrivatePluginMarketEntry>[
          _sampleEntry(),
          _sampleEntry(bundleId: 'com.example.other'),
        ],
      );
      expect(
        () => PrivatePluginMarketState.fromJson(
          _jsonRoundtrip(duplicateSha.toJson()),
        ),
        throwsFormatException,
      );
    });
  });

  group('restore', () {
    test('restore 读取有效快照', () async {
      final store = _TestStore(
        initial: PrivatePluginMarketState(
          entries: <PrivatePluginMarketEntry>[_sampleEntry()],
        ),
      );
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, hasLength(1));
      expect(market.entries.single.bundleId, 'com.example.demo');
      expect(market.lastLoadError, isNull);
      expect(store.loadCalls, 1);
    });

    test('restore 空 store 得到空状态', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, isEmpty);
      expect(market.lastLoadError, isNull);
    });

    test('restore 坏快照保持空状态并记录 lastLoadError', () async {
      final store = _TestStore()..throwFormatLoad = true;
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, isEmpty);
      expect(market.lastLoadError, contains('坏快照'));
    });

    test('restore 不支持 schemaVersion 时保持空状态', () async {
      final store = _TestStore(
        initial: const PrivatePluginMarketState(schemaVersion: 2),
      );
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, isEmpty);
      expect(market.lastLoadError, contains('schemaVersion'));
    });

    test('restore 快照内条目损坏时保持空状态', () async {
      final store = _TestStore(
        initial: PrivatePluginMarketState(
          entries: <PrivatePluginMarketEntry>[
            _sampleEntry(version: 'not-a-version'),
          ],
        ),
      );
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, isEmpty);
      expect(market.lastLoadError, contains('version'));
    });

    test('restore 读取抛异常时记录 lastLoadError 且不抛出', () async {
      final store = _TestStore()..throwGenericLoad = true;
      final market = _newMarket(store: store);
      await market.restore();

      expect(market.entries, isEmpty);
      expect(market.lastLoadError, isNotNull);
    });

    test('restore 只能调用一次', () async {
      final market = _newMarket(store: _TestStore());
      await market.restore();
      await expectLater(market.restore(), throwsStateError);
    });
  });

  group('previewPackage', () {
    test('previewPackage 对合法包返回 bundle / sha / 权限 / 平台且不写状态', () {
      final market = _newMarket();
      final package = _buildPackage(
        bundleId: _alpha,
        version: '1.2.0',
        name: 'Alpha 插件',
        plugins: <Map<String, Object?>>[
          _entry(
            id: 'com.example.alpha.plugin',
            permissions: <String>['chat.send', 'storage'],
          ),
        ],
      );

      final preview = market.previewPackage(package.bytes);

      expect(preview.ok, isTrue);
      expect(preview.bundle, isNotNull);
      expect(preview.bundle!.id, _alpha);
      expect(preview.bundle!.name, 'Alpha 插件');
      expect(preview.bundle!.version.toString(), '1.2.0');
      expect(preview.sha256Hex, package.sha256Hex);
      expect(preview.issues, isEmpty);
      expect(preview.permissions, <String>{'chat.send', 'storage'});
      expect(preview.platforms, <String>{'android'});
      expect(market.entries, isEmpty);
    });

    test('previewPackage 对仅依赖未装的包仍为 ok 并保留依赖问题', () {
      final market = _newMarket();
      final package = _buildPackage(
        bundleId: _app,
        version: '1.0.0',
        name: '应用插件',
        plugins: <Map<String, Object?>>[
          _entry(
            id: 'com.example.app.main',
            permissions: <String>['model.invoke'],
          ),
        ],
        dependencies: <Object?>['com.example.base.plugin@^1.0.0'],
      );

      final preview = market.previewPackage(package.bytes);

      expect(preview.ok, isTrue);
      expect(preview.bundle, isNotNull);
      expect(preview.bundle!.id, _app);
      expect(preview.sha256Hex, package.sha256Hex);
      expect(preview.issues, hasLength(1));
      expect(preview.issues.single.code, PluginLoadIssueCode.dependencyUnmet);
      expect(preview.permissions, <String>{'model.invoke'});
      expect(preview.platforms, <String>{'android'});
      expect(market.entries, isEmpty);
    });

    test('previewPackage 对坏包返回 ok=false / bundle=null / issues', () {
      final market = _newMarket();
      final built = buildPluginPackage(
        manifest: <String, Object?>{'id': 'bad'},
      );

      final preview = market.previewPackage(built.bytes);

      expect(preview.ok, isFalse);
      expect(preview.bundle, isNull);
      expect(preview.sha256Hex, built.sha256Hex);
      expect(preview.issues, isNotEmpty);
      expect(preview.permissions, isEmpty);
      expect(preview.platforms, isEmpty);
    });

    test('previewPackage 对平台不支持的包返回 ok=false', () {
      final market = _newMarket(platform: 'windows');
      final package = _buildPackage(
        bundleId: _alpha,
        platforms: <String>['android'],
      );

      final preview = market.previewPackage(package.bytes);

      expect(preview.ok, isFalse);
      expect(preview.bundle, isNull);
      expect(
        preview.issues.map((issue) => issue.code),
        contains(PluginLoadIssueCode.platformUnsupported),
      );
    });
  });

  group('addPackage', () {
    test('addPackage 成功：条目字段与不可变视图正确并持久化', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      final package = _buildPackage(
        bundleId: _alpha,
        version: '1.2.0',
        name: 'Alpha 插件',
        plugins: <Map<String, Object?>>[
          _entry(
            id: 'com.example.alpha.plugin',
            permissions: <String>['chat.send', 'storage'],
          ),
        ],
      );

      final outcome = await market.addPackage(
        package.bytes,
        description: '第一个插件',
        publisher: '鲸言鲸语',
      );

      expect(outcome.ok, isTrue);
      expect(outcome.issue, isNull);
      final entry = outcome.entry!;
      expect(entry.bundleId, _alpha);
      expect(entry.name, 'Alpha 插件');
      expect(entry.version, '1.2.0');
      expect(entry.sha256Hex, package.sha256Hex);
      expect(entry.sizeBytes, package.bytes.length);
      expect(entry.addedAt, _fixedClock());
      expect(entry.description, '第一个插件');
      expect(entry.publisher, '鲸言鲸语');
      expect(entry.permissions, <String>{'chat.send', 'storage'});
      expect(entry.platforms, <String>{'android'});
      expect(entry.packageFileName, '${package.sha256Hex}.jingyu-plugin');

      expect(market.entries, hasLength(1));
      expect(market.entryForBundle(_alpha), same(entry));
      expect(store.saveCalls, 1);
      expect(() => market.entries.add(entry), throwsUnsupportedError);
    });

    test('addPackage 拒绝坏包', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      final outcome = await market.addPackage(
        Uint8List.fromList(utf8.encode('not a zip')),
      );

      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.packageInvalid);
      expect(outcome.issue!.message, isNotEmpty);
      expect(market.entries, isEmpty);
      expect(store.saveCalls, 0);
    });

    test('addPackage 拒绝不合法的 plugin.json', () async {
      final market = _newMarket();
      final built = buildPluginPackage(
        manifest: <String, Object?>{'id': 'bad'},
      );
      final outcome = await market.addPackage(built.bytes);

      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.packageInvalid);
      expect(market.entries, isEmpty);
    });

    test('addPackage 拒绝平台不支持 / API 不匹配的包', () async {
      final windowsMarket = _newMarket(platform: 'windows');
      final wrongPlatform = _buildPackage(
        bundleId: _alpha,
        platforms: <String>['android'],
      );
      expect(
        (await windowsMarket.addPackage(wrongPlatform.bytes)).issue!.code,
        PrivateMarketIssueCode.packageInvalid,
      );

      final market = _newMarket();
      final wrongApi = _buildPackage(bundleId: _alpha, apiVersion: 2);
      expect(
        (await market.addPackage(wrongApi.bytes)).issue!.code,
        PrivateMarketIssueCode.packageInvalid,
      );
    });

    test('addPackage 拒绝相同 sha256 的重复包', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      final package = _buildPackage(bundleId: _alpha);

      expect((await market.addPackage(package.bytes)).ok, isTrue);
      final second = await market.addPackage(package.bytes);

      expect(second.ok, isFalse);
      expect(second.issue!.code, PrivateMarketIssueCode.samePackage);
      expect(market.entries, hasLength(1));
      expect(store.saveCalls, 1);
    });

    test('addPackage 拒绝同版本与降级版本', () async {
      final market = _newMarket();
      expect(
        (await market.addPackage(
          _buildPackage(
            bundleId: _alpha,
            version: '1.0.0',
            name: 'Alpha',
          ).bytes,
        )).ok,
        isTrue,
      );

      final sameVersion = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '1.0.0',
          name: 'Alpha 改名',
        ).bytes,
      );
      expect(sameVersion.issue!.code, PrivateMarketIssueCode.versionNotNewer);
      expect(market.entries.single.name, 'Alpha');

      final downgrade = await market.addPackage(
        _buildPackage(bundleId: _alpha, version: '0.9.0').bytes,
      );
      expect(downgrade.issue!.code, PrivateMarketIssueCode.versionNotNewer);
      expect(market.entries.single.version, '1.0.0');
    });

    test('addPackage 新版本原位替换并刷新 addedAt', () async {
      var now = DateTime.utc(2026, 1, 1);
      final market = _newMarket(clock: () => now);
      expect(
        (await market.addPackage(
          _buildPackage(
            bundleId: _alpha,
            version: '1.0.0',
            name: 'Alpha v1',
          ).bytes,
        )).ok,
        isTrue,
      );
      expect(
        (await market.addPackage(
          _buildPackage(bundleId: _beta, version: '1.0.0').bytes,
        )).ok,
        isTrue,
      );
      final firstAddedAt = market.entryForBundle(_alpha)!.addedAt;

      now = DateTime.utc(2026, 2, 2);
      final outcome = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '2.0.0',
          name: 'Alpha v2',
        ).bytes,
      );

      expect(outcome.ok, isTrue);
      expect(market.entries, hasLength(2));
      expect(market.entries[0].bundleId, _alpha);
      expect(market.entries[0].version, '2.0.0');
      expect(market.entries[0].name, 'Alpha v2');
      expect(market.entries[0].addedAt, DateTime.utc(2026, 2, 2));
      expect(market.entries[0].addedAt, isNot(firstAddedAt));
      expect(market.entries[1].bundleId, _beta);
    });

    test('addPackage 原位替换时保留旧 description/publisher，显式传入则覆盖', () async {
      final market = _newMarket();
      final v1 = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '1.0.0',
          name: 'Alpha v1',
        ).bytes,
        description: '旧描述',
        publisher: '旧发布者',
      );
      expect(v1.ok, isTrue);

      final v2 = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '2.0.0',
          name: 'Alpha v2',
        ).bytes,
      );
      expect(v2.entry!.description, '旧描述');
      expect(v2.entry!.publisher, '旧发布者');

      final v3 = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '3.0.0',
          name: 'Alpha v3',
        ).bytes,
        description: '新描述',
      );
      expect(v3.entry!.description, '新描述');
      expect(v3.entry!.publisher, '旧发布者');
      expect(market.entries.single.description, '新描述');
      expect(market.entries.single.publisher, '旧发布者');
    });

    test('addPackage 版本判定与 PluginManager 一致（build 元数据参与比较）', () async {
      final market = _newMarket();
      expect(
        (await market.addPackage(
          _buildPackage(
            bundleId: _alpha,
            version: '1.0.0+build1',
            name: 'Alpha build1',
          ).bytes,
        )).ok,
        isTrue,
      );

      // build2 高于 build1：pub_semver 允许原位更新。
      final newer = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '1.0.0+build2',
          name: 'Alpha build2',
        ).bytes,
      );
      expect(newer.ok, isTrue);
      expect(newer.entry!.version, '1.0.0+build2');
      expect(market.entries.single.name, 'Alpha build2');

      // 无 build 的 1.0.0 低于已有 1.0.0+build2：拒绝。
      final plain = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '1.0.0',
          name: 'Alpha plain',
        ).bytes,
      );
      expect(plain.ok, isFalse);
      expect(plain.issue!.code, PrivateMarketIssueCode.versionNotNewer);
      expect(market.entries.single.version, '1.0.0+build2');
    });

    test('addPackage 允许依赖未安装的包先入库', () async {
      final market = _newMarket();
      final package = _buildPackage(
        bundleId: _app,
        name: '应用插件',
        plugins: <Map<String, Object?>>[
          _entry(
            id: 'com.example.app.main',
            permissions: <String>['model.invoke'],
          ),
        ],
        dependencies: <Object?>['com.example.base.plugin@^1.0.0'],
      );

      final outcome = await market.addPackage(package.bytes);

      expect(outcome.ok, isTrue, reason: outcome.issue?.message);
      expect(outcome.entry!.bundleId, _app);
      expect(outcome.entry!.permissions, <String>{'model.invoke'});
      expect(market.entryForBundle(_app), isNotNull);
    });

    test('addPackage 依赖未满足但同时有其它问题时拒绝', () async {
      final market = _newMarket();
      final package = _buildPackage(
        bundleId: _app,
        apiVersion: 2,
        dependencies: <Object?>['com.example.base.plugin@^1.0.0'],
      );

      final outcome = await market.addPackage(package.bytes);
      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.packageInvalid);
      expect(market.entries, isEmpty);
    });

    test('addPackage store 保存失败时内存不变', () async {
      final store = _TestStore()..failSave = true;
      final market = _newMarket(store: store);
      final package = _buildPackage(bundleId: _alpha);

      final outcome = await market.addPackage(package.bytes);

      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.storeFailed);
      expect(market.entries, isEmpty);
      expect(store.initial, isNull);
      expect(store.saveCalls, 1);
    });

    test('addPackage 替换时 store 保存失败保留旧条目', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      expect(
        (await market.addPackage(
          _buildPackage(
            bundleId: _alpha,
            version: '1.0.0',
            name: 'Alpha v1',
          ).bytes,
        )).ok,
        isTrue,
      );
      final oldEntry = market.entries.single;

      store.failSave = true;
      final outcome = await market.addPackage(
        _buildPackage(
          bundleId: _alpha,
          version: '2.0.0',
          name: 'Alpha v2',
        ).bytes,
      );

      expect(outcome.issue!.code, PrivateMarketIssueCode.storeFailed);
      expect(market.entries.single, same(oldEntry));
      expect(market.entries.single.version, '1.0.0');
    });

    test('entryForBundle 大小写不敏感', () async {
      final market = _newMarket();
      await market.addPackage(_buildPackage(bundleId: _alpha).bytes);
      expect(market.entryForBundle('COM.EXAMPLE.ALPHA'), isNotNull);
      expect(market.entryForBundle('com.example.unknown'), isNull);
    });
  });

  group('removePackage', () {
    test('removePackage 成功后从市场移除并返回被移除条目', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      final first = _buildPackage(bundleId: _alpha);
      final second = _buildPackage(bundleId: _beta);
      await market.addPackage(first.bytes);
      await market.addPackage(second.bytes);

      final outcome = await market.removePackage(first.sha256Hex);

      expect(outcome.ok, isTrue);
      expect(outcome.entry!.bundleId, _alpha);
      expect(market.entries, hasLength(1));
      expect(market.entries.single.bundleId, _beta);
      expect(market.entryForBundle(_alpha), isNull);
      expect(store.saveCalls, 3);
    });

    test('removePackage 未找到时返回 notFound', () async {
      final market = _newMarket();
      final outcome = await market.removePackage('a' * 64);

      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.notFound);
    });

    test('removePackage store 保存失败时内存不变', () async {
      final store = _TestStore();
      final market = _newMarket(store: store);
      final package = _buildPackage(bundleId: _alpha);
      await market.addPackage(package.bytes);
      expect(market.entries, hasLength(1));

      store.failSave = true;
      final outcome = await market.removePackage(package.sha256Hex);

      expect(outcome.ok, isFalse);
      expect(outcome.issue!.code, PrivateMarketIssueCode.storeFailed);
      expect(market.entries, hasLength(1));
      expect(market.entries.single.bundleId, _alpha);
    });
  });
}
