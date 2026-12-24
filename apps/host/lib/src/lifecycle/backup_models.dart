/// R3/E2 备份域模型与端口（FR-64）。
///
/// 只含数据结构与跨模块端口；不依赖 composition、world、messages 等模块
/// （架构门禁：lifecycle 只允许依赖 storage/audit/references/security 等共享层）。
///
/// 严格键 JSON：`fromJson` 拒绝未知键与缺键，避免版本漂移时静默丢字段。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// ISO-8601 UTC 微秒时间（与 `attachment_reclaim.dart` 同一口径）。
String backupIso(DateTime value) {
  final u = value.toUtc();
  String p(int v, int w) => v.toString().padLeft(w, '0');
  final micros = u.millisecond * 1000 + u.microsecond;
  return '${p(u.year, 4)}-${p(u.month, 2)}-${p(u.day, 2)}'
      'T${p(u.hour, 2)}:${p(u.minute, 2)}:${p(u.second, 2)}'
      '.${p(micros, 6)}Z';
}

DateTime parseBackupIso(String raw) => DateTime.parse(raw).toUtc();

void _expectKeys(Map<String, Object?> json, Set<String> keys, String label) {
  for (final key in json.keys) {
    if (!keys.contains(key)) {
      throw FormatException('$label: unexpected key "$key"');
    }
  }
  for (final key in keys) {
    if (!json.containsKey(key)) {
      throw FormatException('$label: missing key "$key"');
    }
  }
}

Map<String, Object?> _map(Object? value, String label) {
  if (value is Map) return value.cast<String, Object?>();
  throw FormatException('$label: expected object');
}

List<Object?> _list(Object? value, String label) {
  if (value is List) return value;
  throw FormatException('$label: expected array');
}

String _string(Object? value, String label) {
  if (value is String) return value;
  throw FormatException('$label: expected string');
}

int _int(Object? value, String label) {
  if (value is int) return value;
  throw FormatException('$label: expected integer');
}

bool _bool(Object? value, String label) {
  if (value is bool) return value;
  throw FormatException('$label: expected boolean');
}

String? _nullableString(Object? value, String label) {
  if (value == null || value is String) return value as String?;
  throw FormatException('$label: expected string or null');
}

/// 快照台账状态。`created` 仅表示密文已落盘，**不是**轮转前置条件。
enum BackupState { created, verified, failed }

/// 备份副本位置。
enum BackupTarget { local, remote }

/// 隔离恢复/验证结果（由注入的 [BackupVerifyPort] 返回）。
enum RestoreOutcome { verified, pendingVerification, failed }

// ---------------------------------------------------------------------------
// Media manifest
// ---------------------------------------------------------------------------

/// 清单中的一个媒体对象（附件或已上传 VRM 模型）。
class BackupMediaEntry {
  const BackupMediaEntry({
    required this.kind,
    required this.id,
    required this.member,
    required this.storagePath,
    required this.ownerId,
    required this.size,
    required this.sha256,
    this.backupExcluded = false,
  });

  /// `attachment` 或 `vrm`。
  final String kind;

  /// 附件 id；VRM 为 `ownerId/assetId`。
  final String id;

  /// tar 成员名（生成的，不取自任何归档）。
  final String member;

  /// 媒体根下的相对路径（`<mediaDir>/<storagePath>` 或 `<vrmDir>/<storagePath>`）。
  final String storagePath;
  final String ownerId;
  final int size;

  /// 实际字节的 SHA-256（读取时重算）。
  final String sha256;

  /// VRM 索引行的 `backup_excluded` 标志（仅信息性；默认策略仍备份已上传模型）。
  final bool backupExcluded;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'id': id,
    'member': member,
    'storagePath': storagePath,
    'ownerId': ownerId,
    'size': size,
    'sha256': sha256,
    'backupExcluded': backupExcluded,
  };

  factory BackupMediaEntry.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {
      'kind',
      'id',
      'member',
      'storagePath',
      'ownerId',
      'size',
      'sha256',
      'backupExcluded',
    }, 'mediaEntry');
    return BackupMediaEntry(
      kind: _string(json['kind'], 'mediaEntry.kind'),
      id: _string(json['id'], 'mediaEntry.id'),
      member: _string(json['member'], 'mediaEntry.member'),
      storagePath: _string(json['storagePath'], 'mediaEntry.storagePath'),
      ownerId: _string(json['ownerId'], 'mediaEntry.ownerId'),
      size: _int(json['size'], 'mediaEntry.size'),
      sha256: _string(json['sha256'], 'mediaEntry.sha256'),
      backupExcluded: _bool(json['backupExcluded'], 'mediaEntry.backupExcluded'),
    );
  }
}

