/// 私有插件市场（v1 = 设备本地目录）：目录模型与状态机。
///
/// 纯 Dart、无 IO：状态读写通过注入的 [PrivatePluginMarketStore] 完成，包文件
/// 的落盘由调用方（plugin-ui 的 `PluginMarketPackageRepository`）负责。
///
/// 市场只负责“收集包”，不对已安装状态做假设：
/// - 包入库时用 [loadPluginBundle] 校验结构 / API / 平台；依赖未安装不算失败
///   （允许先加包、后补依赖），其它加载问题一律拒绝；
/// - 同一 sha256 视为同一包；同一 bundleId 仅接受更高版本，且原位替换；
/// - 所有变更都走 copy-on-write：先构造新状态并 `save` 成功，才替换内存快照；
///   `save` 失败时内存状态保持不变。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:pub_semver/pub_semver.dart';

import 'plugin_loader.dart';
import 'plugin_versions.dart';

/// 市场操作问题代码。
enum PrivateMarketIssueCode {
  /// 包校验/加载失败（issues 逐条 message）。
  packageInvalid,

  /// 同一 sha256 已在市场。
  samePackage,

  /// 同 bundleId 已存在且新版本 <= 旧版本。
  versionNotNewer,

  notFound,
  storeFailed,
  invalidState,
}

/// 一条市场问题。
class PrivateMarketIssue {
  const PrivateMarketIssue(this.code, this.message, {this.path});

  final PrivateMarketIssueCode code;
  final String message;
  final String? path;

  @override
  String toString() =>
      path == null ? '${code.name}: $message' : '${code.name}($path): $message';
}

/// 市场目录中的一条插件包记录。
class PrivatePluginMarketEntry {
  const PrivatePluginMarketEntry({
    required this.bundleId,
    required this.name,
    required this.version,
    required this.sha256Hex,
    required this.sizeBytes,
    required this.addedAt,
    this.description,
    this.publisher,
    this.permissions = const <String>{},
    this.platforms = const <String>{},
  });

  final String bundleId;
  final String name;

  /// 规范化后的 pub_semver 字符串。
  final String version;
  final String sha256Hex;
  final int sizeBytes;
  final DateTime addedAt;
  final String? description;
  final String? publisher;
  final Set<String> permissions;

  /// 客户端目标平台；只允许 `android`（空集合用于旧的可选快照字段）。
  final Set<String> platforms;

  /// 市场包文件名：`<sha256Hex>.jingyu-plugin`。
  String get packageFileName => '$sha256Hex.jingyu-plugin';

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'bundleId': bundleId,
      'name': name,
      'version': version,
      'sha256Hex': sha256Hex,
      'sizeBytes': sizeBytes,
      'addedAt': addedAt.toIso8601String(),
      'description': description,
      'publisher': publisher,
      'permissions': permissions.toList()..sort(),
      'platforms': platforms.toList()..sort(),
    };
  }

  /// 严格解析（坏数据抛 [FormatException]，未知字段拒绝）。
  factory PrivatePluginMarketEntry.fromJson(Map<String, Object?> json) {
    const allowed = <String>{
      'bundleId',
      'name',
      'version',
      'sha256Hex',
      'sizeBytes',
      'addedAt',
      'description',
      'publisher',
      'permissions',
      'platforms',
    };
    for (final key in json.keys) {
      if (!allowed.contains(key)) {
        throw FormatException('PrivatePluginMarketEntry 存在未知字段：$key');
      }
    }

    final bundleId = _requiredString(json, 'bundleId');
    final name = _requiredString(json, 'name');
    final version = _requiredString(json, 'version');
    try {
      Version.parse(version);
    } on FormatException catch (error) {
      throw FormatException('version 不是合法语义化版本：$version（${error.message}）');
    }

    final sha256Hex = _requiredString(json, 'sha256Hex');
    if (!_sha256Pattern.hasMatch(sha256Hex)) {
      throw const FormatException('sha256Hex 必须是 64 位小写十六进制');
    }

    final sizeBytes = json['sizeBytes'];
    if (sizeBytes is! int || sizeBytes < 0) {
      throw const FormatException('sizeBytes 必须是非负整数');
    }

    final rawAddedAt = _requiredString(json, 'addedAt');
    final addedAt = DateTime.tryParse(rawAddedAt);
    if (addedAt == null) {
      throw FormatException('addedAt 不是合法时间：$rawAddedAt');
    }

    final description = _optionalString(json, 'description');
    final publisher = _optionalString(json, 'publisher');
    final permissions = _stringSet(json['permissions'], 'permissions');
    final platforms = _stringSet(json['platforms'], 'platforms');
    if (platforms.any((platform) => platform != 'android')) {
      throw const FormatException('platforms 只允许 android');
    }

    return PrivatePluginMarketEntry(
      bundleId: bundleId,
      name: name,
      version: version,
      sha256Hex: sha256Hex,
      sizeBytes: sizeBytes,
      addedAt: addedAt,
      description: description,
      publisher: publisher,
      permissions: permissions,
      platforms: platforms,
    );
  }
}

