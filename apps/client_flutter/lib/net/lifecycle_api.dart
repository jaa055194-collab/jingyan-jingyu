import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// One persisted quota-threshold event returned by the host (R3/A4).
class LifecycleQuotaAlert {
  const LifecycleQuotaAlert._({
    required this.id,
    required this.threshold,
    required this.usedBytes,
    required this.reservedBytes,
    required this.quotaBytes,
    required this.createdAt,
  });

  final int id;

  /// `warning_80` (80% reached) or `full_100` (100% reached).
  final String threshold;
  final int usedBytes;
  final int reservedBytes;
  final int quotaBytes;
  final String createdAt;

  factory LifecycleQuotaAlert.fromJson(Map<String, Object?> json) {
    const keys = {
      'id',
      'threshold',
      'usedBytes',
      'reservedBytes',
      'quotaBytes',
      'createdAt',
    };
    if (!json.keys.every(keys.contains) || json.length != keys.length) {
      throw const FormatException('Lifecycle quota alert invalid');
    }
    final id = json['id'];
    final threshold = json['threshold'];
    final used = json['usedBytes'];
    final reserved = json['reservedBytes'];
    final quota = json['quotaBytes'];
    final createdAt = json['createdAt'];
    if (id is! int ||
        id < 0 ||
        (threshold != 'warning_80' && threshold != 'full_100') ||
        used is! int ||
        used < 0 ||
        reserved is! int ||
        reserved < 0 ||
        quota is! int ||
        quota <= 0 ||
        createdAt is! String ||
        createdAt.isEmpty) {
      throw const FormatException('Lifecycle quota alert invalid');
    }
    return LifecycleQuotaAlert._(
      id: id,
      threshold: threshold as String,
      usedBytes: used,
      reservedBytes: reserved,
      quotaBytes: quota,
      createdAt: createdAt,
    );
  }
}

/// Current-account quota/disk metadata from the merged host lifecycle route.
///
/// Bytes are raw counts, not a permission or an upload admission decision.
/// Accepts both the original four-field host response (legacy host) and the
/// R3/A4 extension with `reservedBytes`, `quotaWarning`, `diskWarning` and
/// persisted threshold `alerts`.
class LifecycleQuotaStatus {
  const LifecycleQuotaStatus._({
    required this.usedBytes,
    required this.quotaBytes,
    required this.reservedBytes,
    required this.diskFreeBytes,
    required this.diskTotalBytes,
    required this.quotaWarning,
    required this.diskWarning,
    required this.alerts,
  });

  final int usedBytes;
  final int quotaBytes;

  /// In-flight upload reservations counted toward the 80%/100% gates.
  final int reservedBytes;
  final int diskFreeBytes;
  final int diskTotalBytes;
  final bool quotaWarning;
  final bool diskWarning;
  final List<LifecycleQuotaAlert> alerts;

  static bool _warning(int effective, int quota) =>
      effective >= quota ~/ 5 * 4 + (quota % 5 * 4 + 4) ~/ 5;

  static bool _diskLow(int free, int total) =>
      free < total ~/ 10 || (total % 10 != 0 && free == total ~/ 10);

  factory LifecycleQuotaStatus.fromJson(Map<String, Object?> json) {
    const base = {'usedBytes', 'quotaBytes', 'diskFreeBytes', 'diskTotalBytes'};
    const extended = {
      'usedBytes',
      'quotaBytes',
      'reservedBytes',
      'diskFreeBytes',
      'diskTotalBytes',
      'quotaWarning',
      'diskWarning',
      'alerts',
    };
    final legacy = json.length == base.length && json.keys.every(base.contains);
    final full =
        json.length == extended.length && json.keys.every(extended.contains);
    final used = json['usedBytes'];
    final quota = json['quotaBytes'];
    final free = json['diskFreeBytes'];
    final total = json['diskTotalBytes'];
    if ((!legacy && !full) ||
        used is! int ||
        used < 0 ||
        quota is! int ||
        quota <= 0 ||
        free is! int ||
        free < 0 ||
        total is! int ||
        total <= 0 ||
        free > total) {
      throw const FormatException('Lifecycle quota response invalid');
    }
    if (legacy) {
      return LifecycleQuotaStatus._(
        usedBytes: used,
        quotaBytes: quota,
        reservedBytes: 0,
        diskFreeBytes: free,
        diskTotalBytes: total,
        quotaWarning: _warning(used, quota),
        diskWarning: _diskLow(free, total),
        alerts: const [],
      );
    }
    final reserved = json['reservedBytes'];
    final quotaWarning = json['quotaWarning'];
    final diskWarning = json['diskWarning'];
    final rawAlerts = json['alerts'];
    if (reserved is! int ||
        reserved < 0 ||
        quotaWarning is! bool ||
        diskWarning is! bool ||
        rawAlerts is! List ||
        rawAlerts.length > 20) {
      throw const FormatException('Lifecycle quota response invalid');
    }
    final alerts = <LifecycleQuotaAlert>[];
    for (final raw in rawAlerts) {
      if (raw is! Map) {
        throw const FormatException('Lifecycle quota response invalid');
      }
      alerts.add(
        LifecycleQuotaAlert.fromJson(
          raw.map((key, value) => MapEntry(key.toString(), value)),
        ),
      );
    }
    return LifecycleQuotaStatus._(
      usedBytes: used,
      quotaBytes: quota,
      reservedBytes: reserved,
      diskFreeBytes: free,
      diskTotalBytes: total,
      quotaWarning: quotaWarning,
      diskWarning: diskWarning,
      alerts: List.unmodifiable(alerts),
    );
  }
}

/// One expiring/expired media object returned by the host (R3/A4-2).
class LifecycleExpiringItem {
  const LifecycleExpiringItem._({
    required this.attachmentId,
    required this.kind,
    required this.sizeBytes,
    required this.createdAt,
    required this.expiresAt,
    required this.daysLeft,
    required this.state,
    required this.reminded,
  });

  final String attachmentId;
  final String kind;
  final int sizeBytes;
  final String createdAt;
  final String expiresAt;
  final int daysLeft;

  /// `remind` (inside the 7-day reminder window) or `expired`.
  final String state;
  final bool reminded;

  factory LifecycleExpiringItem.fromJson(Map<String, Object?> json) {
    const keys = {
      'attachmentId',
      'kind',
      'sizeBytes',
      'createdAt',
      'expiresAt',
      'daysLeft',
      'state',
      'reminded',
    };
    final id = json['attachmentId'];
    final kind = json['kind'];
    final size = json['sizeBytes'];
    final createdAt = json['createdAt'];
    final expiresAt = json['expiresAt'];
    final daysLeft = json['daysLeft'];
    final state = json['state'];
    final reminded = json['reminded'];
    if (!json.keys.every(keys.contains) ||
        json.length != keys.length ||
        id is! String ||
        id.isEmpty ||
        (kind != 'video' && kind != 'voice') ||
        size is! int ||
        size < 0 ||
        createdAt is! String ||
        createdAt.isEmpty ||
        expiresAt is! String ||
        expiresAt.isEmpty ||
        daysLeft is! int ||
        (state != 'remind' && state != 'expired') ||
        reminded is! bool) {
      throw const FormatException('Lifecycle expiring item invalid');
    }
    return LifecycleExpiringItem._(
      attachmentId: id,
      kind: kind as String,
      sizeBytes: size,
      createdAt: createdAt,
      expiresAt: expiresAt,
      daysLeft: daysLeft,
      state: state as String,
      reminded: reminded,
    );
  }
}

/// Read-only retention cleanup preview from the host (M12 task-72 route).
///
/// Counts media the caller still holds that retention policy will remind about
/// or delete. This is **not** an execution and never deletes anything. R3/A4-2
/// hosts additionally return `items` (expiring/expired objects); older hosts
/// return only the four count fields.
class LifecycleCleanupPreview {
  const LifecycleCleanupPreview._({
    required this.dayKey,
    required this.remindSoon,
    required this.expiring,
    required this.totalHeld,
    required this.items,
  });

  final String dayKey;
  final Map<String, int> remindSoon;
  final Map<String, int> expiring;
  final Map<String, int> totalHeld;
  final List<LifecycleExpiringItem> items;

  static const Set<String> _kinds = {'video', 'voice'};

  static Map<String, int> _counts(Object? value) {
    if (value is! Map ||
        value.keys.any((key) => key is! String || !_kinds.contains(key))) {
      throw const FormatException();
    }
    final result = <String, int>{};
    for (final kind in _kinds) {
      final count = value[kind];
      if (count is! int || count < 0) throw const FormatException();
      result[kind] = count;
    }
    return result;
  }

  factory LifecycleCleanupPreview.fromJson(Map<String, Object?> json) {
    const base = {'dayKey', 'remindSoon', 'expiring', 'totalHeld'};
    const extended = {'dayKey', 'remindSoon', 'expiring', 'totalHeld', 'items'};
    final legacy = json.length == base.length && json.keys.every(base.contains);
    final full =
        json.length == extended.length && json.keys.every(extended.contains);
    final dayKey = json['dayKey'];
    try {
      if ((!legacy && !full) ||
          dayKey is! String ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(dayKey)) {
        throw const FormatException();
      }
      final items = <LifecycleExpiringItem>[];
      if (full) {
        final rawItems = json['items'];
        if (rawItems is! List || rawItems.length > 200) {
          throw const FormatException();
        }
        for (final raw in rawItems) {
          if (raw is! Map) throw const FormatException();
          items.add(
            LifecycleExpiringItem.fromJson(
              raw.map((key, value) => MapEntry(key.toString(), value)),
            ),
          );
        }
      }
      return LifecycleCleanupPreview._(
        dayKey: dayKey,
        remindSoon: _counts(json['remindSoon']),
        expiring: _counts(json['expiring']),
        totalHeld: _counts(json['totalHeld']),
        items: List.unmodifiable(items),
      );
    } on FormatException {
      throw const FormatException('Lifecycle cleanup preview invalid');
    }
  }
}