/// 清单里记录的缺口（缺失或与索引不一致的媒体对象）。
class BackupMediaGap {
  const BackupMediaGap({
    required this.kind,
    required this.id,
    required this.reason,
  });

  final String kind;
  final String id;

  /// 安全的类别码（如 `blob_missing`、`size_mismatch`、`sha256_mismatch`）。
  final String reason;

  Map<String, Object?> toJson() => {'kind': kind, 'id': id, 'reason': reason};

  factory BackupMediaGap.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {'kind', 'id', 'reason'}, 'mediaGap');
    return BackupMediaGap(
      kind: _string(json['kind'], 'mediaGap.kind'),
      id: _string(json['id'], 'mediaGap.id'),
      reason: _string(json['reason'], 'mediaGap.reason'),
    );
  }
}

/// 同一时点的媒体清单：逐对象大小 + 摘要、按域计数、缺失/不一致列表。
class BackupManifest {
  const BackupManifest({
    required this.schemaVersion,
    required this.snapshotId,
    required this.createdAt,
    required this.entries,
    required this.missing,
    required this.mismatch,
    required this.counts,
    required this.contentRefCounts,
    required this.manifestSha256,
    this.keyMemberIncluded = false,
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final String snapshotId;
  final DateTime createdAt;

  /// 排序后（kind, id）的条目；仅含已捕获字节的对象。
  final List<BackupMediaEntry> entries;

  /// 索引存在但字节缺失（未进 tar）的对象。
  final List<BackupMediaGap> missing;

  /// 字节与索引不一致的对象（快照 fail-closed，不发布）。
  final List<BackupMediaGap> mismatch;

  /// 按域计数：`attachments`、`vrmAssets`、`attachment.<kind>`、`vrmBackedUp` 等。
  final Map<String, int> counts;

  /// `content_refs` 各状态计数（`active` 等）。
  final Map<String, int> contentRefCounts;

  /// 清单自身摘要（覆盖除本字段外的全部内容）。
  final String manifestSha256;

  /// 归档是否包含受保护的 KEK 成员（`host.sqlite.kek`）。
  final bool keyMemberIncluded;

  /// 计算清单摘要：覆盖确定性排序后的全部清单字段。
  static String computeDigest({
    required String snapshotId,
    required DateTime createdAt,
    required List<BackupMediaEntry> entries,
    required List<BackupMediaGap> missing,
    required List<BackupMediaGap> mismatch,
    required Map<String, int> counts,
    required Map<String, int> contentRefCounts,
    bool keyMemberIncluded = false,
  }) {
    final sortedEntries = [...entries]
      ..sort((a, b) {
        final byKind = a.kind.compareTo(b.kind);
        return byKind != 0 ? byKind : a.id.compareTo(b.id);
      });
    final sortedMissing = [...missing]..sort((a, b) => a.id.compareTo(b.id));
    final sortedMismatch = [...mismatch]..sort((a, b) => a.id.compareTo(b.id));
    final payload = <String, Object?>{
      'schemaVersion': currentSchemaVersion,
      'snapshotId': snapshotId,
      'createdAt': backupIso(createdAt),
      'entries': [for (final e in sortedEntries) e.toJson()],
      'missing': [for (final m in sortedMissing) m.toJson()],
      'mismatch': [for (final m in sortedMismatch) m.toJson()],
      'counts': _sortedIntMap(counts),
      'contentRefCounts': _sortedIntMap(contentRefCounts),
      'keyMemberIncluded': keyMemberIncluded,
    };
    return _sha256Hex(utf8.encode(jsonEncode(payload)));
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': schemaVersion,
    'snapshotId': snapshotId,
    'createdAt': backupIso(createdAt),
    'entries': [for (final e in entries) e.toJson()],
    'missing': [for (final m in missing) m.toJson()],
    'mismatch': [for (final m in mismatch) m.toJson()],
    'counts': _sortedIntMap(counts),
    'contentRefCounts': _sortedIntMap(contentRefCounts),
    'keyMemberIncluded': keyMemberIncluded,
    'manifestSha256': manifestSha256,
  };

  factory BackupManifest.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {
      'schemaVersion',
      'snapshotId',
      'createdAt',
      'entries',
      'missing',
      'mismatch',
      'counts',
      'contentRefCounts',
      'keyMemberIncluded',
      'manifestSha256',
    }, 'manifest');
    final version = _int(json['schemaVersion'], 'manifest.schemaVersion');
    if (version != currentSchemaVersion) {
      throw FormatException('manifest: unsupported schemaVersion $version');
    }
    final snapshotId = _string(json['snapshotId'], 'manifest.snapshotId');
    final createdAt = parseBackupIso(
      _string(json['createdAt'], 'manifest.createdAt'),
    );
    final entries = [
      for (final raw in _list(json['entries'], 'manifest.entries'))
        BackupMediaEntry.fromJson(_map(raw, 'manifest.entries[]')),
    ];
    final missing = [
      for (final raw in _list(json['missing'], 'manifest.missing'))
        BackupMediaGap.fromJson(_map(raw, 'manifest.missing[]')),
    ];
    final mismatch = [
      for (final raw in _list(json['mismatch'], 'manifest.mismatch'))
        BackupMediaGap.fromJson(_map(raw, 'manifest.mismatch[]')),
    ];
    final counts = _intMap(json['counts'], 'manifest.counts');
    final contentRefCounts = _intMap(
      json['contentRefCounts'],
      'manifest.contentRefCounts',
    );
    final keyMemberIncluded = _bool(
      json['keyMemberIncluded'],
      'manifest.keyMemberIncluded',
    );
    final digest = _string(json['manifestSha256'], 'manifest.manifestSha256');
    final expected = computeDigest(
      snapshotId: snapshotId,
      createdAt: createdAt,
      entries: entries,
      missing: missing,
      mismatch: mismatch,
      counts: counts,
      contentRefCounts: contentRefCounts,
      keyMemberIncluded: keyMemberIncluded,
    );
    if (digest != expected) {
      throw const FormatException('manifest: digest mismatch');
    }
    return BackupManifest(
      schemaVersion: version,
      snapshotId: snapshotId,
      createdAt: createdAt,
      entries: List.unmodifiable(entries),
      missing: List.unmodifiable(missing),
      mismatch: List.unmodifiable(mismatch),
      counts: Map.unmodifiable(counts),
      contentRefCounts: Map.unmodifiable(contentRefCounts),
      manifestSha256: digest,
      keyMemberIncluded: keyMemberIncluded,
    );
  }