/// 市场状态快照（可整体持久化）。
class PrivatePluginMarketState {
  const PrivatePluginMarketState({
    this.schemaVersion = 1,
    this.entries = const <PrivatePluginMarketEntry>[],
  });

  final int schemaVersion;
  final List<PrivatePluginMarketEntry> entries;

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'schemaVersion': schemaVersion,
      'entries': <Object?>[for (final entry in entries) entry.toJson()],
    };
  }

  /// 严格解析（坏数据抛 [FormatException]，未知字段拒绝）。
  factory PrivatePluginMarketState.fromJson(Map<String, Object?> json) {
    const allowed = <String>{'schemaVersion', 'entries'};
    for (final key in json.keys) {
      if (!allowed.contains(key)) {
        throw FormatException('PrivatePluginMarketState 存在未知字段：$key');
      }
    }

    final schemaVersion = json['schemaVersion'];
    if (schemaVersion is! int) {
      throw const FormatException('schemaVersion 必须是整数');
    }
    if (schemaVersion != 1) {
      throw FormatException('不支持的快照 schemaVersion：$schemaVersion');
    }

    final rawEntries = json['entries'] ?? const <Object?>[];
    if (rawEntries is! List<Object?>) {
      throw const FormatException('entries 必须是数组');
    }

    final entries = <PrivatePluginMarketEntry>[];
    final seenSha256 = <String>{};
    final seenBundleIds = <String>{};
    for (final rawEntry in rawEntries) {
      final entry = PrivatePluginMarketEntry.fromJson(
        _stringKeyedMap(rawEntry, 'entries[]'),
      );
      if (!seenSha256.add(entry.sha256Hex)) {
        throw FormatException('sha256Hex 重复：${entry.sha256Hex}');
      }
      if (!seenBundleIds.add(entry.bundleId.toLowerCase())) {
        throw FormatException('bundleId 重复：${entry.bundleId}');
      }
      entries.add(entry);
    }

    return PrivatePluginMarketState(
      schemaVersion: schemaVersion,
      entries: List<PrivatePluginMarketEntry>.unmodifiable(entries),
    );
  }
}

/// 市场状态存储接口（调用方注入文件/数据库等实现）。
abstract class PrivatePluginMarketStore {
  Future<PrivatePluginMarketState?> load();

  Future<void> save(PrivatePluginMarketState state);
}

/// 内存 store，用于测试与演示。
class InMemoryPrivatePluginMarketStore implements PrivatePluginMarketStore {
  InMemoryPrivatePluginMarketStore([this.state]);

  int loadCalls = 0;
  int saveCalls = 0;
  PrivatePluginMarketState? state;

  @override
  Future<PrivatePluginMarketState?> load() async {
    loadCalls++;
    return state;
  }

  @override
  Future<void> save(PrivatePluginMarketState state) async {
    saveCalls++;
    this.state = state;
  }
}

/// 市场操作结果。
class PrivateMarketOutcome {
  const PrivateMarketOutcome({required this.ok, this.entry, this.issue});

  final bool ok;
  final PrivatePluginMarketEntry? entry;
  final PrivateMarketIssue? issue;

  @override
  String toString() => ok
      ? 'PrivateMarketOutcome(ok, ${entry?.bundleId})'
      : 'PrivateMarketOutcome(${issue?.code.name})';
}