/// Read-only current-account departure object counts. Not a deletion receipt.
class LifecycleDepartureSurvey {
  LifecycleDepartureSurvey._({
    required Map<String, int> objectCounts,
    required this.momentsToAnonymize,
    required this.totalObjects,
  }) : objectCounts = Map.unmodifiable(objectCounts);

  final Map<String, int> objectCounts;
  final int momentsToAnonymize;
  final int totalObjects;

  factory LifecycleDepartureSurvey.fromJson(Map<String, Object?> json) {
    const keys = {'objectCounts', 'momentsToAnonymize', 'totalObjects'};
    final rawCounts = json['objectCounts'];
    final moments = json['momentsToAnonymize'];
    final total = json['totalObjects'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        rawCounts is! Map ||
        moments is! int ||
        moments < 0 ||
        total is! int ||
        total < 0) {
      throw const FormatException(
        'Lifecycle departure survey response invalid',
      );
    }
    final counts = <String, int>{};
    var sum = 0;
    for (final entry in rawCounts.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! int || value < 0) {
        throw const FormatException(
          'Lifecycle departure survey response invalid',
        );
      }
      counts[key] = value;
      sum += value;
    }
    if (sum != total) {
      throw const FormatException(
        'Lifecycle departure survey response invalid',
      );
    }
    return LifecycleDepartureSurvey._(
      objectCounts: counts,
      momentsToAnonymize: moments,
      totalObjects: total,
    );
  }
}

/// Typed export package metadata for the merged host lifecycle export route.
///
/// Only summary metadata is exposed by this class; file contents stay in the
/// bundle for explicit import and are never rendered by the UI.
class LifecycleExportBundle {
  LifecycleExportBundle._({
    required this.ownerAccountId,
    required Map<String, String> files,
    required Map<String, Object?> manifest,
    required this.sha256sums,
  }) : files = Map.unmodifiable(files),
       manifest = Map.unmodifiable(manifest);

  final String ownerAccountId;
  final Map<String, String> files;
  final Map<String, Object?> manifest;
  final String sha256sums;

  /// Maximum serialized envelope accepted by the local save bridge.
  static const int maxFileBytes = 4 * 1024 * 1024;

  int get fileCount => files.length;

  /// The exact version-1 package envelope, for an explicit local save only.
  /// Callers must not render the returned content.
  String exportFileContents() {
    final content = jsonEncode({
      'ownerAccountId': ownerAccountId,
      'files': files,
      'manifest': manifest,
      'sha256sums': sha256sums,
    });
    if (utf8.encode(content).length > maxFileBytes) {
      throw const FormatException('导出文件超出本地保存上限');
    }
    // Refuse to hand out a package this client could not read back.
    LifecycleExportBundle.fromJson(
      (jsonDecode(content) as Map).cast<String, Object?>(),
    );
    return content;
  }

  bool get hasChecksums => sha256sums.isNotEmpty;
  Map<String, Object?> get counts {
    final value = manifest['counts'];
    return value is Map ? value.cast<String, Object?>() : const {};
  }

  factory LifecycleExportBundle.fromJson(Map<String, Object?> json) {
    const keys = {'ownerAccountId', 'files', 'manifest', 'sha256sums'};
    final owner = json['ownerAccountId'];
    final rawFiles = json['files'];
    final rawManifest = json['manifest'];
    final sums = json['sha256sums'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        owner is! String ||
        owner.isEmpty ||
        rawFiles is! Map ||
        rawManifest is! Map ||
        sums is! String ||
        sums.isEmpty ||
        rawManifest['formatVersion'] != 1 ||
        rawManifest['counts'] is! Map) {
      throw const FormatException('Lifecycle export response invalid');
    }
    final files = <String, String>{};
    for (final entry in rawFiles.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! String) {
        throw const FormatException('Lifecycle export response invalid');
      }
      files[key] = value;
    }
    return LifecycleExportBundle._(
      ownerAccountId: owner,
      files: files,
      manifest: rawManifest.cast<String, Object?>(),
      sha256sums: sums,
    );
  }
}

final RegExp _exportSha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// A package-relative path that can never escape the package directory or
/// become a zip-slip entry. Only metadata is validated; bytes are separate.
bool _isSafeExportPackagePath(String path) {
  if (path.isEmpty ||
      path.length > 1024 ||
      path.startsWith('/') ||
      path.contains('\\')) {
    return false;
  }
  if (path.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) return false;
  final parts = path.split('/');
  return parts.every((part) => part.isNotEmpty && part != '.' && part != '..');
}

/// A VRM model asset the host could not read while building the package.
///
/// These entries are counted in the manifest only; no model bytes are carried
/// for them. The recovery semantics are "fall back to the default avatar".
class LifecycleExportMissingModel {
  const LifecycleExportMissingModel({
    required this.assetId,
    this.displayName,
    this.domain = '',
    this.reason = '',
  });

  final String assetId;
  final String? displayName;
  final String domain;
  final String reason;

  /// A display label that is not the account's raw model bytes or path.
  String get label {
    final name = displayName?.trim() ?? '';
    return name.isEmpty ? assetId : name;
  }

  factory LifecycleExportMissingModel.fromJson(Map<String, Object?> json) {
    final assetId = json['assetId'];
    final displayName = json['displayName'];
    final domain = json['domain'];
    final reason = json['reason'];
    if (assetId is! String ||
        assetId.isEmpty ||
        assetId.length > 256 ||
        (displayName != null &&
            (displayName is! String || displayName.length > 256)) ||
        (domain != null && (domain is! String || domain.length > 128)) ||
        (reason != null && (reason is! String || reason.length > 256))) {
      throw const FormatException('Lifecycle export missing model invalid');
    }
    return LifecycleExportMissingModel(
      assetId: assetId,
      displayName: displayName as String?,
      domain: domain as String? ?? '',
      reason: reason as String? ?? '',
    );
  }
}

/// One export domain row in the v2 preflight: capability boundary, state and
/// counts. The UI renders only these summary fields, never data content.
class LifecycleExportDomain {
  const LifecycleExportDomain._({
    required this.id,
    required this.version,
    required this.exportSupported,
    required this.importSupported,
    required this.summary,
    required this.boundary,
    required this.state,
    required this.counts,
    required this.reason,
    required this.missing,
  });

  final String id;
  final int version;
  final bool exportSupported;
  final bool importSupported;
  final String summary;
  final String? boundary;

  /// One of `included`, `empty`, `excluded` or `unsupported`.
  final String state;
  final Map<String, int> counts;
  final String? reason;
  final List<LifecycleExportMissingModel> missing;

  factory LifecycleExportDomain.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Lifecycle export domain invalid');
    }
    final json = raw.cast<String, Object?>();
    final id = json['id'];
    final version = json['version'];
    final exportSupported = json['exportSupported'];
    final importSupported = json['importSupported'];
    final summary = json['summary'];
    final state = json['state'];
    final boundary = json['boundary'];
    final reason = json['reason'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        version is! int ||
        version < 1 ||
        exportSupported is! bool ||
        importSupported is! bool ||
        summary is! String ||
        (boundary != null && boundary is! String) ||
        (reason != null && reason is! String) ||
        state is! String ||
        !const {
          'included',
          'empty',
          'excluded',
          'unsupported',
        }.contains(state)) {
      throw const FormatException('Lifecycle export domain invalid');
    }
    final rawCounts = json['counts'];
    final counts = <String, int>{};
    if (rawCounts != null) {
      if (rawCounts is! Map || rawCounts.length > 64) {
        throw const FormatException('Lifecycle export domain invalid');
      }
      for (final entry in rawCounts.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String ||
            key.isEmpty ||
            key.length > 128 ||
            value is! int ||
            value < 0) {
          throw const FormatException('Lifecycle export domain invalid');
        }
        counts[key] = value;
      }
    }
    final rawMissing = json['missing'];
    final missing = <LifecycleExportMissingModel>[];
    if (rawMissing != null) {
      if (rawMissing is! List || rawMissing.length > 1000) {
        throw const FormatException('Lifecycle export domain invalid');
      }
      for (final item in rawMissing) {
        if (item is! Map) {
          throw const FormatException('Lifecycle export domain invalid');
        }
        missing.add(
          LifecycleExportMissingModel.fromJson(item.cast<String, Object?>()),
        );
      }
    }
    return LifecycleExportDomain._(
      id: id,
      version: version,
      exportSupported: exportSupported,
      importSupported: importSupported,
      summary: summary,
      boundary: boundary as String?,
      state: state,
      counts: Map.unmodifiable(counts),
      reason: reason as String?,
      missing: List.unmodifiable(missing),
    );
  }
}

/// An unsupported domain reported by the v2 preflight, with its fixed boundary
/// text. The text is capability documentation, never user data.
class LifecycleExportUnsupportedDomain {
  const LifecycleExportUnsupportedDomain._({
    required this.id,
    required this.reason,
  });

  final String id;
  final String reason;

  factory LifecycleExportUnsupportedDomain.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException(
        'Lifecycle export unsupported domain invalid',
      );
    }
    final json = raw.cast<String, Object?>();
    final id = json['id'];
    final reason = json['reason'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        reason is! String ||
        reason.length > 2048) {
      throw const FormatException(
        'Lifecycle export unsupported domain invalid',
      );
    }
    return LifecycleExportUnsupportedDomain._(id: id, reason: reason);
  }
}