  /// 台账 `manifest_json`：计数 + 摘要，不含条目内容。
  Map<String, Object?> summaryJson() => {
    'schemaVersion': schemaVersion,
    'manifestSha256': manifestSha256,
    'keyMemberIncluded': keyMemberIncluded,
    'counts': _sortedIntMap(counts),
    'contentRefCounts': _sortedIntMap(contentRefCounts),
    'missingCount': missing.length,
    'mismatchCount': mismatch.length,
    'missing': [for (final m in missing) m.toJson()],
    'mismatch': [for (final m in mismatch) m.toJson()],
  };
}

/// 快照台账行（`backup_snapshots`）。
class BackupSnapshot {
  const BackupSnapshot({
    required this.id,
    required this.createdAt,
    required this.dbSha256,
    required this.tarSha256,
    required this.ageSha256,
    required this.manifestJson,
    required this.target,
    required this.evidenceSeq,
    required this.state,
    required this.remoteVerified,
    required this.path,
    this.failureReason,
    this.rotatedAt,
  });

  final String id;
  final DateTime createdAt;
  final String dbSha256;
  final String tarSha256;
  final String ageSha256;
  final Map<String, Object?> manifestJson;
  final BackupTarget target;

  /// 快照包含的证据 outbox 最大序号（独立证据日志必须 >= 它才能恢复）。
  final int evidenceSeq;
  final BackupState state;
  final String? failureReason;
  final bool remoteVerified;

  /// 本地密文归档路径（仅 `.tar.age`，绝无明文）。
  final String path;

  /// 轮转完成时间；非空表示该快照已从本地+远端轮转清除（台账保留作审计）。
  final DateTime? rotatedAt;

