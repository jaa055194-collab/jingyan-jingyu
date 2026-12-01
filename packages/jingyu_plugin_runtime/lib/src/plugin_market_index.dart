/// Explicitly enabled, bounded HTTP plugin market indexes.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:pub_semver/pub_semver.dart';

import 'plugin_compatibility.dart';
import 'plugin_ecosystem_common.dart';
import 'plugin_manager.dart';

/// Why a market index operation could not produce a trustworthy page.
enum PluginMarketIndexIssueCode {
  remoteDisabled,
  invalidQuery,
  invalidInstalledState,
  cancelled,
  httpFailure,
  transportFailure,
  responseTooLarge,
  invalidIndex,
  crossOriginNext,
  pageLimitExceeded,
  entryLimitExceeded,
}

/// A structured market index diagnostic.
final class PluginMarketIndexIssue {
  const PluginMarketIndexIssue(this.code, this.message, {this.uri, this.path});

  final PluginMarketIndexIssueCode code;
  final String message;
  final Uri? uri;
  final String? path;

  @override
  String toString() => '${code.name}: $message';
}

/// Resource limits applied before and while decoding untrusted index JSON.
final class PluginMarketIndexLimits {
  const PluginMarketIndexLimits({
    this.maxPageBytes = 1024 * 1024,
    this.maxTotalBytes = 4 * 1024 * 1024,
    this.maxPages = 16,
    this.maxEntries = 1000,
    this.maxJsonDepth = 32,
    this.maxStringLength = 4096,
    this.maxPlatforms = 16,
    this.maxPermissions = 64,
  });

  final int maxPageBytes;
  final int maxTotalBytes;
  final int maxPages;
  final int maxEntries;
  final int maxJsonDepth;
  final int maxStringLength;
  final int maxPlatforms;
  final int maxPermissions;
}

/// One exact installable package version declared by a custom index.
final class PluginMarketIndexEntry {
  const PluginMarketIndexEntry({
    required this.bundleId,
    required this.name,
    required this.version,
    required this.sourceUri,
    required this.sha256Hex,
    required this.platforms,
    required this.permissions,
    this.description,
    this.publisher,
    this.hostVersionConstraintRaw,
    this.signatureEnvelope,
  });

  final String bundleId;
  final String name;
  final String? description;
  final String? publisher;
  final String version;
  final Uri sourceUri;
  final String sha256Hex;
  final Set<String> platforms;

  /// Display metadata only; installation recalculates permissions from the package.
  final Set<String> permissions;
  final String? hostVersionConstraintRaw;

  /// Optional detached envelope supplied as untrusted verifier input. The
  /// signature verifier, not this index, authenticates the trusted key.
  final Map<String, Object?>? signatureEnvelope;
}

/// The actionable state of one exact market version.
enum PluginMarketIndexStatus {
  available,
  installed,
  updateAvailable,
  installedNewer,
  incompatible,
  unsupportedPlatform,
}

/// One market entry projected against the current host and installed state.
final class PluginMarketIndexListing {
  const PluginMarketIndexListing({
    required this.entry,
    required this.status,
    required this.installed,
    required this.compatibility,
    required this.diagnostics,
  });

  final PluginMarketIndexEntry entry;
  final PluginMarketIndexStatus status;
  final InstalledPluginBundle? installed;
  final PluginCompatibility compatibility;
  final List<String> diagnostics;

  /// Only a new install or a SemVer update can be offered; no silent downgrade.
  bool get canInstall =>
      (status == PluginMarketIndexStatus.available ||
          status == PluginMarketIndexStatus.updateAvailable) &&
      compatibility.allowed;
}

/// A locally filtered and paginated market result.
final class PluginMarketIndexPage {
  const PluginMarketIndexPage({
    required this.ok,
    required this.entries,
    this.total = 0,
    this.offset = 0,
    this.nextOffset,
    this.fetchedPages = 0,
    this.usedCache = false,
    this.issue,
  });

  final bool ok;
  final List<PluginMarketIndexListing> entries;
  final int total;
  final int offset;
  final int? nextOffset;
  final int fetchedPages;
  final bool usedCache;
  final PluginMarketIndexIssue? issue;
}