List<String> _exportStringList(Object? raw, {required int maxLength}) {
  if (raw is! List || raw.length > maxLength) {
    throw const FormatException('Lifecycle export preflight invalid');
  }
  final result = <String>[];
  for (final item in raw) {
    if (item is! String || item.isEmpty || item.length > 256) {
      throw const FormatException('Lifecycle export preflight invalid');
    }
    result.add(item);
  }
  return List.unmodifiable(result);
}

/// v2 export preflight: which domains are included/empty/excluded/unsupported,
/// their counts and boundaries. It is a report, not an authorization or a
/// guarantee that every byte will be readable when the package is created.
class LifecycleExportPreflightV2 {
  const LifecycleExportPreflightV2._({
    required this.formatVersion,
    required this.capabilityVersion,
    required this.domains,
    required this.includedDomains,
    required this.emptyDomains,
    required this.excludedDomains,
    required this.unsupportedDomains,
    required this.complete,
    required this.notes,
  });

  final int formatVersion;
  final int capabilityVersion;
  final List<LifecycleExportDomain> domains;
  final List<String> includedDomains;
  final List<String> emptyDomains;
  final List<String> excludedDomains;
  final List<LifecycleExportUnsupportedDomain> unsupportedDomains;
  final bool complete;
  final List<String> notes;

  LifecycleExportDomain? domain(String id) {
    for (final value in domains) {
      if (value.id == id) return value;
    }
    return null;
  }

  factory LifecycleExportPreflightV2.fromJson(Map<String, Object?> json) {
    const keys = {
      'formatVersion',
      'capabilityVersion',
      'domains',
      'includedDomains',
      'emptyDomains',
      'excludedDomains',
      'unsupportedDomains',
      'complete',
      'notes',
    };
    final formatVersion = json['formatVersion'];
    final capabilityVersion = json['capabilityVersion'];
    final rawDomains = json['domains'];
    final complete = json['complete'];
    final rawUnsupported = json['unsupportedDomains'];
    final rawNotes = json['notes'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        formatVersion != 2 ||
        capabilityVersion is! int ||
        capabilityVersion < 2 ||
        complete is! bool ||
        rawDomains is! List ||
        rawDomains.isEmpty ||
        rawDomains.length > 64 ||
        rawUnsupported is! List ||
        rawUnsupported.length > 64 ||
        rawNotes is! List ||
        rawNotes.length > 64) {
      throw const FormatException('Lifecycle export preflight invalid');
    }
    final domains = <LifecycleExportDomain>[];
    final byId = <String, LifecycleExportDomain>{};
    for (final raw in rawDomains) {
      final domain = LifecycleExportDomain.fromJson(raw);
      if (byId.containsKey(domain.id)) {
        throw const FormatException('Lifecycle export preflight invalid');
      }
      byId[domain.id] = domain;
      domains.add(domain);
    }
    final included = _exportStringList(json['includedDomains'], maxLength: 64);
    final empty = _exportStringList(json['emptyDomains'], maxLength: 64);
    final excluded = _exportStringList(json['excludedDomains'], maxLength: 64);
    final unsupported = <LifecycleExportUnsupportedDomain>[];
    for (final raw in rawUnsupported) {
      unsupported.add(LifecycleExportUnsupportedDomain.fromJson(raw));
    }
    final notes = <String>[];
    for (final note in rawNotes) {
      if (note is! String || note.length > 2048) {
        throw const FormatException('Lifecycle export preflight invalid');
      }
      notes.add(note);
    }
    // The summary lists must agree with the domain rows; otherwise the UI could
    // claim a scope that the capability table contradicts.
    void expectState(String id, String state) {
      if (byId[id]?.state != state) {
        throw const FormatException('Lifecycle export preflight invalid');
      }
    }

    for (final id in included) {
      expectState(id, 'included');
    }
    for (final id in empty) {
      expectState(id, 'empty');
    }
    for (final id in excluded) {
      expectState(id, 'excluded');
    }
    for (final entry in unsupported) {
      expectState(entry.id, 'unsupported');
    }
    return LifecycleExportPreflightV2._(
      formatVersion: 2,
      capabilityVersion: capabilityVersion,
      domains: List.unmodifiable(domains),
      includedDomains: included,
      emptyDomains: empty,
      excludedDomains: excluded,
      unsupportedDomains: List.unmodifiable(unsupported),
      complete: complete,
      notes: List.unmodifiable(notes),
    );
  }
}

/// One host data file in a v2 export package. `manifest.json` and `SHA256SUMS`
/// are returned separately and are not part of this list.
class LifecycleExportPackageFile {
  const LifecycleExportPackageFile._({
    required this.path,
    required this.size,
    required this.sha256,
    required this.kind,
    required this.domain,
    required this.chunkCount,
  });

  final String path;
  final int size;
  final String sha256;

  /// `text` (`text/plain; charset=utf-8`) or `binary`
  /// (`application/octet-stream`).
  final String kind;
  final String domain;
  final int chunkCount;

  factory LifecycleExportPackageFile._fromJson(
    Object? raw, {
    required int chunkSizeBytes,
  }) {
    if (raw is! Map) {
      throw const FormatException('Lifecycle export package file invalid');
    }
    final json = raw.cast<String, Object?>();
    final path = json['path'];
    final size = json['size'];
    final sha256 = json['sha256'];
    final kind = json['kind'];
    final domain = json['domain'];
    final chunkCount = json['chunkCount'];
    if (path is! String ||
        !_isSafeExportPackagePath(path) ||
        size is! int ||
        size < 0 ||
        sha256 is! String ||
        !_exportSha256Pattern.hasMatch(sha256) ||
        (kind != 'text' && kind != 'binary') ||
        domain is! String ||
        domain.isEmpty ||
        domain.length > 128 ||
        chunkCount is! int ||
        chunkCount < 0) {
      throw const FormatException('Lifecycle export package file invalid');
    }
    final expectedChunks = size == 0
        ? 0
        : (size + chunkSizeBytes - 1) ~/ chunkSizeBytes;
    if (chunkCount != expectedChunks) {
      throw const FormatException('Lifecycle export package file invalid');
    }
    return LifecycleExportPackageFile._(
      path: path,
      size: size,
      sha256: sha256,
      kind: kind as String,
      domain: domain,
      chunkCount: chunkCount,
    );
  }
}

/// A created v2 export package: package metadata, the host's manifest object and
/// SHA256SUMS text, and the data files to fetch in bounded chunks.
///
/// [manifest] is kept in the host's key order so re-encoding it for the local
/// zip reproduces the exact bytes the host hashed. This client never
/// recomputes manifest content.
class LifecycleExportPackage {
  const LifecycleExportPackage._({
    required this.packageId,
    required this.formatVersion,
    required this.capabilityVersion,
    required this.ownerAccountId,
    required this.generatedAt,
    required this.chunkSizeBytes,
    required this.totalBytes,
    required this.manifest,
    required this.sha256sums,
    required this.files,
    required this.counts,
    required this.missingModels,
    required this.partialDomains,
  });

  final String packageId;
  final int formatVersion;
  final int capabilityVersion;
  final String ownerAccountId;
  final String generatedAt;
  final int chunkSizeBytes;
  final int totalBytes;
  final Map<String, Object?> manifest;
  final String sha256sums;
  final List<LifecycleExportPackageFile> files;

  /// The manifest's eight aggregate counts, validated as non-negative ints.
  final Map<String, int> counts;
  final List<LifecycleExportMissingModel> missingModels;

  /// Domains the manifest marks as partially exported (some bytes missing).
  final List<String> partialDomains;

  LifecycleExportPackageFile? file(String path) {
    for (final value in files) {
      if (value.path == path) return value;
    }
    return null;
  }