  BackupSnapshot copyWith({
    BackupState? state,
    String? failureReason,
    bool clearFailure = false,
    bool? remoteVerified,
    DateTime? rotatedAt,
  }) => BackupSnapshot(
    id: id,
    createdAt: createdAt,
    dbSha256: dbSha256,
    tarSha256: tarSha256,
    ageSha256: ageSha256,
    manifestJson: manifestJson,
    target: target,
    evidenceSeq: evidenceSeq,
    state: state ?? this.state,
    failureReason: clearFailure ? null : (failureReason ?? this.failureReason),
    remoteVerified: remoteVerified ?? this.remoteVerified,
    path: path,
    rotatedAt: rotatedAt ?? this.rotatedAt,
  );

  Map<String, Object?> toRow() => {
    'id': id,
    'created_at': backupIso(createdAt),
    'db_sha256': dbSha256,
    'tar_sha256': tarSha256,
    'age_sha256': ageSha256,
    'manifest_json': jsonEncode(manifestJson),
    'target': target.name,
    'evidence_seq': evidenceSeq,
    'state': state.name,
    'failure_reason': failureReason,
    'remote_verified': remoteVerified ? 1 : 0,
    'path': path,
    'rotated_at': rotatedAt == null ? null : backupIso(rotatedAt!),
  };

  factory BackupSnapshot.fromRow(Map<String, Object?> row) {
    final targetName = row['target']! as String;
    final stateName = row['state']! as String;
    final manifestRaw = row['manifest_json'];
    return BackupSnapshot(
      id: row['id']! as String,
      createdAt: parseBackupIso(row['created_at']! as String),
      dbSha256: row['db_sha256']! as String,
      tarSha256: row['tar_sha256']! as String,
      ageSha256: row['age_sha256']! as String,
      manifestJson: manifestRaw is String
          ? (jsonDecode(manifestRaw) as Map).cast<String, Object?>()
          : const {},
      target: BackupTarget.values.firstWhere(
        (value) => value.name == targetName,
        orElse: () => BackupTarget.local,
      ),
      evidenceSeq: (row['evidence_seq']! as num).toInt(),
      state: BackupState.values.firstWhere(
        (value) => value.name == stateName,
        orElse: () => BackupState.failed,
      ),
      failureReason: row['failure_reason'] as String?,
      remoteVerified: ((row['remote_verified'] as num?) ?? 0) != 0,
      path: row['path']! as String,
      rotatedAt: row['rotated_at'] == null
          ? null
          : parseBackupIso(row['rotated_at']! as String),
    );
  }
}

// ---------------------------------------------------------------------------
// Rotation
// ---------------------------------------------------------------------------

/// 被轮转删除的一个快照（本地/远端分别记录）。
class BackupRemovedSnapshot {
  const BackupRemovedSnapshot({
    required this.id,
    required this.createdAt,
    required this.reasons,
    required this.localRemoved,
    required this.remoteRemoved,
  });

  final String id;
  final DateTime createdAt;

  /// `retention`（超过保留期）或 `departure`（AC-15 离开到期清理）。
  final List<String> reasons;
  final bool localRemoved;
  final bool remoteRemoved;

  Map<String, Object?> toJson() => {
    'id': id,
    'createdAt': backupIso(createdAt),
    'reasons': reasons,
    'localRemoved': localRemoved,
    'remoteRemoved': remoteRemoved,
  };

  factory BackupRemovedSnapshot.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {
      'id',
      'createdAt',
      'reasons',
      'localRemoved',
      'remoteRemoved',
    }, 'removedSnapshot');
    return BackupRemovedSnapshot(
      id: _string(json['id'], 'removedSnapshot.id'),
      createdAt: parseBackupIso(
        _string(json['createdAt'], 'removedSnapshot.createdAt'),
      ),
      reasons: [
        for (final raw in _list(json['reasons'], 'removedSnapshot.reasons'))
          _string(raw, 'removedSnapshot.reasons[]'),
      ],
      localRemoved: _bool(
        json['localRemoved'],
        'removedSnapshot.localRemoved',
      ),
      remoteRemoved: _bool(
        json['remoteRemoved'],
        'removedSnapshot.remoteRemoved',
      ),
    );
  }
}

/// 删除失败项（真实原因，绝不吞掉）。
class BackupRemovalFailure {
  const BackupRemovalFailure({
    required this.id,
    required this.target,
    required this.reason,
  });

  final String id;