/// Reads a configured custom index only after remote access is explicitly enabled.
final class PluginMarketIndex {
  PluginMarketIndex({
    required Uri uri,
    required PluginHttpTransport transport,
    this.remoteEnabled = false,
    required String platform,
    String runtimeVersion = jingyuPluginRuntimeVersion,
    Map<String, List<String>> compatibilityExemptions =
        const <String, List<String>>{},
    PluginMarketIndexLimits limits = const PluginMarketIndexLimits(),
  }) : _uri = uri,
       _transport = transport,
       _platform = platform,
       _runtimeVersion = runtimeVersion,
       _compatibilityExemptions =
           Map<String, List<String>>.unmodifiable(<String, List<String>>{
             for (final entry in compatibilityExemptions.entries)
               entry.key: List<String>.unmodifiable(entry.value),
           }),
       _limits = limits {
    _validateLimits(limits);
  }

  final Uri _uri;
  final PluginHttpTransport _transport;
  final String _platform;
  final String _runtimeVersion;
  final Map<String, List<String>> _compatibilityExemptions;
  final PluginMarketIndexLimits _limits;

  /// Remote reads are opt-in; there is no implicit network access.
  final bool remoteEnabled;

  List<PluginMarketIndexEntry>? _snapshot;
  int _fetchedPages = 0;
  int _loadGeneration = 0;

  /// Searches the local snapshot, fetching it only when remote access is enabled.
  ///
  /// Remote pagination is always completed and validated before a snapshot is
  /// published. Query text, offsets and limits are applied locally and are never
  /// sent to the index server.
  Future<PluginMarketIndexPage> search({
    String query = '',
    int offset = 0,
    int limit = 50,
    List<InstalledPluginBundle> installed = const <InstalledPluginBundle>[],
    bool refresh = false,
    PluginOperationCancellation? cancellation,
  }) async {
    if (offset < 0 || limit < 1 || limit > 100) {
      return _failurePage(
        PluginMarketIndexIssueCode.invalidQuery,
        'offset 必须非负，limit 必须在 1..100 之间',
      );
    }
    if (!remoteEnabled) {
      return _failurePage(
        PluginMarketIndexIssueCode.remoteDisabled,
        '远程市场索引未显式启用',
      );
    }
    if (_isCancelled(cancellation)) {
      return _cancelledPage(_uri);
    }
    final installedById = _validateInstalled(installed);
    if (installedById == null) {
      return _failurePage(
        PluginMarketIndexIssueCode.invalidInstalledState,
        '已安装快照包含重复 bundleId 或非法 SemVer，无法计算市场状态',
      );
    }

    final usedCache = _snapshot != null && !refresh;
    var snapshot = _snapshot;
    var fetchedPages = _fetchedPages;
    if (!usedCache) {
      // A refresh is all-or-nothing: stale and partial data are both hidden on
      // every failure, including a malformed later page. Only the latest load
      // may publish a shared cache when asynchronous refreshes overlap.
      final generation = ++_loadGeneration;
      _snapshot = null;
      _fetchedPages = 0;
      try {
        final loaded = await _load(cancellation);
        _checkCancellation(cancellation, _uri);
        final loadedSnapshot = List<PluginMarketIndexEntry>.unmodifiable(
          loaded.entries,
        );
        snapshot = loadedSnapshot;
        fetchedPages = loaded.pageCount;
        if (generation == _loadGeneration) {
          _snapshot = loadedSnapshot;
          _fetchedPages = loaded.pageCount;
        }
      } on _MarketIndexFailure catch (failure) {
        return _pageFailure(failure.issue);
      }
    } else {
      if (_isCancelled(cancellation)) return _cancelledPage(_uri);
    }

    final normalizedQuery = query.trim().toLowerCase();
    final currentSnapshot = snapshot!;
    final matches = <PluginMarketIndexEntry>[
      for (final entry in currentSnapshot)
        if (normalizedQuery.isEmpty || _matches(entry, normalizedQuery)) entry,
    ];
    final end = offset + limit < matches.length
        ? offset + limit
        : matches.length;
    final selected = offset >= matches.length
        ? const <PluginMarketIndexEntry>[]
        : matches.sublist(offset, end);
    final rows = List<PluginMarketIndexListing>.unmodifiable(
      selected.map(
        (entry) => _project(entry, installedById[entry.bundleId.toLowerCase()]),
      ),
    );
    return PluginMarketIndexPage(
      ok: true,
      entries: rows,
      total: matches.length,
      offset: offset,
      nextOffset: end < matches.length ? end : null,
      fetchedPages: fetchedPages,
      usedCache: usedCache,
    );
  }