  factory LifecycleExportPackage.fromJson(Map<String, Object?> json) {
    const keys = {
      'packageId',
      'formatVersion',
      'capabilityVersion',
      'ownerAccountId',
      'generatedAt',
      'chunkSizeBytes',
      'totalBytes',
      'manifest',
      'sha256sums',
      'files',
    };
    final packageId = json['packageId'];
    final formatVersion = json['formatVersion'];
    final capabilityVersion = json['capabilityVersion'];
    final ownerAccountId = json['ownerAccountId'];
    final generatedAt = json['generatedAt'];
    final chunkSizeBytes = json['chunkSizeBytes'];
    final totalBytes = json['totalBytes'];
    final rawManifest = json['manifest'];
    final sha256sums = json['sha256sums'];
    final rawFiles = json['files'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        packageId is! String ||
        packageId.isEmpty ||
        packageId.length > 256 ||
        packageId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f) ||
        formatVersion != 2 ||
        capabilityVersion is! int ||
        capabilityVersion < 2 ||
        ownerAccountId is! String ||
        ownerAccountId.isEmpty ||
        generatedAt is! String ||
        generatedAt.isEmpty ||
        chunkSizeBytes is! int ||
        chunkSizeBytes < 1 ||
        totalBytes is! int ||
        totalBytes < 0 ||
        rawManifest is! Map ||
        sha256sums is! String ||
        sha256sums.isEmpty ||
        rawFiles is! List ||
        rawFiles.length > 100000) {
      throw const FormatException('Lifecycle export package invalid');
    }
    final manifest = rawManifest.cast<String, Object?>();
    if (manifest['formatVersion'] != 2) {
      throw const FormatException('Lifecycle export package invalid');
    }
    final rawCounts = manifest['counts'];
    if (rawCounts is! Map) {
      throw const FormatException('Lifecycle export package invalid');
    }
    final counts = <String, int>{};
    for (final key in const [
      'conversations',
      'messages',
      'memories',
      'attachments',
      'persona',
      'providers',
      'bindings',
      'models',
    ]) {
      final value = rawCounts[key];
      if (value is! int || value < 0) {
        throw const FormatException('Lifecycle export package invalid');
      }
      counts[key] = value;
    }
    final rawMissing = manifest['missing'];
    final missing = <LifecycleExportMissingModel>[];
    if (rawMissing != null) {
      if (rawMissing is! List || rawMissing.length > 1000) {
        throw const FormatException('Lifecycle export package invalid');
      }
      for (final item in rawMissing) {
        if (item is! Map) {
          throw const FormatException('Lifecycle export package invalid');
        }
        missing.add(
          LifecycleExportMissingModel.fromJson(item.cast<String, Object?>()),
        );
      }
    }
    final rawCoverage = manifest['coverage'];
    final partialDomains = <String>[];
    if (rawCoverage != null) {
      if (rawCoverage is! Map) {
        throw const FormatException('Lifecycle export package invalid');
      }
      final rawPartial = rawCoverage['partialDomains'];
      if (rawPartial != null) {
        if (rawPartial is! List || rawPartial.length > 64) {
          throw const FormatException('Lifecycle export package invalid');
        }
        for (final item in rawPartial) {
          if (item is! String || item.isEmpty || item.length > 128) {
            throw const FormatException('Lifecycle export package invalid');
          }
          partialDomains.add(item);
        }
      }
    }
    final files = <LifecycleExportPackageFile>[];
    final paths = <String>{};
    var sum = 0;
    for (final raw in rawFiles) {
      final file = LifecycleExportPackageFile._fromJson(
        raw,
        chunkSizeBytes: chunkSizeBytes,
      );
      if (!paths.add(file.path)) {
        throw const FormatException('Lifecycle export package invalid');
      }
      sum += file.size;
      files.add(file);
    }
    if (sum != totalBytes) {
      throw const FormatException('Lifecycle export package invalid');
    }
    return LifecycleExportPackage._(
      packageId: packageId,
      formatVersion: 2,
      capabilityVersion: capabilityVersion,
      ownerAccountId: ownerAccountId,
      generatedAt: generatedAt,
      chunkSizeBytes: chunkSizeBytes,
      totalBytes: totalBytes,
      manifest: Map.unmodifiable(manifest),
      sha256sums: sha256sums,
      files: List.unmodifiable(files),
      counts: Map.unmodifiable(counts),
      missingModels: List.unmodifiable(missing),
      partialDomains: List.unmodifiable(partialDomains),
    );
  }
}

/// One verified-shape chunk response. Digest verification against
/// [chunkSha256]/[fileSha256] belongs to the export flow.
class LifecycleExportChunk {
  const LifecycleExportChunk({
    required this.packageId,
    required this.path,
    required this.index,
    required this.chunkCount,
    required this.offset,
    required this.fileSize,
    required this.fileSha256,
    required this.chunkSha256,
    required this.contentType,
    required this.bytes,
  });

  final String packageId;
  final String path;
  final int index;
  final int chunkCount;
  final int offset;
  final int fileSize;
  final String fileSha256;
  final String chunkSha256;
  final String contentType;
  final Uint8List bytes;
}

/// Transport boundary for the v2 export package flow. [LifecycleApi] is the
/// wire implementation; tests can inject a fake without a host.
abstract interface class ExportPackageTransport {
  Future<LifecycleExportPreflightV2> preflightV2({
    bool retryAuthentication = true,
  });

  Future<LifecycleExportPackage> createPackage({
    bool retryAuthentication = true,
  });

  Future<LifecycleExportPackage> getPackage(
    String packageId, {
    bool retryAuthentication = true,
  });

  Future<LifecycleExportChunk> downloadChunk({
    required String packageId,
    required String path,
    required int chunkIndex,
    required int maxChunkBytes,
  });
}

enum LifecycleImportMode { personaOnly, personaAndConversations }

class LifecycleImportConflict {
  const LifecycleImportConflict({
    required this.kind,
    required this.oldId,
    required this.newId,
  });
  final String kind;
  final String oldId;
  final String newId;
}

/// Typed import result from the merged host lifecycle import route.
class LifecycleImportReport {
  LifecycleImportReport._({
    required this.mode,
    required this.checksumVerified,
    required this.imported,
    required List<LifecycleImportConflict> conflicts,
  }) : conflicts = List.unmodifiable(conflicts);

  final LifecycleImportMode mode;
  final bool checksumVerified;
  final Map<String, int> imported;
  final List<LifecycleImportConflict> conflicts;

  int get importedPersona => imported['persona'] ?? 0;
  int get importedConversations => imported['conversations'] ?? 0;
  int get importedMessages => imported['messages'] ?? 0;
  int get importedMemories => imported['memories'] ?? 0;
  int get importedAttachments => imported['attachments'] ?? 0;

  factory LifecycleImportReport.fromJson(Map<String, Object?> json) {
    const keys = {'mode', 'checksumVerified', 'imported', 'conflicts'};
    final rawMode = json['mode'];
    final verified = json['checksumVerified'];
    final rawImported = json['imported'];
    final rawConflicts = json['conflicts'];
    final mode = switch (rawMode) {
      'personaOnly' => LifecycleImportMode.personaOnly,
      'personaAndConversations' => LifecycleImportMode.personaAndConversations,
      _ => null,
    };
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        mode == null ||
        verified is! bool ||
        rawImported is! Map ||
        rawConflicts is! List) {
      throw const FormatException('Lifecycle import response invalid');
    }
    const importedKeys = {
      'persona',
      'conversations',
      'messages',
      'memories',
      'attachments',
    };
    final imported = <String, int>{};
    for (final entry in rawImported.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String ||
          !importedKeys.contains(key) ||
          value is! int ||
          value < 0) {
        throw const FormatException('Lifecycle import response invalid');
      }
      imported[key] = value;
    }
    if (imported.length != importedKeys.length) {
      throw const FormatException('Lifecycle import response invalid');
    }
    final conflicts = <LifecycleImportConflict>[];
    for (final raw in rawConflicts) {
      if (raw is! Map) {
        throw const FormatException('Lifecycle import response invalid');
      }
      final entry = raw.cast<String, Object?>();
      final kind = entry['kind'];
      final oldId = entry['oldId'];
      final newId = entry['newId'];
      if (entry.length != 3 ||
          kind is! String ||
          oldId is! String ||
          newId is! String) {
        throw const FormatException('Lifecycle import response invalid');
      }
      conflicts.add(
        LifecycleImportConflict(kind: kind, oldId: oldId, newId: newId),
      );
    }
    return LifecycleImportReport._(
      mode: mode,
      checksumVerified: verified,
      imported: imported,
      conflicts: conflicts,
    );
  }
}

// ---------------------------------------------------------------------------
// R3/E1 PR2: v2 account package import (recovery) wire models + transport.
//
// Routes come from [Routes.lifecycleImportPackages] /
// [Routes.lifecycleImportPackage*] (appended by the host slice). Shapes follow
// e1-pr2-contract.md exactly; the UI never renders file content, native paths,
// secrets or upstream error text — only fixed labels and validated summary
// fields.
// ---------------------------------------------------------------------------

/// Substitutes the `{batchId}` segment of an import batch route template.
String _importBatchRoute(String template, String batchId) =>
    template.replaceAll('{batchId}', Uri.encodeComponent(batchId));

/// Contract chunk size: 256 KiB raw bytes (~341 KiB base64), well inside the
/// host's 1 MiB JSON request limit.
const int importChunkBytes = 256 * 1024;

/// Maximum base64 text length accepted by [ImportPackageTransport.uploadChunk].
const int importMaxChunkRequestChars = 349528;

const String _importLegacyHostNotice = '当前宿主仅支持旧版账号包，请升级后导入';

/// True when the host lacks the v2 import capability: route missing (404) or
/// method not allowed (405). Callers show [importLegacyHostNotice].
bool isLegacyImportHostError(Object error) {
  if (error is! HostRequestException) return false;
  if (error.failure.code == FailureCode.notFound) return true;
  return RegExp(r'\(405\)$').hasMatch(error.failure.message);
}

/// The exact notice for a host that only supports the v1 (JSON) import route.
const String importLegacyHostNotice = _importLegacyHostNotice;

/// Import failure that is safe to show: the message never contains file
/// content, a native path, a secret or upstream error text.
enum ImportPackageFailure {
  /// Host lacks the v2 import capability (404/405) — show the exact notice.
  legacyHost,

  /// Request rejected (400) / mapping or target conflict (409).
  conflict,

  /// Unknown batch or invalid state transition.
  state,

  /// Package or response failed validation (integrity, manifest, checksum).
  format,

  /// Transport/outage; the caller may retry the same step/batch.
  unavailable,

  /// Host rejected the request body (e.g. chunk/request bound exceeded).
  rejected,

  /// Local manifest/SHA256SUMS/file digest mismatch; nothing is uploaded.
  integrity,

  /// Local package exceeds the configured import budget; never truncated.
  budgetReached,

  /// Host Q5: the requested mapping version is already frozen/published, so a
  /// new copy needs an explicit `confirmCreateCopy`. No batch was created.
  copyRequired,
}

/// Host Q5 reason code on the 409 that asks for an explicit copy confirmation.
const String importCopyConfirmRequiredReason = 'confirmCreateCopyRequired';

/// True when the host refused because a new copy must be confirmed first
/// (`reason: 'confirmCreateCopyRequired'`). No batch exists for the request.
bool isCopyConfirmationRequired(Object error) {
  if (error is! HostRequestException) return false;
  if (error.failure.code != FailureCode.conflict) return false;
  return error.failure.details['reason'] == importCopyConfirmRequiredReason;
}

/// The host-suggested mapping version from the copy-required 409, when the
/// transport surfaced it. Callers fall back to max(known version) + 1.
int? suggestedCopyMappingVersion(Object error) {
  if (error is! HostRequestException) return null;
  final value = error.failure.details['mappingVersion'];
  return value is int && value >= 1 ? value : null;
}

