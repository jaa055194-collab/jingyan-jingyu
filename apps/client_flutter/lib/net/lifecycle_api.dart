import 'dart:async';
import 'dart:io';

import 'dart:convert';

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
    if (!json.keys.every(keys.contains) ||
        json.length != keys.length) {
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
    const base = {
      'usedBytes',
      'quotaBytes',
      'diskFreeBytes',
      'diskTotalBytes',
    };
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
    final legacy = json.length == base.length &&
        json.keys.every(base.contains);
    final full = json.length == extended.length &&
        json.keys.every(extended.contains);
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
    const extended = {
      'dayKey',
      'remindSoon',
      'expiring',
      'totalHeld',
      'items',
    };
    final legacy = json.length == base.length &&
        json.keys.every(base.contains);
    final full = json.length == extended.length &&
        json.keys.every(extended.contains);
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

/// Typed GET-only adapter for the merged host lifecycle read routes.
///
/// Only [Routes.lifecycleQuota] and [Routes.lifecycleDepartureSurvey] are
/// read-only today; upload/export/import/departure mutations are intentionally
/// not exposed. Existing [HostConnection] bounded 401 renewal is retained. No
/// UI, secret, discovery, other module or write behavior is added.
class LifecycleApi {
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