  Map<String, InstalledPluginBundle>? _validateInstalled(
    List<InstalledPluginBundle> installed,
  ) {
    final byId = <String, InstalledPluginBundle>{};
    for (final bundle in installed) {
      final key = bundle.bundleId.toLowerCase();
      if (byId.containsKey(key)) return null;
      try {
        Version.parse(bundle.version);
      } on FormatException {
        return null;
      }
      byId[key] = bundle;
    }
    return byId;
  }

  PluginMarketIndexListing _project(
    PluginMarketIndexEntry entry,
    InstalledPluginBundle? installed,
  ) {
    final compatibility = evaluatePluginCompatibilityValues(
      bundleId: entry.bundleId,
      version: entry.version,
      runtimeVersion: _runtimeVersion,
      requirement: entry.hostVersionConstraintRaw,
      exemptions: _compatibilityExemptions,
    );
    final platformSupported = entry.platforms.contains(_platform);
    final diagnostics = <String>[compatibility.message];
    if (!platformSupported) {
      diagnostics.add(
        '当前平台 $_platform 不受支持；声明平台：${entry.platforms.join(', ')}',
      );
    }

    var status = PluginMarketIndexStatus.available;
    var comparison = 0;
    if (installed != null) {
      comparison = Version.parse(
        entry.version,
      ).compareTo(Version.parse(installed.version));
      if (comparison > 0) {
        diagnostics.add('已安装版本 ${installed.version}；索引版本 ${entry.version} 可更新');
      } else if (comparison < 0) {
        diagnostics.add(
          '已安装版本 ${installed.version} 高于索引版本 ${entry.version}；不会降级',
        );
      } else {
        diagnostics.add('已安装相同版本 ${installed.version}');
        if (installed.sha256Hex != entry.sha256Hex) {
          diagnostics.add('同版本已安装包与索引声明的 sha256 不同，请核验来源；不会自动更新');
        }
      }
    } else {
      diagnostics.add('当前未安装');
    }

    if (!platformSupported) {
      status = PluginMarketIndexStatus.unsupportedPlatform;
    } else if (!compatibility.allowed) {
      status = PluginMarketIndexStatus.incompatible;
    } else if (installed == null) {
      status = PluginMarketIndexStatus.available;
    } else if (comparison > 0) {
      status = PluginMarketIndexStatus.updateAvailable;
    } else if (comparison < 0) {
      status = PluginMarketIndexStatus.installedNewer;
    } else {
      status = PluginMarketIndexStatus.installed;
    }

    return PluginMarketIndexListing(
      entry: entry,
      status: status,
      installed: installed,
      compatibility: compatibility,
      diagnostics: List<String>.unmodifiable(diagnostics),
    );
  }