class ImportPackageException implements Exception {
  const ImportPackageException(
    this.kind,
    this.message, {
    this.suggestedMappingVersion,
  });
  final ImportPackageFailure kind;
  final String message;

  /// Host Q5: the mapping version the host suggested for an explicitly
  /// confirmed new copy (when the 409 carried one).
  final int? suggestedMappingVersion;

  @override
  String toString() => message;
}

class ImportBatchFile {
  const ImportBatchFile._({
    required this.path,
    required this.size,
    required this.sha256,
    required this.kind,
    required this.domain,
    required this.chunkCount,
    required this.uploadedBytes,
    required this.verified,
  });

  final String path;
  final int size;
  final String sha256;
  final String kind;
  final String domain;
  final int chunkCount;
  final int uploadedBytes;
  final bool verified;

  factory ImportBatchFile.fromJson(Object? raw) {
    const invalid = FormatException('Import batch file invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    final path = json['path'];
    final size = json['size'];
    final sha256 = json['sha256'];
    final kind = json['kind'];
    final domain = json['domain'];
    final chunkCount = json['chunkCount'];
    final uploadedBytes = json['uploadedBytes'];
    final verified = json['verified'];
    if (path is! String ||
        !_isSafeExportPackagePath(path) ||
        (path == 'manifest.json' || path == 'SHA256SUMS') ||
        size is! int ||
        size < 0 ||
        sha256 is! String ||
        !_exportSha256Pattern.hasMatch(sha256) ||
        (kind != 'text' && kind != 'binary') ||
        domain is! String ||
        domain.isEmpty ||
        domain.length > 128 ||
        chunkCount is! int ||
        chunkCount < 0 ||
        uploadedBytes is! int ||
        uploadedBytes < 0 ||
        uploadedBytes > size ||
        verified is! bool ||
        (size == 0 && chunkCount != 0) ||
        (size > 0 && chunkCount < 1)) {
      throw invalid;
    }
    return ImportBatchFile._(
      path: path,
      size: size,
      sha256: sha256,
      kind: kind as String,
      domain: domain,
      chunkCount: chunkCount,
      uploadedBytes: uploadedBytes,
      verified: verified,
    );
  }
}

String _importState(Object? raw) {
  if (raw is! String) throw const FormatException('Import state invalid');
  switch (raw) {
    case 'staged':
    case 'mapped':
    case 'publishing':
    case 'published':
    case 'failed':
      return raw;
  }
  throw const FormatException('Import state invalid');
}

List<ImportBatchFile> _importFileList(Object? raw) {
  if (raw is! List || raw.length > 100000) {
    throw const FormatException('Import file list invalid');
  }
  final files = <ImportBatchFile>[];
  final paths = <String>{};
  var sum = 0;
  for (final item in raw) {
    final file = ImportBatchFile.fromJson(item);
    if (!paths.add(file.path)) {
      throw const FormatException('Import file list invalid');
    }
    sum += file.size;
    files.add(file);
  }
  if (sum > 768 * 1024 * 1024) {
    throw const FormatException('Import file list invalid');
  }
  return List.unmodifiable(files);
}

/// Register response for `POST /api/v1/lifecycle/import/packages`.
class ImportBatch {
  const ImportBatch._({
    required this.batchId,
    required this.state,
    required this.packageDigest,
    required this.mappingVersion,
    required this.files,
    required this.totalBytes,
    required this.newCopy,
    required this.copyOf,
  });

  final String batchId;
  final String state;
  final String packageDigest;

  /// 0 for a default registration; the reserved version (>= 1) for a batch
  /// created by an explicitly confirmed new copy.
  final int mappingVersion;
  final List<ImportBatchFile> files;
  final int totalBytes;

  /// Host-added optional `newCopy:true` for an explicitly confirmed copy.
  final bool newCopy;

  /// Batch id this copy was created from, when the host reports it.
  final String? copyOf;

  factory ImportBatch.fromJson(Map<String, Object?> json) {
    const keys = {
      'batchId',
      'state',
      'packageDigest',
      'mappingVersion',
      'files',
      'totalBytes',
    };
    const optionalKeys = {'newCopy', 'copyOf'};
    final batchId = json['batchId'];
    final state = json['state'];
    final digest = json['packageDigest'];
    final mappingVersion = json['mappingVersion'];
    final totalBytes = json['totalBytes'];
    final newCopy = json['newCopy'];
    final copyOf = json['copyOf'];
    if (json.keys.any(
          (key) => !keys.contains(key) && !optionalKeys.contains(key),
        ) ||
        !keys.every(json.containsKey) ||
        batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        state != 'staged' ||
        digest is! String ||
        digest.isEmpty ||
        digest.length > 256 ||
        mappingVersion is! int ||
        mappingVersion < 0 ||
        totalBytes is! int ||
        totalBytes < 0 ||
        (newCopy != null && newCopy is! bool) ||
        (copyOf != null &&
            (copyOf is! String || copyOf.isEmpty || copyOf.length > 256))) {
      throw const FormatException('Import batch response invalid');
    }
    final files = _importFileList(json['files']);
    if (files.fold<int>(0, (sum, file) => sum + file.size) != totalBytes) {
      throw const FormatException('Import batch response invalid');
    }
    return ImportBatch._(
      batchId: batchId,
      state: state as String,
      packageDigest: digest,
      mappingVersion: mappingVersion,
      files: files,
      totalBytes: totalBytes,
      newCopy: newCopy == true,
      copyOf: copyOf as String?,
    );
  }
}

/// GET batch status: `staged|mapped|publishing|published|failed`, failure
/// reason and the most recent receipt when available.
class ImportBatchStatus {
  const ImportBatchStatus._({
    required this.batchId,
    required this.state,
    required this.mappingVersion,
    required this.failureReason,
    required this.hasReceipt,
  });

  final String batchId;
  final String state;
  final int mappingVersion;
  final String? failureReason;

  /// Whether the host kept a receipt. Content is never rendered.
  final bool hasReceipt;

  factory ImportBatchStatus.fromJson(Map<String, Object?> json) {
    final batchId = json['batchId'];
    final state = _importState(json['state']);
    final mappingVersion = json['mappingVersion'];
    final failure = json['failureReason'] ?? json['reason'];
    final receipt = json['receipt'];
    if (batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        (mappingVersion != null &&
            (mappingVersion is! int || mappingVersion < 0)) ||
        (failure != null &&
            (failure is! String ||
                failure.length > 512 ||
                failure.codeUnits.any((unit) => unit < 0x20))) ||
        (receipt != null && receipt is! Map)) {
      throw const FormatException('Import batch status invalid');
    }
    return ImportBatchStatus._(
      batchId: batchId,
      state: state,
      mappingVersion: mappingVersion as int? ?? 0,
      failureReason: failure as String?,
      hasReceipt: receipt is Map,
    );
  }
}

/// Response for one uploaded chunk.
class ImportChunkReceipt {
  const ImportChunkReceipt._({
    required this.batchId,
    required this.path,
    required this.uploadedBytes,
    required this.size,
    required this.verified,
  });

  final String batchId;
  final String path;
  final int uploadedBytes;
  final int size;
  final bool verified;

  factory ImportChunkReceipt.fromJson(Map<String, Object?> json) {
    const keys = {'batchId', 'path', 'uploadedBytes', 'size', 'verified'};
    final batchId = json['batchId'];
    final path = json['path'];
    final uploadedBytes = json['uploadedBytes'];
    final size = json['size'];
    final verified = json['verified'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        path is! String ||
        !_isSafeExportPackagePath(path) ||
        uploadedBytes is! int ||
        uploadedBytes < 0 ||
        size is! int ||
        size < 0 ||
        uploadedBytes > size ||
        verified is! bool) {
      throw const FormatException('Import chunk response invalid');
    }
    return ImportChunkReceipt._(
      batchId: batchId,
      path: path,
      uploadedBytes: uploadedBytes,
      size: size,
      verified: verified,
    );
  }
}

class ImportSourceAiProfile {
  const ImportSourceAiProfile._({
    required this.sourceAiProfileId,
    required this.sourceAiAccountId,
    required this.displayName,
  });

  final String sourceAiProfileId;
  final String sourceAiAccountId;
  final String? displayName;

  /// A display label that is never a path, secret or raw payload.
  String get label {
    final name = displayName?.trim() ?? '';
    return name.isEmpty ? sourceAiProfileId : name;
  }

  factory ImportSourceAiProfile.fromJson(Object? raw) {
    const invalid = FormatException('Import source AI profile invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    final id = json['sourceAiProfileId'];
    final account = json['sourceAiAccountId'];
    final name = json['displayName'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 256 ||
        account is! String ||
        account.isEmpty ||
        account.length > 256 ||
        (name != null &&
            (name is! String ||
                name.length > 100 ||
                name.codeUnits.any((unit) => unit < 0x20))) ||
        json.keys.any(
          (key) =>
              key != 'sourceAiProfileId' &&
              key != 'sourceAiAccountId' &&
              key != 'displayName',
        )) {
      throw invalid;
    }
    return ImportSourceAiProfile._(
      sourceAiProfileId: id,
      sourceAiAccountId: account,
      displayName: name as String?,
    );
  }
}

class ImportDeclaredMissing {
  const ImportDeclaredMissing._({required this.assetId, required this.reason});
  final String assetId;
  final String? reason;

  /// A label that is never file content or a path.
  String get label {
    final value = reason?.trim() ?? '';
    return value.isEmpty ? assetId : '$assetId（$value）';
  }