  /// `local` 或 `remote`。
  final String target;
  final String reason;

  Map<String, Object?> toJson() => {
    'id': id,
    'target': target,
    'reason': reason,
  };

  factory BackupRemovalFailure.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {'id', 'target', 'reason'}, 'removalFailure');
    return BackupRemovalFailure(
      id: _string(json['id'], 'removalFailure.id'),
      target: _string(json['target'], 'removalFailure.target'),
      reason: _string(json['reason'], 'removalFailure.reason'),
    );
  }
}

/// 一次轮转的台账（`backup_rotations`）。
class BackupRotationRun {
  const BackupRotationRun({
    required this.id,
    required this.ranAt,
    required this.verifiedSnapshotId,
    required this.removed,
    required this.failures,
    required this.keptIds,
    required this.departedPurged,
  });

  final String id;
  final DateTime ranAt;

  /// 作为轮转前置证明的最新已验证快照。
  final String verifiedSnapshotId;
  final List<BackupRemovedSnapshot> removed;
  final List<BackupRemovalFailure> failures;
  final List<String> keptIds;

  /// AC-15 证据：accountId → 被清除的快照 id 列表（可为空列表）。
  final Map<String, List<String>> departedPurged;

  Map<String, Object?> removedJson() => {
    'removed': [for (final r in removed) r.toJson()],
    'failed': [for (final f in failures) f.toJson()],
  };

  Map<String, Object?> keptJson() => {
    'ids': keptIds,
    'newestVerified': verifiedSnapshotId,
  };

  Map<String, Object?> departedPurgedJson() => departedPurged;

  Map<String, Object?> toRow() => {
    'id': id,
    'ran_at': backupIso(ranAt),
    'verified_snapshot_id': verifiedSnapshotId,
    'removed_json': jsonEncode(removedJson()),
    'kept_json': jsonEncode(keptJson()),
    'departed_purged_json': jsonEncode(departedPurgedJson()),
  };

  factory BackupRotationRun.fromRow(Map<String, Object?> row) {
    final removed = _map(
      jsonDecode(row['removed_json']! as String),
      'rotation.removed_json',
    );
    final kept = _map(
      jsonDecode(row['kept_json']! as String),
      'rotation.kept_json',
    );
    final departed = _map(
      jsonDecode(row['departed_purged_json']! as String),
      'rotation.departed_purged_json',
    );
    return BackupRotationRun(
      id: row['id']! as String,
      ranAt: parseBackupIso(row['ran_at']! as String),
      verifiedSnapshotId: row['verified_snapshot_id']! as String,
      removed: [
        for (final raw in _list(removed['removed'], 'removed_json.removed'))
          BackupRemovedSnapshot.fromJson(_map(raw, 'removed_json.removed[]')),
      ],
      failures: [
        for (final raw in _list(removed['failed'], 'removed_json.failed'))
          BackupRemovalFailure.fromJson(_map(raw, 'removed_json.failed[]')),
      ],
      keptIds: [
        for (final raw in _list(kept['ids'], 'kept_json.ids'))
          _string(raw, 'kept_json.ids[]'),
      ],
      departedPurged: {
        for (final entry in departed.entries)
          entry.key: [
            for (final raw in _list(entry.value, 'departed_purged_json[]'))
              _string(raw, 'departed_purged_json[]'),
          ],
      },
    );
  }
}

/// 每日快照运行报告（路由/运维状态用）。
class BackupSnapshotRunReport {
  const BackupSnapshotRunReport({
    required this.noop,
    this.snapshot,
    this.failureReason,
    this.verifyReport,
    this.sameVolumeOverride = false,
  });

  /// 当天已有 verified 快照（或备份被禁用）→ 本次未产生新归档。
  final bool noop;
  final BackupSnapshot? snapshot;

  /// 真实失败类别码；成功/无操作时为 null。
  final String? failureReason;
  final RestoreVerifyReport? verifyReport;

  /// 同卷覆盖是否被使用（写入台账 manifest_json，可审计）。
  final bool sameVolumeOverride;

  BackupState? get state => snapshot?.state;
  bool get verified => snapshot?.state == BackupState.verified;

  Map<String, Object?> toJson() => {
    'noop': noop,
    'state': snapshot?.state.name,
    'snapshotId': snapshot?.id,
    'evidenceSeq': snapshot?.evidenceSeq,
    'remoteVerified': snapshot?.remoteVerified ?? false,
    'failureReason': failureReason,
    'sameVolumeOverride': sameVolumeOverride,
    'verify': verifyReport?.toJson(),
  };
}