  Future<_LoadedIndex> _load(PluginOperationCancellation? cancellation) async {
    _validateHttpUri(_uri, r'$index', isIndex: true);
    final entries = <PluginMarketIndexEntry>[];
    final seenBundleIds = <String>{};
    final visited = <String>{};
    Uri? current = _uri;
    var pageCount = 0;
    var totalBytes = 0;

    while (current != null) {
      final pageUri = current;
      if (pageCount >= _limits.maxPages) {
        _throwIssue(
          PluginMarketIndexIssueCode.pageLimitExceeded,
          '索引分页超过 ${_limits.maxPages} 页上限',
          uri: pageUri,
        );
      }
      if (!visited.add(pageUri.toString())) {
        _throwIssue(
          PluginMarketIndexIssueCode.invalidIndex,
          '索引 next 分页存在循环：$pageUri',
          uri: pageUri,
          path: r'$.next',
        );
      }
      _checkCancellation(cancellation, pageUri);

      final PluginHttpResponse response;
      try {
        response = await _transport.get(
          pageUri,
          maxBytes: _limits.maxPageBytes,
          cancellation: cancellation,
        );
      } on Object catch (error) {
        if (_isCancelled(cancellation)) {
          _throwCancelled(pageUri);
        }
        _throwIssue(
          PluginMarketIndexIssueCode.transportFailure,
          '读取市场索引失败（${error.runtimeType}）',
          uri: pageUri,
        );
      }
      _checkCancellation(cancellation, pageUri);
      pageCount++;

      if (response.statusCode != 200) {
        _throwIssue(
          PluginMarketIndexIssueCode.httpFailure,
          '市场索引返回 HTTP ${response.statusCode}',
          uri: pageUri,
        );
      }
      if (response.bytes.length > _limits.maxPageBytes) {
        _throwIssue(
          PluginMarketIndexIssueCode.responseTooLarge,
          '索引页超过 ${_limits.maxPageBytes} 字节上限',
          uri: pageUri,
        );
      }
      totalBytes += response.bytes.length;
      if (totalBytes > _limits.maxTotalBytes) {
        _throwIssue(
          PluginMarketIndexIssueCode.responseTooLarge,
          '索引总大小超过 ${_limits.maxTotalBytes} 字节上限',
          uri: pageUri,
        );
      }

      final document = _decodeDocument(response.bytes, pageUri);
      final page = _parsePage(document, pageUri);
      if (entries.length + page.entries.length > _limits.maxEntries) {
        _throwIssue(
          PluginMarketIndexIssueCode.entryLimitExceeded,
          '索引条目超过 ${_limits.maxEntries} 条上限',
          uri: pageUri,
          path: r'$.entries',
        );
      }
      for (final entry in page.entries) {
        if (!seenBundleIds.add(entry.bundleId.toLowerCase())) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            '索引 bundleId 重复（不区分大小写）：${entry.bundleId}',
            uri: pageUri,
            path: r'$.entries',
          );
        }
        entries.add(entry);
      }