  factory ImportDeclaredMissing.fromJson(Object? raw) {
    const invalid = FormatException('Import declared missing invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    final assetId = json['assetId'];
    final reason = json['reason'];
    if (assetId is! String ||
        assetId.isEmpty ||
        assetId.length > 256 ||
        (reason != null &&
            (reason is! String ||
                reason.length > 256 ||
                reason.codeUnits.any((unit) => unit < 0x20))) ||
        json.keys.any((key) => key != 'assetId' && key != 'reason')) {
      throw invalid;
    }
    return ImportDeclaredMissing._(assetId: assetId, reason: reason as String?);
  }
}

class ImportBlocker {
  const ImportBlocker._({required this.domain, required this.code});
  final String domain;
  final String code;

  factory ImportBlocker.fromJson(Object? raw) {
    const invalid = FormatException('Import blocker invalid');
    if (raw is! Map || raw.length > 16) throw invalid;
    final json = raw.cast<String, Object?>();
    final domain = json['domain'];
    final code = json['code'];
    if (domain is! String ||
        domain.isEmpty ||
        domain.length > 128 ||
        code is! String ||
        code.isEmpty ||
        code.length > 128) {
      throw invalid;
    }
    for (final key in json.keys) {
      if (key == 'domain' || key == 'code') continue;
      final value = json[key];
      if (value is String && value.length > 256) throw invalid;
      if (value is List && value.length > 1000) throw invalid;
      if (value is Map && value.length > 64) throw invalid;
    }
    return ImportBlocker._(domain: domain, code: code);
  }
}

class ImportProblem {
  const ImportProblem._({required this.code, required this.path});
  final String code;
  final String? path;

  factory ImportProblem.fromJson(Object? raw) {
    const invalid = FormatException('Import problem invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    final code = json['code'];
    final path = json['path'];
    if (code is! String ||
        code.isEmpty ||
        code.length > 128 ||
        (path != null &&
            (path is! String ||
                path.length > 1024 ||
                path.codeUnits.any((unit) => unit < 0x20))) ||
        json.keys.any((key) => key != 'code' && key != 'path')) {
      throw invalid;
    }
    return ImportProblem._(code: code, path: path as String?);
  }
}

class ImportProfileCounts {
  const ImportProfileCounts._(this.values);
  final Map<String, int> values;

  int operator [](String key) => values[key] ?? 0;

  factory ImportProfileCounts.fromJson(Object? raw) {
    const keys = {
      'conversations',
      'messages',
      'memories',
      'attachments',
      'persona',
      'providers',
      'bindings',
      'models',
    };
    if (raw is! Map ||
        raw.length != keys.length ||
        raw.keys.any((key) => !keys.contains(key))) {
      throw const FormatException('Import counts invalid');
    }
    final values = <String, int>{};
    for (final key in keys) {
      final value = raw[key];
      if (value is! int || value < 0) {
        throw const FormatException('Import counts invalid');
      }
      values[key] = value;
    }
    return ImportProfileCounts._(Map.unmodifiable(values));
  }
}

/// Response for `POST /api/v1/lifecycle/import/packages/{batchId}/preflight`.
class ImportPreflightResponse {
  const ImportPreflightResponse._({
    required this.batchId,
    required this.state,
    required this.ready,
    required this.packageDigest,
    required this.mappingVersion,
    required this.files,
    required this.sourceAiProfiles,
    required this.declaredMissing,
    required this.blockers,
    required this.problems,
    required this.counts,
  });

  final String batchId;
  final String state;
  final bool ready;
  final String packageDigest;
  final int mappingVersion;
  final List<ImportBatchFile> files;
  final List<ImportSourceAiProfile> sourceAiProfiles;
  final List<ImportDeclaredMissing> declaredMissing;
  final List<ImportBlocker> blockers;
  final List<ImportProblem> problems;
  final ImportProfileCounts counts;

  factory ImportPreflightResponse.fromJson(Map<String, Object?> json) {
    const keys = {
      'batchId',
      'state',
      'ready',
      'packageDigest',
      'mappingVersion',
      'files',
      'sourceAiProfiles',
      'declaredMissing',
      'blockers',
      'problems',
      'counts',
    };
    final batchId = json['batchId'];
    final state = _importState(json['state']);
    final ready = json['ready'];
    final digest = json['packageDigest'];
    final mappingVersion = json['mappingVersion'];
    final rawProfiles = json['sourceAiProfiles'];
    final rawMissing = json['declaredMissing'];
    final rawBlockers = json['blockers'];
    final rawProblems = json['problems'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        ready is! bool ||
        digest is! String ||
        digest.isEmpty ||
        digest.length > 256 ||
        mappingVersion is! int ||
        mappingVersion < 0 ||
        rawProfiles is! List ||
        rawProfiles.length > 1000 ||
        rawMissing is! List ||
        rawMissing.length > 1000 ||
        rawBlockers is! List ||
        rawBlockers.length > 256 ||
        rawProblems is! List ||
        rawProblems.length > 256) {
      throw const FormatException('Import preflight response invalid');
    }
    final files = _importFileList(json['files']);
    final profiles = <ImportSourceAiProfile>[];
    final seenProfiles = <String>{};
    for (final raw in rawProfiles) {
      final profile = ImportSourceAiProfile.fromJson(raw);
      if (!seenProfiles.add(profile.sourceAiProfileId)) {
        throw const FormatException('Import preflight response invalid');
      }
      profiles.add(profile);
    }
    final missing = <ImportDeclaredMissing>[];
    for (final raw in rawMissing) {
      missing.add(ImportDeclaredMissing.fromJson(raw));
    }
    final blockers = <ImportBlocker>[];
    for (final raw in rawBlockers) {
      blockers.add(ImportBlocker.fromJson(raw));
    }
    final problems = <ImportProblem>[];
    for (final raw in rawProblems) {
      problems.add(ImportProblem.fromJson(raw));
    }
    return ImportPreflightResponse._(
      batchId: batchId,
      state: state,
      ready: ready,
      packageDigest: digest,
      mappingVersion: mappingVersion,
      files: files,
      sourceAiProfiles: List.unmodifiable(profiles),
      declaredMissing: List.unmodifiable(missing),
      blockers: List.unmodifiable(blockers),
      problems: List.unmodifiable(problems),
      counts: ImportProfileCounts.fromJson(json['counts']),
    );
  }
}

class ImportCreatedProfile {
  const ImportCreatedProfile._({
    required this.sourceAiProfileId,
    required this.targetAiProfileId,
    required this.targetAiAccountId,
  });

  final String sourceAiProfileId;
  final String targetAiProfileId;
  final String targetAiAccountId;

  factory ImportCreatedProfile.fromJson(Object? raw) {
    const invalid = FormatException('Import created profile invalid');
    if (raw is! Map || raw.length != 3) throw invalid;
    final json = raw.cast<String, Object?>();
    final source = json['sourceAiProfileId'];
    final target = json['targetAiProfileId'];
    final account = json['targetAiAccountId'];
    if (source is! String ||
        source.isEmpty ||
        source.length > 256 ||
        target is! String ||
        target.isEmpty ||
        target.length > 256 ||
        account is! String ||
        account.isEmpty ||
        account.length > 256) {
      throw invalid;
    }
    return ImportCreatedProfile._(
      sourceAiProfileId: source,
      targetAiProfileId: target,
      targetAiAccountId: account,
    );
  }
}

/// Response for `POST .../{batchId}/mapping` (frozen mapping).
class ImportMappingResponse {
  const ImportMappingResponse._({
    required this.batchId,
    required this.state,
    required this.mappingVersion,
    required this.mappingDigest,
    required this.targetProfiles,
    required this.createdProfiles,
  });

  final String batchId;
  final String state;
  final int mappingVersion;
  final String mappingDigest;
  final Map<String, String> targetProfiles;
  final List<ImportCreatedProfile> createdProfiles;

  factory ImportMappingResponse.fromJson(Map<String, Object?> json) {
    const keys = {
      'batchId',
      'state',
      'mappingVersion',
      'mappingDigest',
      'targetProfiles',
      'createdProfiles',
    };
    final batchId = json['batchId'];
    final state = _importState(json['state']);
    final mappingVersion = json['mappingVersion'];
    final mappingDigest = json['mappingDigest'];
    final rawTargets = json['targetProfiles'];
    final rawCreated = json['createdProfiles'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        state != 'mapped' ||
        mappingVersion is! int ||
        mappingVersion < 1 ||
        mappingDigest is! String ||
        mappingDigest.isEmpty ||
        mappingDigest.length > 256 ||
        rawTargets is! Map ||
        rawTargets.length > 1000 ||
        rawCreated is! List ||
        rawCreated.length > 1000) {
      throw const FormatException('Import mapping response invalid');
    }
    final targets = <String, String>{};
    for (final entry in rawTargets.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String ||
          key.isEmpty ||
          key.length > 256 ||
          value is! String ||
          value.isEmpty ||
          value.length > 256) {
        throw const FormatException('Import mapping response invalid');
      }
      targets[key] = value;
    }
    final created = <ImportCreatedProfile>[];
    for (final raw in rawCreated) {
      created.add(ImportCreatedProfile.fromJson(raw));
    }
    return ImportMappingResponse._(
      batchId: batchId,
      state: state,
      mappingVersion: mappingVersion,
      mappingDigest: mappingDigest,
      targetProfiles: Map.unmodifiable(targets),
      createdProfiles: List.unmodifiable(created),
    );
  }
}

class ImportProfileSummary {
  const ImportProfileSummary._(this.values);
  final Map<String, int> values;

  int operator [](String key) => values[key] ?? 0;