/// 市场包的预览结果（加入市场前的结构与展示信息）。
///
/// [ok] 表示“可以加入市场”：结构与 API / 平台校验通过，或仅有依赖未满足
/// （市场允许先加包、后补依赖）。[issues] 保留完整的加载问题列表，UI 可据此
/// 提示“依赖未安装”等非阻断信息。
class PluginMarketPreview {
  const PluginMarketPreview({
    required this.ok,
    this.bundle,
    required this.sha256Hex,
    this.issues = const <PluginLoadIssue>[],
    this.permissions = const <String>{},
    this.platforms = const <String>{},
  });

  final bool ok;

  /// 解析出的 bundle 描述；[ok] 为 true 时非空。
  final PluginBundle? bundle;

  /// 整个插件包字节的 sha256（小写十六进制）。
  final String sha256Hex;

  /// 完整加载问题列表（含非阻断的 `dependencyUnmet`）。
  final List<PluginLoadIssue> issues;

  /// bundle 内全部插件申请的权限 scope 并集。
  final Set<String> permissions;

  /// bundle 声明的适用平台。
  final Set<String> platforms;

  @override
  String toString() => 'PluginMarketPreview(ok=$ok, issues=${issues.length})';
}

/// 私有插件市场目录。
class PrivatePluginMarket {
  PrivatePluginMarket({
    required PrivatePluginMarketStore store,
    required String platform,
    int hostApiVersion = pluginApiVersion,
    PluginPackageLimits packageLimits = const PluginPackageLimits(),
    DateTime Function()? clock,
  }) : _store = store,
       _platform = platform,
       _hostApiVersion = hostApiVersion,
       _packageLimits = packageLimits,
       _clock = clock ?? DateTime.now;

  final PrivatePluginMarketStore _store;
  final String _platform;
  final int _hostApiVersion;
  final PluginPackageLimits _packageLimits;
  final DateTime Function() _clock;

  PrivatePluginMarketState _state = const PrivatePluginMarketState();
  String? _lastLoadError;
  bool _restored = false;

  String get platform => _platform;

  /// 当前市场条目（不可变视图，按加入顺序）。
  List<PrivatePluginMarketEntry> get entries =>
      List<PrivatePluginMarketEntry>.unmodifiable(_state.entries);

  /// 最近一次 [restore] 失败的原因；成功或未调用时为 null。
  String? get lastLoadError => _lastLoadError;

  /// 从 store 恢复状态。只允许调用一次；坏快照不会抛出，而是留在空状态并记录
  /// [lastLoadError]。
  Future<void> restore() async {
    if (_restored) {
      throw StateError('restore() 只能调用一次');
    }
    _restored = true;
    _lastLoadError = null;
    try {
      final loaded = await _store.load();
      if (loaded == null) {
        _state = const PrivatePluginMarketState();
        return;
      }
      if (loaded.schemaVersion != 1) {
        _lastLoadError = '不支持的快照 schemaVersion：${loaded.schemaVersion}';
        _state = const PrivatePluginMarketState();
        return;
      }
      // 通过 toJson/fromJson 复核并冻结，确保快照严格合法、不可变。
      _state = PrivatePluginMarketState.fromJson(loaded.toJson());
    } on FormatException catch (error) {
      _lastLoadError = error.message;
      _state = const PrivatePluginMarketState();
    } catch (error) {
      _lastLoadError = '读取插件市场状态失败：$error';
      _state = const PrivatePluginMarketState();
    }
  }