      final next = page.next;
      if (next == null) {
        current = null;
      } else {
        final nextUri = _resolveHttpUri(
          next,
          pageUri,
          r'$.next',
          isIndex: true,
        );
        if (!_sameOrigin(_uri, nextUri)) {
          _throwIssue(
            PluginMarketIndexIssueCode.crossOriginNext,
            '索引 next 必须与原索引同源：$nextUri',
            uri: nextUri,
            path: r'$.next',
          );
        }
        current = nextUri;
      }
    }
    return _LoadedIndex(entries, pageCount);
  }

  Object? _decodeDocument(Uint8List bytes, Uri uri) {
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException catch (error) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '索引不是严格 UTF-8：${error.message}',
        uri: uri,
        path: r'$',
      );
    }
    _checkJsonDepthBeforeDecode(text, uri);
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (error) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '索引不是合法 JSON：${error.message}',
        uri: uri,
        path: r'$',
      );
    }
    _validateDecodedJson(decoded, 0, r'$', uri);
    return decoded;
  }

  void _checkJsonDepthBeforeDecode(String text, Uri uri) {
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (final codeUnit in text.codeUnits) {
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (codeUnit == 0x5c) {
          escaped = true;
        } else if (codeUnit == 0x22) {
          inString = false;
        }
        continue;
      }
      if (codeUnit == 0x22) {
        inString = true;
      } else if (codeUnit == 0x7b || codeUnit == 0x5b) {
        depth++;
        if (depth > _limits.maxJsonDepth) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            '索引 JSON 深度超过 ${_limits.maxJsonDepth} 上限',
            uri: uri,
            path: r'$',
          );
        }
      } else if (codeUnit == 0x7d || codeUnit == 0x5d) {
        depth--;
      }
    }
  }

  void _validateDecodedJson(Object? value, int depth, String path, Uri uri) {
    if (depth > _limits.maxJsonDepth) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '索引 JSON 深度超过 ${_limits.maxJsonDepth} 上限',
        uri: uri,
        path: path,
      );
    }
    if (value is String) {
      if (value.length > _limits.maxStringLength) {
        _throwIssue(
          PluginMarketIndexIssueCode.invalidIndex,
          '索引字符串超过 ${_limits.maxStringLength} 字符上限',
          uri: uri,
          path: path,
        );
      }
      return;
    }
    if (value is List<Object?>) {
      for (var index = 0; index < value.length; index++) {
        _validateDecodedJson(value[index], depth + 1, '$path[$index]', uri);
      }
      return;
    }
    if (value is Map<Object?, Object?>) {
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            'JSON 对象键必须是字符串',
            uri: uri,
            path: path,
          );
        }
        if (key.length > _limits.maxStringLength) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            '索引字符串超过 ${_limits.maxStringLength} 字符上限',
            uri: uri,
            path: path,
          );
        }
        _validateDecodedJson(entry.value, depth + 1, '$path.$key', uri);
      }
    }
  }

  _ParsedPage _parsePage(Object? document, Uri uri) {
    final json = _object(document, r'$', uri);
    _rejectUnknown(
      json,
      const <String>{'schemaVersion', 'entries', 'next'},
      r'$',
      uri,
    );
    final schemaVersion = json['schemaVersion'];
    if (schemaVersion is! int || schemaVersion != 1) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'schemaVersion 必须为 1',
        uri: uri,
        path: r'$.schemaVersion',
      );
    }
    final rawEntries = json['entries'];
    if (rawEntries is! List<Object?>) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'entries 必须是数组',
        uri: uri,
        path: r'$.entries',
      );
    }
    final entries = <PluginMarketIndexEntry>[
      for (var index = 0; index < rawEntries.length; index++)
        _parseEntry(rawEntries[index], index, uri),
    ];
    final rawNext = json['next'];
    if (rawNext != null && (rawNext is! String || rawNext.isEmpty)) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'next 必须是非空字符串或 null',
        uri: uri,
        path: r'$.next',
      );
    }
    return _ParsedPage(entries, rawNext as String?);
  }

  PluginMarketIndexEntry _parseEntry(Object? raw, int index, Uri pageUri) {
    final basePath =
        r'$.entries['
        '$index'
        ']';
    final json = _object(raw, basePath, pageUri);
    _rejectUnknown(
      json,
      const <String>{
        'bundleId',
        'name',
        'description',
        'publisher',
        'version',
        'source',
        'sha256',
        'platforms',
        'permissions',
        'engines',
        'signature',
      },
      basePath,
      pageUri,
    );
    final bundleId = _requiredString(json, 'bundleId', basePath, pageUri);
    if (!_bundleIdPattern.hasMatch(bundleId)) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'bundleId 非法：$bundleId',
        uri: pageUri,
        path: '$basePath.bundleId',
      );
    }
    final name = _requiredString(json, 'name', basePath, pageUri);
    final description = _optionalString(json, 'description', basePath, pageUri);
    final publisher = _optionalString(json, 'publisher', basePath, pageUri);
    final rawVersion = _requiredString(json, 'version', basePath, pageUri);
    final String version;
    try {
      version = Version.parse(rawVersion).toString();
    } on FormatException catch (error) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'version 不是合法 SemVer：${error.message}',
        uri: pageUri,
        path: '$basePath.version',
      );
    }
    final source = _requiredString(json, 'source', basePath, pageUri);
    final sourceUri = _resolveHttpUri(
      source,
      pageUri,
      '$basePath.source',
      isIndex: false,
    );
    final sha256 = _requiredString(json, 'sha256', basePath, pageUri);
    if (!_sha256Pattern.hasMatch(sha256)) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'sha256 必须是 64 位小写十六进制',
        uri: pageUri,
        path: '$basePath.sha256',
      );
    }
    final platforms = _stringSet(
      json['platforms'],
      '$basePath.platforms',
      pageUri,
      maximum: _limits.maxPlatforms,
      allowed: const <String>{'android', 'windows'},
      required: true,
    );
    final permissions = _stringSet(
      json['permissions'] ?? const <Object?>[],
      '$basePath.permissions',
      pageUri,
      maximum: _limits.maxPermissions,
      required: false,
    );

    String? hostRequirement;
    final rawEngines = json['engines'];
    if (rawEngines != null) {
      final engines = _object(rawEngines, '$basePath.engines', pageUri);
      _rejectUnknown(
        engines,
        const <String>{'jingyu'},
        '$basePath.engines',
        pageUri,
      );
      final rawRequirement = engines['jingyu'];
      if (rawRequirement != null) {
        if (rawRequirement is! String || rawRequirement.trim().isEmpty) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            'engines.jingyu 必须是非空 SemVer 区间',
            uri: pageUri,
            path: '$basePath.engines.jingyu',
          );
        }
        try {
          VersionConstraint.parse(rawRequirement);
        } on FormatException catch (error) {
          _throwIssue(
            PluginMarketIndexIssueCode.invalidIndex,
            'engines.jingyu 区间非法：${error.message}',
            uri: pageUri,
            path: '$basePath.engines.jingyu',
          );
        }
        hostRequirement = rawRequirement;
      }
    }

    return PluginMarketIndexEntry(
      bundleId: bundleId,
      name: name,
      description: description,
      publisher: publisher,
      version: version,
      sourceUri: sourceUri,
      sha256Hex: sha256,
      platforms: platforms,
      permissions: permissions,
      hostVersionConstraintRaw: hostRequirement,
      signatureEnvelope: json['signature'] == null
          ? null
          : Map<String, Object?>.unmodifiable(
              _object(json['signature'], '$basePath.signature', pageUri),
            ),
    );
  }

  Map<String, Object?> _object(Object? raw, String path, Uri uri) {
    if (raw is! Map<Object?, Object?>) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '$path 必须是 JSON 对象',
        uri: uri,
        path: path,
      );
    }
    final result = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) {
        _throwIssue(
          PluginMarketIndexIssueCode.invalidIndex,
          '$path 的键必须是字符串',
          uri: uri,
          path: path,
        );
      }
      result[key] = entry.value;
    }
    return result;
  }

  void _rejectUnknown(
    Map<String, Object?> json,
    Set<String> allowed,
    String path,
    Uri uri,
  ) {
    for (final key in json.keys) {
      if (!allowed.contains(key)) {
        _throwIssue(
          PluginMarketIndexIssueCode.invalidIndex,
          '$path 存在未知字段：$key',
          uri: uri,
          path: '$path.$key',
        );
      }
    }
  }

  String _requiredString(
    Map<String, Object?> json,
    String key,
    String basePath,
    Uri uri,
  ) {
    final value = json[key];
    if (value is! String || value.isEmpty) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '$key 必须是非空字符串',
        uri: uri,
        path: '$basePath.$key',
      );
    }
    return value;
  }

  String? _optionalString(
    Map<String, Object?> json,
    String key,
    String basePath,
    Uri uri,
  ) {
    final value = json[key];
    if (value == null) return null;
    if (value is! String || value.isEmpty) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '$key 必须是非空字符串或 null',
        uri: uri,
        path: '$basePath.$key',
      );
    }
    return value;
  }

  Set<String> _stringSet(
    Object? raw,
    String path,
    Uri uri, {
    required int maximum,
    Set<String>? allowed,
    required bool required,
  }) {
    if (raw is! List<Object?> || raw.length > maximum) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '$path 必须是最多 $maximum 项的字符串数组',
        uri: uri,
        path: path,
      );
    }
    if (required && raw.isEmpty) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '$path 不能为空',
        uri: uri,
        path: path,
      );
    }
    final values = <String>{};
    for (final value in raw) {
      if (value is! String ||
          value.isEmpty ||
          (allowed != null && !allowed.contains(value))) {
        _throwIssue(
          PluginMarketIndexIssueCode.invalidIndex,
          '$path 包含非法字符串：$value',
          uri: uri,
          path: path,
        );
      }
      values.add(value);
    }
    return Set<String>.unmodifiable(values);
  }

  Uri _resolveHttpUri(
    String raw,
    Uri base,
    String path, {
    required bool isIndex,
  }) {
    final Uri uri;
    try {
      uri = base.resolve(raw);
    } on FormatException catch (error) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        'URI 非法：${error.message}',
        uri: base,
        path: path,
      );
    }
    _validateHttpUri(uri, path, isIndex: isIndex);
    return uri;
  }

  void _validateHttpUri(Uri uri, String path, {required bool isIndex}) {
    final scheme = uri.scheme.toLowerCase();
    if (!uri.isAbsolute ||
        (scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (!isIndex && uri.hasQuery)) {
      _throwIssue(
        PluginMarketIndexIssueCode.invalidIndex,
        '${isIndex ? '索引' : '安装来源'} URI 必须是无凭据、无 fragment 的 http(s) URI${isIndex ? '' : '，且不得包含 query'}',
        uri: uri,
        path: path,
      );
    }
  }

  bool _matches(PluginMarketIndexEntry entry, String query) {
    return entry.bundleId.toLowerCase().contains(query) ||
        entry.name.toLowerCase().contains(query) ||
        (entry.description?.toLowerCase().contains(query) ?? false) ||
        (entry.publisher?.toLowerCase().contains(query) ?? false);
  }

  void _checkCancellation(PluginOperationCancellation? cancellation, Uri uri) {
    if (_isCancelled(cancellation)) _throwCancelled(uri);
  }

  void _throwCancelled(Uri uri) {
    _throwIssue(PluginMarketIndexIssueCode.cancelled, '市场索引操作已取消', uri: uri);
  }

  bool _isCancelled(PluginOperationCancellation? cancellation) =>
      cancellation?.isCancelled ?? false;
}