  factory ImportProfileSummary.fromJson(Object? raw) {
    const keys = {
      'persona',
      'conversations',
      'messages',
      'memories',
      'attachments',
      'providers',
      'bindings',
      'models',
    };
    if (raw is! Map ||
        raw.length != keys.length ||
        raw.keys.any((key) => !keys.contains(key))) {
      throw const FormatException('Import summary invalid');
    }
    final values = <String, int>{};
    for (final key in keys) {
      final value = raw[key];
      if (value is! int || value < 0) {
        throw const FormatException('Import summary invalid');
      }
      values[key] = value;
    }
    return ImportProfileSummary._(Map.unmodifiable(values));
  }
}

/// One reported conflict. The contract leaves the entry detail open; only
/// bounded string fields are extracted and unknown shapes are rejected.
class ImportResultConflict {
  const ImportResultConflict._({required this.kind, this.oldId, this.newId});
  final String kind;
  final String? oldId;
  final String? newId;

  factory ImportResultConflict.fromJson(Object? raw) {
    const invalid = FormatException('Import conflict invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    String? text(Object? value) {
      if (value == null) return null;
      if (value is! String || value.length > 256) throw invalid;
      return value;
    }

    final kind = json['kind'] ?? json['domain'] ?? json['code'];
    if (kind is! String || kind.isEmpty || kind.length > 128) throw invalid;
    return ImportResultConflict._(
      kind: kind,
      oldId: text(json['oldId'] ?? json['sourceId']),
      newId: text(json['newId'] ?? json['targetId']),
    );
  }
}

/// One per-domain result row. Tolerant of extra host fields, but only the
/// domain id, a fixed state token and an optional count are surfaced.
class ImportDomainResult {
  const ImportDomainResult._({
    required this.domain,
    required this.state,
    required this.count,
  });
  final String domain;
  final String state;
  final int? count;

  factory ImportDomainResult.fromJson(Object? raw) {
    const invalid = FormatException('Import domain result invalid');
    if (raw is! Map) throw invalid;
    final json = raw.cast<String, Object?>();
    final domain = json['domain'] ?? json['id'];
    final rawState = json['state'] ?? json['status'] ?? '';
    if (domain is! String ||
        domain.isEmpty ||
        domain.length > 128 ||
        rawState is! String ||
        rawState.length > 32 ||
        rawState.codeUnits.any((unit) => unit < 0x20)) {
      throw invalid;
    }
    int? count;
    for (final key in const ['count', 'imported', 'written']) {
      final value = json[key];
      if (value is int && value >= 0) {
        count = value;
        break;
      }
    }
    return ImportDomainResult._(domain: domain, state: rawState, count: count);
  }
}

/// Response for `POST .../{batchId}/commit`.
class ImportCommitResponse {
  const ImportCommitResponse._({
    required this.batchId,
    required this.receiptSaved,
    required this.imported,
    required this.conflicts,
    required this.memorySourceMissing,
    required this.memoryWatermarkHits,
    required this.createdProfiles,
    required this.domains,
  });

  final String batchId;

  /// Whether the host returned a non-empty receipt object. Its content is
  /// opaque and never rendered.
  final bool receiptSaved;
  final ImportProfileSummary imported;
  final List<ImportResultConflict> conflicts;
  final int memorySourceMissing;
  final int memoryWatermarkHits;
  final List<ImportCreatedProfile> createdProfiles;
  final List<ImportDomainResult> domains;

  factory ImportCommitResponse.fromJson(Map<String, Object?> json) {
    const keys = {
      'batchId',
      'state',
      'receipt',
      'imported',
      'conflicts',
      'memorySourceMissing',
      'memoryWatermarkHits',
      'createdProfiles',
      'domains',
    };
    final batchId = json['batchId'];
    final receipt = json['receipt'];
    final rawConflicts = json['conflicts'];
    final rawCreated = json['createdProfiles'];
    final rawDomains = json['domains'];
    final sourceMissing = json['memorySourceMissing'];
    final watermarkHits = json['memoryWatermarkHits'];
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key)) ||
        batchId is! String ||
        batchId.isEmpty ||
        batchId.length > 256 ||
        json['state'] != 'published' ||
        receipt is! Map ||
        rawConflicts is! List ||
        rawConflicts.length > 1000 ||
        sourceMissing is! int ||
        sourceMissing < 0 ||
        watermarkHits is! int ||
        watermarkHits < 0 ||
        rawCreated is! List ||
        rawCreated.length > 1000 ||
        rawDomains is! List ||
        rawDomains.length > 64) {
      throw const FormatException('Import commit response invalid');
    }
    final conflicts = <ImportResultConflict>[];
    for (final raw in rawConflicts) {
      conflicts.add(ImportResultConflict.fromJson(raw));
    }
    final created = <ImportCreatedProfile>[];
    for (final raw in rawCreated) {
      created.add(ImportCreatedProfile.fromJson(raw));
    }
    final domains = <ImportDomainResult>[];
    for (final raw in rawDomains) {
      domains.add(ImportDomainResult.fromJson(raw));
    }
    return ImportCommitResponse._(
      batchId: batchId,
      receiptSaved: receipt.isNotEmpty,
      imported: ImportProfileSummary.fromJson(json['imported']),
      conflicts: List.unmodifiable(conflicts),
      memorySourceMissing: sourceMissing,
      memoryWatermarkHits: watermarkHits,
      createdProfiles: List.unmodifiable(created),
      domains: List.unmodifiable(domains),
    );
  }
}

/// Transport boundary for the v2 account package recovery flow. [LifecycleApi]
/// is the wire implementation; tests inject a fake without a host.
abstract interface class ImportPackageTransport {
  /// Registers a parsed local package with the host.
  ///
  /// [manifestText] is the raw `manifest.json` text (when available); the host
  /// uses it to compute packageDigest over the exact original bytes.
  ///
  /// [mappingVersion] (>= 1) + [confirmCreateCopy] are the host Q5 optional
  /// fields for an explicitly confirmed new copy. The default registration
  /// sends neither; a version above the host's max without confirmation
  /// answers 409 `confirmCreateCopyRequired` and creates no batch.
  Future<ImportBatch> registerPackage({
    required Map<String, Object?> manifest,
    String? manifestText,
    required String sha256sums,
    int? mappingVersion,
    bool confirmCreateCopy = false,
    bool retryAuthentication = true,
  });

  /// Uploads one bounded chunk as base64 JSON at [offset].
  Future<ImportChunkReceipt> uploadChunk({
    required String batchId,
    required String path,
    required int offset,
    required String dataBase64,
    required String sha256,
    bool retryAuthentication = true,
  });

  /// Read-only verification + mapping preflight once every file is in place.
  Future<ImportPreflightResponse> preflightPackage(
    String batchId, {
    bool retryAuthentication = true,
  });

  /// Freezes the per-source-AI mapping for [batchId].
  Future<ImportMappingResponse> freezeMapping(
    String batchId, {
    required Map<String, Map<String, Object?>> aiMapping,
    bool retryAuthentication = true,
  });

  /// Publishes the batch. Repeating after a successful publish returns the
  /// original receipt.
  Future<ImportCommitResponse> commitPackage(
    String batchId, {
    bool retryAuthentication = true,
  });

  /// Reads batch state/failure/receipt availability for resume.
  Future<ImportBatchStatus> getImportBatch(
    String batchId, {
    bool retryAuthentication = true,
  });
}

/// Typed GET-only adapter for the merged host lifecycle read routes.
///
/// Only [Routes.lifecycleQuota] and [Routes.lifecycleDepartureSurvey] are
/// read-only today; upload/export/import/departure mutations are intentionally
/// not exposed. Existing [HostConnection] bounded 401 renewal is retained. No
/// UI, secret, discovery, other module or write behavior is added.
class LifecycleApi implements ExportPackageTransport, ImportPackageTransport {
  LifecycleApi(this.connection);
  final HostConnection connection;

  Future<LifecycleQuotaStatus> readQuota({bool retryAuthentication = true}) =>
      _read(
        Routes.lifecycleQuota,
        retryAuthentication,
        LifecycleQuotaStatus.fromJson,
      );

  Future<LifecycleDepartureSurvey> readDepartureSurvey({
    bool retryAuthentication = true,
  }) => _read(
    Routes.lifecycleDepartureSurvey,
    retryAuthentication,
    LifecycleDepartureSurvey.fromJson,
  );

  /// Read-only retention cleanup preview (what a cleanup WOULD remove).
  /// Never executes a cleanup and never deletes anything.
  Future<LifecycleCleanupPreview> readCleanupPreview({
    bool retryAuthentication = true,
  }) => _read(
    Routes.lifecycleCleanupPreview,
    retryAuthentication,
    LifecycleCleanupPreview.fromJson,
  );

  /// Explicit export (POST) of the current account bundle. Not a mutation.
  Future<LifecycleExportBundle> exportBundle({
    bool retryAuthentication = true,
  }) => _post(
    Routes.lifecycleExport,
    null,
    retryAuthentication,
    LifecycleExportBundle.fromJson,
  );

  /// Explicit v2 export preflight: reports domain scope and boundaries. It
  /// reads no package bytes and never exposes data content.
  @override
  Future<LifecycleExportPreflightV2> preflightV2({
    bool retryAuthentication = true,
  }) => _post(
    Routes.lifecycleExportPreflight,
    const {'packageFormat': 2},
    retryAuthentication,
    LifecycleExportPreflightV2.fromJson,
  );

  /// Creates one v2 export package on the host. Creating a new package
  /// invalidates the account's previous package.
  @override
  Future<LifecycleExportPackage> createPackage({
    bool retryAuthentication = true,
  }) => _post(
    Routes.lifecycleExportPackages,
    null,
    retryAuthentication,
    LifecycleExportPackage.fromJson,
  );