/// 轮转报告。
class BackupRotationReport {
  const BackupRotationReport({
    required this.retentionDays,
    required this.keptIds,
    required this.removedIds,
    required this.departedPurged,
    required this.failures,
    this.newestVerifiedId,
    this.abortReason,
    this.noop = false,
    this.run,
    this.evidencePruned = 0,
    this.evidencePruneError,
  });

  final int retentionDays;
  final String? newestVerifiedId;

  /// 非空表示整次轮转被拒绝/中止（未再继续删除）。
  final String? abortReason;
  final bool noop;
  final List<String> keptIds;
  final List<String> removedIds;
  final Map<String, List<String>> departedPurged;
  final List<BackupRemovalFailure> failures;
  final BackupRotationRun? run;
  final int evidencePruned;
  final String? evidencePruneError;

  bool get aborted => abortReason != null;
  bool get ok => abortReason == null && failures.isEmpty;

  Map<String, Object?> toJson() => {
    'retentionDays': retentionDays,
    'newestVerifiedId': newestVerifiedId,
    'aborted': abortReason,
    'noop': noop,
    'keptIds': keptIds,
    'removedIds': removedIds,
    'departedPurged': departedPurged,
    'failures': [for (final f in failures) f.toJson()],
    'runId': run?.id,
    'evidencePruned': evidencePruned,
    'evidencePruneError': evidencePruneError,
  };
}

// ---------------------------------------------------------------------------
// Restore / verify (owned by the injected restore port; models shared here)
// ---------------------------------------------------------------------------

/// 隔离恢复/验证的一个步骤结果。
class RestoreStepResult {
  const RestoreStepResult({
    required this.step,
    required this.ok,
    this.detail,
  });

  /// 步骤名（如 `digest`、`decrypt`、`integrity`、`foreignKeys`、`media`、
  /// `evidence`、`replay`、`gate`）。
  final String step;
  final bool ok;
  final String? detail;

  Map<String, Object?> toJson() => {
    'step': step,
    'ok': ok,
    'detail': detail,
  };

  factory RestoreStepResult.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {'step', 'ok', 'detail'}, 'restoreStep');
    return RestoreStepResult(
      step: _string(json['step'], 'restoreStep.step'),
      ok: _bool(json['ok'], 'restoreStep.ok'),
      detail: _nullableString(json['detail'], 'restoreStep.detail'),
    );
  }
}

/// 隔离恢复/验证报告（严格键 JSON，可写入 `backup_drill_runs.report_json`）。
class RestoreVerifyReport {
  const RestoreVerifyReport({
    required this.archiveSha256,
    required this.snapshotId,
    required this.evidenceSeq,
    required this.outcome,
    required this.steps,
    this.evidenceHeadSeq,
    this.failureReason,
    this.mediaMissing = const [],
  });

  final String archiveSha256;
  final String snapshotId;

  /// 快照声明的证据序号（必须由独立证据日志覆盖）。
  final int evidenceSeq;
  final int? evidenceHeadSeq;
  final RestoreOutcome outcome;
  final List<RestoreStepResult> steps;
  final String? failureReason;

  /// 媒体缺失项（`kind:id`），不影响通过时可为空。
  final List<String> mediaMissing;

  Map<String, Object?> toJson() => {
    'archiveSha256': archiveSha256,
    'snapshotId': snapshotId,
    'evidenceSeq': evidenceSeq,
    'evidenceHeadSeq': evidenceHeadSeq,
    'outcome': outcome.name,
    'failureReason': failureReason,
    'mediaMissing': mediaMissing,
    'steps': [for (final s in steps) s.toJson()],
  };