final class _LoadedIndex {
  const _LoadedIndex(this.entries, this.pageCount);

  final List<PluginMarketIndexEntry> entries;
  final int pageCount;
}

final class _ParsedPage {
  const _ParsedPage(this.entries, this.next);

  final List<PluginMarketIndexEntry> entries;
  final String? next;
}

final class _MarketIndexFailure implements Exception {
  const _MarketIndexFailure(this.issue);

  final PluginMarketIndexIssue issue;
}

Never _throwIssue(
  PluginMarketIndexIssueCode code,
  String message, {
  Uri? uri,
  String? path,
}) {
  throw _MarketIndexFailure(
    PluginMarketIndexIssue(code, message, uri: uri, path: path),
  );
}

PluginMarketIndexPage _failurePage(
  PluginMarketIndexIssueCode code,
  String message,
) {
  return _pageFailure(PluginMarketIndexIssue(code, message));
}

PluginMarketIndexPage _pageFailure(PluginMarketIndexIssue issue) {
  return PluginMarketIndexPage(
    ok: false,
    entries: const <PluginMarketIndexListing>[],
    issue: issue,
  );
}

PluginMarketIndexPage _cancelledPage(Uri uri) {
  return _pageFailure(
    PluginMarketIndexIssue(
      PluginMarketIndexIssueCode.cancelled,
      '市场索引操作已取消',
      uri: uri,
    ),
  );
}

void _validateLimits(PluginMarketIndexLimits limits) {
  final values = <String, int>{
    'maxPageBytes': limits.maxPageBytes,
    'maxTotalBytes': limits.maxTotalBytes,
    'maxPages': limits.maxPages,
    'maxEntries': limits.maxEntries,
    'maxJsonDepth': limits.maxJsonDepth,
    'maxStringLength': limits.maxStringLength,
    'maxPlatforms': limits.maxPlatforms,
    'maxPermissions': limits.maxPermissions,
  };
  for (final entry in values.entries) {
    if (entry.value <= 0) {
      throw ArgumentError.value(
        entry.value,
        entry.key,
        'Market index limits must be positive',
      );
    }
  }
}

bool _sameOrigin(Uri left, Uri right) {
  return left.scheme.toLowerCase() == right.scheme.toLowerCase() &&
      left.host.toLowerCase() == right.host.toLowerCase() &&
      left.port == right.port;
}

final RegExp _bundleIdPattern = RegExp(
  r'^[a-z][a-z0-9]*(\.[a-z][a-z0-9_-]*)+$',
);
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