  /// 预览一个插件包是否可以加入市场（不修改市场状态）。
  ///
  /// 结构与 API / 平台校验仍走 [loadPluginBundle]（installedVersions 为空）；
  /// 仅有依赖未满足（`dependencyUnmet`）问题时 [PluginMarketPreview.ok] 仍为
  /// true——市场允许先加包、后补依赖，其它问题一律不可加入。
  PluginMarketPreview previewPackage(Uint8List bytes) {
    final loadResult = loadPluginBundle(
      bytes,
      platform: _platform,
      hostApiVersion: _hostApiVersion,
      installedVersions: const <String, String>{},
      packageLimits: _packageLimits,
    );
    final issues = List<PluginLoadIssue>.unmodifiable(loadResult.issues);

    if (loadResult.ok) {
      final loaded = loadResult.bundle!;
      return PluginMarketPreview(
        ok: true,
        bundle: loaded.bundle,
        sha256Hex: loaded.sha256Hex,
        issues: issues,
        permissions: Set<String>.unmodifiable(<String>{
          for (final entry in loaded.entries) ...entry.permissions,
        }),
        platforms: Set<String>.unmodifiable(loaded.bundle.platforms),
      );
    }

    final onlyDependencyIssues =
        issues.isNotEmpty &&
        issues.every(
          (issue) => issue.code == PluginLoadIssueCode.dependencyUnmet,
        );
    if (onlyDependencyIssues) {
      // loadPluginBundle 把任何问题都视为失败并丢弃 bundle；这里单独解析清单
      // 取 bundle 描述，供 UI 预览“依赖未安装但可先加入市场”。
      final bundle = _bundleForDependencyOnlyPackage(bytes);
      if (bundle != null) {
        return PluginMarketPreview(
          ok: true,
          bundle: bundle,
          sha256Hex: loadResult.sha256Hex,
          issues: issues,
          permissions: Set<String>.unmodifiable(<String>{
            for (final plugin in bundle.plugins) ...plugin.permissions,
          }),
          platforms: Set<String>.unmodifiable(bundle.platforms),
        );
      }
    }

    return PluginMarketPreview(
      ok: false,
      sha256Hex: loadResult.sha256Hex,
      issues: issues,
    );
  }

  /// 把一个插件包加入市场。
  ///
  /// 复用 [previewPackage] 做结构 / API / 平台校验：仅依赖未满足的包也可以
  /// 先入库；相同 sha256 拒绝；同 bundleId 仅接受更高版本并原位替换（未显式
  /// 传入 description / publisher 时保留旧条目的非空值）。
  Future<PrivateMarketOutcome> addPackage(
    Uint8List bytes, {
    String? description,
    String? publisher,
  }) async {
    final preview = previewPackage(bytes);
    if (!preview.ok) {
      return _failure(
        PrivateMarketIssueCode.packageInvalid,
        _summarizeLoadIssues(preview.issues),
        path: preview.issues.isEmpty ? null : preview.issues.first.path,
      );
    }
    final bundle = preview.bundle!;
    final version = bundle.version.toString();

    if (_state.entries.any((entry) => entry.sha256Hex == preview.sha256Hex)) {
      return _failure(
        PrivateMarketIssueCode.samePackage,
        '相同插件包已在市场（sha256：${preview.sha256Hex}）',
      );
    }

    final existingIndex = _indexOfBundle(bundle.id);
    var mergedDescription = description;
    var mergedPublisher = publisher;
    if (existingIndex >= 0) {
      final existing = _state.entries[existingIndex];
      try {
        Version.parse(existing.version);
      } on FormatException {
        return _failure(
          PrivateMarketIssueCode.invalidState,
          '市场条目版本号损坏：${existing.version}',
          path: existing.bundleId,
        );
      }
      if (comparePluginVersions(version, existing.version) <= 0) {
        return _failure(
          PrivateMarketIssueCode.versionNotNewer,
          '新版本 $version 不高于市场已有版本 ${existing.version}',
          path: existing.bundleId,
        );
      }
      // 未显式提供展示信息时不静默丢失旧值。
      mergedDescription = description ?? existing.description;
      mergedPublisher = publisher ?? existing.publisher;
    }

    final entry = PrivatePluginMarketEntry(
      bundleId: bundle.id,
      name: bundle.name,
      version: version,
      sha256Hex: preview.sha256Hex,
      sizeBytes: bytes.length,
      addedAt: _clock(),
      description: mergedDescription,
      publisher: mergedPublisher,
      permissions: preview.permissions,
      platforms: preview.platforms,
    );

    final nextEntries = <PrivatePluginMarketEntry>[..._state.entries];
    if (existingIndex >= 0) {
      nextEntries[existingIndex] = entry;
    } else {
      nextEntries.add(entry);
    }
    final next = PrivatePluginMarketState(
      schemaVersion: 1,
      entries: List<PrivatePluginMarketEntry>.unmodifiable(nextEntries),
    );

    final saveFailure = await _save(next);
    if (saveFailure != null) return saveFailure;
    _state = next;
    return PrivateMarketOutcome(ok: true, entry: entry);
  }