  factory RestoreVerifyReport.fromJson(Map<String, Object?> json) {
    _expectKeys(json, {
      'archiveSha256',
      'snapshotId',
      'evidenceSeq',
      'evidenceHeadSeq',
      'outcome',
      'failureReason',
      'mediaMissing',
      'steps',
    }, 'restoreVerifyReport');
    final outcomeName = _string(json['outcome'], 'restoreVerifyReport.outcome');
    final outcome = RestoreOutcome.values.firstWhere(
      (value) => value.name == outcomeName,
      orElse: () => throw FormatException(
        'restoreVerifyReport: unknown outcome "$outcomeName"',
      ),
    );
    final head = json['evidenceHeadSeq'];
    if (head != null && head is! int) {
      throw const FormatException('restoreVerifyReport.evidenceHeadSeq');
    }
    return RestoreVerifyReport(
      archiveSha256: _string(
        json['archiveSha256'],
        'restoreVerifyReport.archiveSha256',
      ),
      snapshotId: _string(json['snapshotId'], 'restoreVerifyReport.snapshotId'),
      evidenceSeq: _int(json['evidenceSeq'], 'restoreVerifyReport.evidenceSeq'),
      evidenceHeadSeq: head as int?,
      outcome: outcome,
      failureReason: _nullableString(
        json['failureReason'],
        'restoreVerifyReport.failureReason',
      ),
      mediaMissing: [
        for (final raw in _list(
          json['mediaMissing'],
          'restoreVerifyReport.mediaMissing',
        ))
          _string(raw, 'restoreVerifyReport.mediaMissing[]'),
      ],
      steps: [
        for (final raw in _list(json['steps'], 'restoreVerifyReport.steps'))
          RestoreStepResult.fromJson(_map(raw, 'restoreVerifyReport.steps[]')),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Ports
// ---------------------------------------------------------------------------

/// 注入的隔离验证端口（由 E2 恢复/演练实现提供；快照步骤 6 与轮转复用）。
abstract interface class BackupVerifyPort {
  Future<RestoreVerifyReport> verify(BackupVerifyRequest request);
}

/// 隔离验证请求。
class BackupVerifyRequest {
  const BackupVerifyRequest({
    required this.archivePath,
    required this.expectedSha256,
    required this.snapshotId,
    required this.evidenceSeq,
    required this.workDir,
  });

  /// 已发布/暂存的 `.tar.age` 路径。
  final String archivePath;

  /// 期望的密文 SHA-256（在磁盘上重算后必须相等）。
  final String expectedSha256;
  final String snapshotId;
  final int evidenceSeq;

  /// 隔离工作目录（必须不存在或为空；由实现创建并守卫）。
  final String workDir;
}

/// 证据同步结果。
class BackupEvidenceSyncStatus {
  const BackupEvidenceSyncStatus({
    required this.ok,
    required this.syncedSeq,
    required this.maxSeq,
    this.reason,
  });

  final bool ok;
  final int syncedSeq;
  final int maxSeq;
  final String? reason;
}

/// 证据同步端口（证据外发箱 → 独立证据日志）。快照步骤 0 调用。
abstract interface class BackupEvidenceSyncPort {
  Future<BackupEvidenceSyncStatus> sync({Duration timeout});
}

/// 证据保留裁剪端口（独立证据日志实现）。
abstract interface class BackupEvidencePrunePort {
  /// 仅当所有 `evidence_seq < entry.seq` 的快照都已轮转出时，裁剪可安全移除的
  /// 条目；返回实际移除的条目数。
  ///
  /// 约定：`seq >= 0` 时表示幸存快照的最小 `evidence_seq`，可裁剪
  /// `entry.seq <= seq` 的条目（仍被任何幸存快照依赖、即 `entry.seq > S.evidence_seq`
  /// 的条目必须保留）；`seq < 0` 表示没有任何幸存快照，全部条目可裁剪。
  Future<int> pruneBefore(int seq);
}

/// A4 持有端口：在读取媒体字节之前冻结回收（实现映射到 A4 持有表）。
abstract interface class BackupHoldPort {
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  });

  /// 释放某个持有者实例登记的全部持有。
  Future<void> releaseAll(String holderId);
}

/// 存储卷身份端口（第二物理磁盘守卫）；同一卷必须返回相同 id。
abstract interface class BackupVolumeProbe {
  String volumeIdOf(String path);
}

/// 只读快照查询（对同一时点库的查询）。
abstract interface class BackupSnapshotReader {
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]);
}

String _sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

Map<String, int> _sortedIntMap(Map<String, int> source) {
  final keys = source.keys.toList()..sort();
  return {for (final key in keys) key: source[key]!};
}

Map<String, int> _intMap(Object? value, String label) {
  final map = _map(value, label);
  return {
    for (final entry in map.entries)
      entry.key: _int(entry.value, '$label.${entry.key}'),
  };
}