  /// Re-checks a package's manifest and chunk metadata (the host re-derives the
  /// scope fingerprint, so a stale package answers 409 and an unknown one 404).
  @override
  Future<LifecycleExportPackage> getPackage(
    String packageId, {
    bool retryAuthentication = true,
  }) => _read(
    Routes.lifecycleExportPackage.replaceAll(
      '{packageId}',
      Uri.encodeComponent(packageId),
    ),
    retryAuthentication,
    LifecycleExportPackage.fromJson,
  );

  /// Downloads one bounded chunk. The caller verifies the returned bytes
  /// against [LifecycleExportChunk.chunkSha256] and the assembled file against
  /// [LifecycleExportChunk.fileSha256]. This method only proves the response
  /// headers describe the requested chunk, within [maxChunkBytes].
  @override
  Future<LifecycleExportChunk> downloadChunk({
    required String packageId,
    required String path,
    required int chunkIndex,
    required int maxChunkBytes,
  }) async {
    if (packageId.isEmpty || path.isEmpty) {
      throw ArgumentError('导出分块参数无效');
    }
    if (chunkIndex < 0 || maxChunkBytes < 1) {
      throw ArgumentError('导出分块参数无效');
    }
    final headers = <String, String>{};
    final body = BytesBuilder(copy: false);
    try {
      await connection.streamBoundedBinary(
        Routes.lifecycleExportPackageFile.replaceAll(
          '{packageId}',
          Uri.encodeComponent(packageId),
        ),
        query: {'path': path, 'chunk': '$chunkIndex'},
        maxResponseBytes: maxChunkBytes,
        onHeaders: headers.addAll,
        onData: (chunk) async {
          body.add(chunk);
        },
      );
    } on FormatException {
      throw const FormatException('Lifecycle 响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    try {
      String requiredHeader(String name) {
        final value = headers[name];
        if (value == null || value.isEmpty) {
          throw const FormatException('Lifecycle 响应无效');
        }
        return value;
      }

      int requiredInt(String name) {
        final value = int.tryParse(requiredHeader(name));
        if (value == null || value < 0) {
          throw const FormatException('Lifecycle 响应无效');
        }
        return value;
      }

      final headerPackageId = requiredHeader('x-export-package-id');
      final headerPath = requiredHeader('x-export-path');
      final headerIndex = requiredInt('x-export-chunk-index');
      final chunkCount = requiredInt('x-export-chunk-count');
      final offset = requiredInt('x-export-offset');
      final chunkSize = requiredInt('x-export-chunk-size');
      final fileSize = requiredInt('x-export-file-size');
      final fileSha256 = requiredHeader('x-export-file-sha256');
      final chunkSha256 = requiredHeader('x-export-chunk-sha256');
      final contentType = requiredHeader('content-type');
      final bytes = body.takeBytes();
      if (headerPackageId != packageId ||
          headerPath != path ||
          headerIndex != chunkIndex ||
          chunkCount < 1 ||
          chunkIndex >= chunkCount ||
          chunkSize < 1 ||
          chunkSize > maxChunkBytes ||
          chunkSize != bytes.length ||
          offset + chunkSize > fileSize ||
          !_exportSha256Pattern.hasMatch(fileSha256) ||
          !_exportSha256Pattern.hasMatch(chunkSha256) ||
          (!contentType.startsWith('application/octet-stream') &&
              !contentType.startsWith('text/plain'))) {
        throw const FormatException('Lifecycle 响应无效');
      }
      return LifecycleExportChunk(
        packageId: headerPackageId,
        path: headerPath,
        index: headerIndex,
        chunkCount: chunkCount,
        offset: offset,
        fileSize: fileSize,
        fileSha256: fileSha256,
        chunkSha256: chunkSha256,
        contentType: contentType,
        bytes: bytes,
      );
    } on FormatException {
      throw const FormatException('Lifecycle 响应无效');
    }
  }

  /// Explicit import (POST). Callers must confirm before invoking; uncertain
  /// results are not automatically retried here beyond bounded 401 renewal.
  Future<LifecycleImportReport> importBundle(
    LifecycleExportBundle bundle, {
    required LifecycleImportMode mode,
    bool retryAuthentication = true,
  }) => _post(
    Routes.lifecycleImport,
    {'mode': mode.name, 'files': bundle.files},
    retryAuthentication,
    LifecycleImportReport.fromJson,
  );

  // --- R3/E1 PR2: v2 account package import (recovery) --------------------

  /// `POST {lifecycle/import}/packages` — registers one parsed local package.
  ///
  /// Q5: [mappingVersion] and [confirmCreateCopy] are optional. The default
  /// registration sends neither (body unchanged); an explicitly confirmed
  /// copy sends both.
  @override
  Future<ImportBatch> registerPackage({
    required Map<String, Object?> manifest,
    String? manifestText,
    required String sha256sums,
    int? mappingVersion,
    bool confirmCreateCopy = false,
    bool retryAuthentication = true,
  }) {
    if (mappingVersion != null && mappingVersion < 1) {
      throw ArgumentError('导入映射版本参数无效');
    }
    if (confirmCreateCopy && mappingVersion == null) {
      throw ArgumentError('导入映射版本参数无效');
    }
    return _post(
      Routes.lifecycleImportPackages,
      {
        'manifest': manifest,
        'manifestText': ?manifestText,
        'sha256sums': sha256sums,
        'mappingVersion': ?mappingVersion,
        if (confirmCreateCopy) 'confirmCreateCopy': true,
      },
      retryAuthentication,
      ImportBatch.fromJson,
    );
  }

  /// `POST .../{batchId}/chunks` — one bounded base64 JSON chunk.
  ///
  /// The caller chunks at [importChunkBytes]; this only proves the request
  /// stays inside the host's 1 MiB JSON body limit.
  @override
  Future<ImportChunkReceipt> uploadChunk({
    required String batchId,
    required String path,
    required int offset,
    required String dataBase64,
    required String sha256,
    bool retryAuthentication = true,
  }) {
    if (batchId.isEmpty ||
        !_isSafeExportPackagePath(path) ||
        offset < 0 ||
        dataBase64.isEmpty ||
        !_exportSha256Pattern.hasMatch(sha256) ||
        dataBase64.length > importMaxChunkRequestChars) {
      throw ArgumentError('导入分块参数无效');
    }
    return _post(
      _importBatchRoute(Routes.lifecycleImportPackageChunks, batchId),
      {
        'path': path,
        'offset': offset,
        'dataBase64': dataBase64,
        'sha256': sha256,
      },
      retryAuthentication,
      ImportChunkReceipt.fromJson,
    );
  }

  /// `POST .../{batchId}/preflight` — read-only verification + mapping preview.
  @override
  Future<ImportPreflightResponse> preflightPackage(
    String batchId, {
    bool retryAuthentication = true,
  }) {
    if (batchId.isEmpty) throw ArgumentError('导入批次参数无效');
    return _post(
      _importBatchRoute(Routes.lifecycleImportPackagePreflight, batchId),
      null,
      retryAuthentication,
      ImportPreflightResponse.fromJson,
    );
  }

  /// `POST .../{batchId}/mapping` — freezes the explicit per-AI mapping.
  @override
  Future<ImportMappingResponse> freezeMapping(
    String batchId, {
    required Map<String, Map<String, Object?>> aiMapping,
    bool retryAuthentication = true,
  }) {
    if (batchId.isEmpty || aiMapping.isEmpty || aiMapping.length > 1000) {
      throw ArgumentError('导入映射参数无效');
    }
    for (final entry in aiMapping.entries) {
      final source = entry.key;
      final choice = entry.value;
      final target = choice['targetAiProfileId'];
      final create = choice['create'];
      final hasTarget = target is String && target.isNotEmpty;
      final hasCreate = create == true;
      if (source.isEmpty ||
          source.length > 256 ||
          choice.length != 1 ||
          hasTarget == hasCreate ||
          (target != null && target is! String)) {
        throw ArgumentError('导入映射参数无效');
      }
    }
    return _post(
      _importBatchRoute(Routes.lifecycleImportPackageMapping, batchId),
      {'aiMapping': aiMapping},
      retryAuthentication,
      ImportMappingResponse.fromJson,
    );
  }

  /// `POST .../{batchId}/commit` — publishes the batch. Repeating a published
  /// batch returns the original receipt.
  @override
  Future<ImportCommitResponse> commitPackage(
    String batchId, {
    bool retryAuthentication = true,
  }) {
    if (batchId.isEmpty) throw ArgumentError('导入批次参数无效');
    return _post(
      _importBatchRoute(Routes.lifecycleImportPackageCommit, batchId),
      null,
      retryAuthentication,
      ImportCommitResponse.fromJson,
    );
  }

  /// `GET .../{batchId}` — batch state, failure reason and receipt presence.
  @override
  Future<ImportBatchStatus> getImportBatch(
    String batchId, {
    bool retryAuthentication = true,
  }) {
    if (batchId.isEmpty) throw ArgumentError('导入批次参数无效');
    return _read(
      _importBatchRoute(Routes.lifecycleImportPackage, batchId),
      retryAuthentication,
      ImportBatchStatus.fromJson,
    );
  }

  Future<T> _post<T>(
    String path,
    Map<String, Object?>? body,
    bool retryAuthentication,
    T Function(Map<String, Object?>) parse,
  ) async {
    try {
      final json = await connection.request(
        'POST',
        path,
        body: body,
        retryAuthentication: retryAuthentication,
      );
      return parse(json);
    } on FormatException {
      throw const FormatException('Lifecycle 响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  Future<T> _read<T>(
    String path,
    bool retryAuthentication,
    T Function(Map<String, Object?>) parse,
  ) async {
    try {
      final json = await connection.request(
        'GET',
        path,
        retryAuthentication: retryAuthentication,
      );
      return parse(json);
    } on FormatException {
      // Never echo malformed upstream text or parser source.
      throw const FormatException('Lifecycle 响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}