  /// 按 sha256 把插件包移出市场。
  Future<PrivateMarketOutcome> removePackage(String sha256Hex) async {
    final normalized = sha256Hex.toLowerCase();
    final index = _state.entries.indexWhere(
      (entry) => entry.sha256Hex == normalized,
    );
    if (index < 0) {
      return _failure(
        PrivateMarketIssueCode.notFound,
        '市场中未找到 sha256 为 $sha256Hex 的插件包',
      );
    }

    final removed = _state.entries[index];
    final nextEntries = <PrivatePluginMarketEntry>[..._state.entries]
      ..removeAt(index);
    final next = PrivatePluginMarketState(
      schemaVersion: 1,
      entries: List<PrivatePluginMarketEntry>.unmodifiable(nextEntries),
    );

    final saveFailure = await _save(next);
    if (saveFailure != null) return saveFailure;
    _state = next;
    return PrivateMarketOutcome(ok: true, entry: removed);
  }

  /// 按 bundleId 查找市场条目（大小写不敏感）。
  PrivatePluginMarketEntry? entryForBundle(String bundleId) {
    for (final entry in _state.entries) {
      if (entry.bundleId.toLowerCase() == bundleId.toLowerCase()) {
        return entry;
      }
    }
    return null;
  }

  int _indexOfBundle(String bundleId) {
    final normalized = bundleId.toLowerCase();
    for (var index = 0; index < _state.entries.length; index++) {
      if (_state.entries[index].bundleId.toLowerCase() == normalized) {
        return index;
      }
    }
    return -1;
  }

  /// 仅依赖未满足时，从清单解析 bundle 描述；结构问题返回 null。
  ///
  /// 调用前 [loadPluginBundle] 已确认包结构与 API / 平台校验通过，这里只读取
  /// `plugin.json` 供 UI 预览展示，不再重复做语义校验。
  PluginBundle? _bundleForDependencyOnlyPackage(Uint8List bytes) {
    try {
      final extraction = extractPluginPackage(bytes, limits: _packageLimits);
      if (!extraction.ok) return null;
      final manifestBytes = extraction.files['plugin.json'];
      if (manifestBytes == null) return null;
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map<Object?, Object?>) return null;
      final manifest = <String, Object?>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        if (key is! String) return null;
        manifest[key] = entry.value;
      }
      return PluginBundle.fromJson(manifest);
    } on Object {
      return null;
    }
  }

  Future<PrivateMarketOutcome?> _save(PrivatePluginMarketState next) async {
    try {
      await _store.save(next);
    } catch (error) {
      return _failure(PrivateMarketIssueCode.storeFailed, '保存插件市场状态失败：$error');
    }
    return null;
  }

  PrivateMarketOutcome _failure(
    PrivateMarketIssueCode code,
    String message, {
    String? path,
  }) {
    return PrivateMarketOutcome(
      ok: false,
      issue: PrivateMarketIssue(code, message, path: path),
    );
  }
}

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

String _requiredString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('$key 必须是非空字符串');
  }
  return value;
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String || value.isEmpty) {
    throw FormatException('$key 必须是非空字符串或 null');
  }
  return value;
}

Set<String> _stringSet(Object? raw, String what) {
  final values = raw ?? const <Object?>[];
  if (values is! List<Object?>) {
    throw FormatException('$what 必须是字符串数组');
  }
  final out = <String>{};
  for (final value in values) {
    if (value is! String || value.isEmpty) {
      throw FormatException('$what 必须是非空字符串数组');
    }
    out.add(value);
  }
  return Set<String>.unmodifiable(out);
}

Map<String, Object?> _stringKeyedMap(Object? raw, String what) {
  if (raw is! Map<Object?, Object?>) {
    throw FormatException('$what 必须是 JSON 对象');
  }
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw FormatException('$what 的键必须是字符串');
    }
    out[key] = entry.value;
  }
  return out;
}

String _summarizeLoadIssues(List<PluginLoadIssue> issues) {
  if (issues.isEmpty) return '插件包加载失败';
  return issues.map((issue) => issue.message).join('；');
}
