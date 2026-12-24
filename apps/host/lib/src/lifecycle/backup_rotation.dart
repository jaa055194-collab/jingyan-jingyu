/// R3/E2 备份轮转（FR-64 / AC-15）。
///
/// 语义（fail-closed）：
/// 1. **先验证最新快照再轮转**：现存快照中最新的一条必须 `verified`，且其
///    本地密文 `age_sha256` 在磁盘上重算一致；启用远端时还要求远端副本回读
///    摘要一致；可选 `reverifyNewest` 通过注入的隔离验证端口重新验证。任一
///    不满足 → 整次轮转中止、不删除任何东西（D5 / F6）。最新快照是 `failed`
///    或摘要被篡改时把真实原因写回台账（`newest_not_verified` /
///    `newest_digest_mismatch` 等），下一次每日快照可重新产生 verified 归档。
/// 2. **30 天保留**：删除 `created_at < now - retentionDays` 的本地+远端快照，
///    但永不删除最新已验证快照 S（即使 S 本身超过 30 天）。
/// 3. **AC-15 离开到期清理**：对 `departure_ledger.rotation_due_at <= now` 的
///    离开记录，删除**所有** `created_at < departed_at` 的快照（本地+远端，
///    包含 S；即使删完为零个也照常标记），随后把
///    `deletion_receipts.retention_state='rotated'`、
///    `departure_jobs.retention_state='rotated'`、
///    `departure_ledger.state='done'`，并把 accountId → 已清除快照 id 列表写入
///    `backup_rotations.departed_purged_json`。
/// 4. **证据保留**：独立证据日志不随 30 天规则删除；仅当所有 `evidence_seq <
///    seq` 的快照都已轮转出后，才通过注入的裁剪端口 `pruneBefore(minEvidenceSeq)`
///    裁剪（无幸存快照时传 0）。裁剪失败只记入报告，不撤销已完成的删除。
/// 5. 每次真正执行的轮转写一行 `backup_rotations`（含每次删除与失败的真实
///    记录）；已轮转出的快照在 `backup_snapshots.rotated_at` 标记，重跑幂等。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'backup_config.dart';
import 'backup_models.dart';
import 'backup_remote_sink.dart';

/// 一次离开到期项。
class DueDeparture {
  const DueDeparture({
    required this.accountId,
    required this.departedAt,
    required this.dueAt,
  });

  final String accountId;
  final DateTime departedAt;
  final DateTime dueAt;
}

/// 轮转服务。
class BackupRotationService {
  BackupRotationService({
    required Database database,
    required BackupConfig config,
    Clock clock = const SystemClock(),
    BackupRemoteSink? remote,
    BackupEvidencePrunePort? evidencePrune,
    BackupVerifyPort? verify,
    bool reverifyNewest = false,
    String? stagingRoot,
    Random? random,
  }) : _database = database,
       _config = config,
       _clock = clock,
       _remote = remote,
       _evidencePrune = evidencePrune,
       _verify = verify,
       _reverifyNewest = reverifyNewest,
       _stagingRoot = stagingRoot,
       _random = random ?? Random.secure();

  final Database _database;
  final BackupConfig _config;
  final Clock _clock;
  final BackupRemoteSink? _remote;
  final BackupEvidencePrunePort? _evidencePrune;
  final BackupVerifyPort? _verify;
  final bool _reverifyNewest;
  final String? _stagingRoot;
  final Random _random;

  /// 执行一次轮转。
  Future<BackupRotationReport> run() async {
    final now = _clock.now().toUtc();
    final retentionDays = _config.retentionDays;
    final cutoff = now.subtract(Duration(days: retentionDays));

    // 超过 24 小时仍未验证的 created 行：真实台账状态改为 failed（可重试）。
    await _database.execute(
      "UPDATE backup_snapshots SET state = 'failed', failure_reason = 'stale_unverified' "
      'WHERE state = ? AND rotated_at IS NULL AND created_at < ?',
      [BackupState.created.name, backupIso(now.subtract(const Duration(hours: 24)))],
    );

    final all = await _liveSnapshots();
    final departureQuery = await _dueDepartures(now, retentionDays);
    if (departureQuery.error != null) {
      return BackupRotationReport(
        retentionDays: retentionDays,
        keptIds: [for (final s in all) s.id],
        removedIds: const [],
        departedPurged: const {},
        failures: const [],
        abortReason: departureQuery.error,
      );
    }
    final due = departureQuery.due;

    // 没有任何现存快照：保留期无可清理；AC-15 到期项仍照常标记（F16）。
    if (all.isEmpty) {
      if (due.isEmpty) {
        return BackupRotationReport(
          retentionDays: retentionDays,
          keptIds: const [],
          removedIds: const [],
          departedPurged: const {},
          failures: const [],
          abortReason: 'no_verified_snapshot',
        );
      }
      final departedPurged = <String, List<String>>{};
      for (final departure in due) {
        departedPurged[departure.accountId] = const [];
        await _markDepartureRotated(departure.accountId, now);
      }
      // 没有任何幸存快照：证据日志不再有更早快照依赖它，可裁剪。
      var pruned = 0;
      String? pruneError;
      if (_evidencePrune != null) {
        try {
          // -1：没有任何幸存快照，证据条目全部可裁剪。
          pruned = await _evidencePrune.pruneBefore(-1);
        } catch (_) {
          pruneError = 'evidence_prune_failed';
        }
      }
      final run = BackupRotationRun(
        id: _newRunId(now),
        ranAt: now,
        verifiedSnapshotId: '',
        removed: const [],
        failures: const [],
        keptIds: const [],
        departedPurged: departedPurged,
      );
      await _insertRotation(run);
      return BackupRotationReport(
        retentionDays: retentionDays,
        keptIds: const [],
        removedIds: const [],
        departedPurged: departedPurged,
        failures: const [],
        run: run,
        evidencePruned: pruned,
        evidencePruneError: pruneError,
      );
    }

    // 1) 先验证最新快照（最新一条必须 verified + 磁盘摘要一致 + 远端一致）。
    final newest = all.first;
    if (newest.state != BackupState.verified) {
      return BackupRotationReport(
        retentionDays: retentionDays,
        keptIds: [for (final s in all) s.id],
        removedIds: const [],
        departedPurged: const {},
        failures: const [],
        abortReason: 'newest_not_verified',
      );
    }
    final digestProblem = await _verifyNewestDigest(newest);
    if (digestProblem != null) {
      await _markFailed(newest.id, digestProblem, remoteVerified: false);
      return BackupRotationReport(
        retentionDays: retentionDays,
        newestVerifiedId: newest.id,
        keptIds: [for (final s in all) s.id],
        removedIds: const [],
        departedPurged: const {},
        failures: const [],
        abortReason: digestProblem,
      );
    }
    final remote = _remote;
    if (remote != null && remote.configured) {
      String? remoteSha;
      try {
        remoteSha = await remote.sha256Of('snapshots/${newest.id}.tar.age');
      } catch (_) {
        remoteSha = null;
      }
      if (remoteSha == null) {
        return BackupRotationReport(
          retentionDays: retentionDays,
          newestVerifiedId: newest.id,
          keptIds: [for (final s in all) s.id],
          removedIds: const [],
          departedPurged: const {},
          failures: const [],
          abortReason: 'remote_missing',
        );
      }
      if (remoteSha != newest.ageSha256) {
        await _markFailed(newest.id, 'remote_digest_mismatch', remoteVerified: false);
        return BackupRotationReport(
          retentionDays: retentionDays,
          newestVerifiedId: newest.id,
          keptIds: [for (final s in all) s.id],
          removedIds: const [],
          departedPurged: const {},
          failures: const [],
          abortReason: 'remote_digest_mismatch',
        );
      }
    }
    if (_verify != null && _reverifyNewest) {
      final reverifyProblem = await _reverify(newest);
      if (reverifyProblem != null) {
        await _markFailed(
          newest.id,
          reverifyProblem,
          remoteVerified: newest.remoteVerified,
        );
        return BackupRotationReport(
          retentionDays: retentionDays,
          newestVerifiedId: newest.id,
          keptIds: [for (final s in all) s.id],
          removedIds: const [],
          departedPurged: const {},
          failures: const [],
          abortReason: 'newest_reverify_failed',
        );
      }
    }

    // 2) 候选：保留期（不含 S）+ AC-15（含 S）。
    final retentionIds = <String>{
      for (final s in all)
        if (s.id != newest.id && s.createdAt.isBefore(cutoff)) s.id,
    };
    final departureReasons = <String, Set<String>>{};
    for (final s in all) {
      for (final departure in due) {
        if (s.createdAt.isBefore(departure.departedAt)) {
          departureReasons.putIfAbsent(s.id, () => <String>{}).add(
            departure.accountId,
          );
        }
      }
    }
    final candidateIds = <String>{...retentionIds, ...departureReasons.keys};
    final candidates =
        all.where((s) => candidateIds.contains(s.id)).toList()
          ..sort((a, b) {
            final byTime = a.createdAt.compareTo(b.createdAt);
            return byTime != 0 ? byTime : a.id.compareTo(b.id);
          });

    // 3) 删除（本地 → 远端；失败立即中止并如实记录）。
    final removed = <BackupRemovedSnapshot>[];
    final failures = <BackupRemovalFailure>[];
    final removedIds = <String>{};
    String? abortReason;
    for (final candidate in candidates) {
      final reasons = <String>[
        if (retentionIds.contains(candidate.id)) 'retention',
        if (departureReasons.containsKey(candidate.id)) 'departure',
      ];
      var failed = false;
      var localRemoved = false;
      var remoteRemoved = false;
      try {
        final file = File(candidate.path);
        if (candidate.path.isNotEmpty && await file.exists()) {
          await file.delete();
        }
        localRemoved = true;
      } on FileSystemException catch (error) {
        failures.add(
          BackupRemovalFailure(
            id: candidate.id,
            target: 'local',
            reason: _ioReason(error),
          ),
        );
        failed = true;
      } catch (_) {
        failures.add(
          BackupRemovalFailure(
            id: candidate.id,
            target: 'local',
            reason: 'delete_failed',
          ),
        );
        failed = true;
      }
      if (!failed && remote != null && remote.configured) {
        try {
          await remote.delete('snapshots/${candidate.id}.tar.age');
          remoteRemoved = true;
        } catch (_) {
          failures.add(
            BackupRemovalFailure(
              id: candidate.id,
              target: 'remote',
              reason: 'remote_delete_failed',
            ),
          );
          failed = true;
        }
      }
      if (failed) {
        abortReason = 'delete_failed';
        break;
      }
      removed.add(
        BackupRemovedSnapshot(
          id: candidate.id,
          createdAt: candidate.createdAt,
          reasons: reasons,
          localRemoved: localRemoved,
          remoteRemoved: remoteRemoved,
        ),
      );
      removedIds.add(candidate.id);
    }
    if (removedIds.isNotEmpty) {
      await _database.transaction((tx) async {
        for (final id in removedIds) {
          await tx.execute(
            'UPDATE backup_snapshots SET rotated_at = ? WHERE id = ?',
            [backupIso(now), id],
          );
        }
      });
    }

    // 4) AC-15：到期离开记录；该账号所有 departed_at 之前的快照都已清除才标记。
    final survivors = all.where((s) => !removedIds.contains(s.id)).toList();
    final departedPurged = <String, List<String>>{};
    for (final departure in due) {
      final remaining = survivors
          .where((s) => s.createdAt.isBefore(departure.departedAt))
          .toList();
      departedPurged[departure.accountId] = [
        for (final item in removed)
          if (item.createdAt.isBefore(departure.departedAt)) item.id,
      ];
      if (remaining.isEmpty) {
        await _markDepartureRotated(departure.accountId, now);
      }
    }

    // 5) 证据保留：只在所有更早快照都已轮转出后裁剪。
    var evidencePruned = 0;
    String? evidencePruneError;
    final prune = _evidencePrune;
    if (prune != null) {
      // 幸存快照的最小 evidence_seq：条目 seq <= 该值才可能已不被任何幸存
      // 快照依赖（entry.seq > S.evidence_seq 的条目必须保留）；无幸存者传 -1。
      final minSeq = survivors.isEmpty
          ? -1
          : survivors.map((s) => s.evidenceSeq).reduce(min);
      try {
        evidencePruned = await prune.pruneBefore(minSeq);
      } catch (_) {
        evidencePruneError = 'evidence_prune_failed';
      }
    }

    final run = BackupRotationRun(
      id: _newRunId(now),
      ranAt: now,
      verifiedSnapshotId: newest.id,
      removed: removed,
      failures: failures,
      keptIds: [for (final s in survivors) s.id],
      departedPurged: departedPurged,
    );
    await _insertRotation(run);
    return BackupRotationReport(
      retentionDays: retentionDays,
      newestVerifiedId: newest.id,
      abortReason: abortReason,
      noop: candidates.isEmpty && due.isEmpty,
      keptIds: run.keptIds,
      removedIds: [for (final item in removed) item.id],
      departedPurged: departedPurged,
      failures: failures,
      run: run,
      evidencePruned: evidencePruned,
      evidencePruneError: evidencePruneError,
    );
  }

  // -------------------------------------------------------------------------

  Future<List<BackupSnapshot>> _liveSnapshots() async {
    final rows = await _database.query(
      'SELECT * FROM backup_snapshots WHERE rotated_at IS NULL '
      'ORDER BY created_at DESC, id DESC',
    );
    return [for (final row in rows) BackupSnapshot.fromRow(row)];
  }

  Future<({List<DueDeparture> due, String? error})> _dueDepartures(
    DateTime now,
    int retentionDays,
  ) async {
    final List<Map<String, Object?>> rows;
    try {
      rows = await _database.query(
        'SELECT account_id, departed_at, rotation_due_at FROM departure_ledger '
        'WHERE departed_at IS NOT NULL',
      );
    } catch (_) {
      return (due: const <DueDeparture>[], error: 'departure_ledger_unavailable');
    }
    final due = <DueDeparture>[];
    for (final row in rows) {
      final accountId = row['account_id'] as String?;
      final departedRaw = row['departed_at'] as String?;
      if (accountId == null || departedRaw == null) {
        return (due: const <DueDeparture>[], error: 'departure_ledger_invalid');
      }
      final DateTime departedAt;
      try {
        departedAt = parseBackupIso(departedRaw);
      } catch (_) {
        return (due: const <DueDeparture>[], error: 'departure_ledger_invalid');
      }
      DateTime dueAt;
      final dueRaw = row['rotation_due_at'] as String?;
      if (dueRaw == null) {
        dueAt = departedAt.add(Duration(days: retentionDays));
      } else {
        try {
          dueAt = parseBackupIso(dueRaw);
        } catch (_) {
          return (due: const <DueDeparture>[], error: 'departure_ledger_invalid');
        }
      }
      if (!dueAt.isAfter(now)) {
        due.add(
          DueDeparture(
            accountId: accountId,
            departedAt: departedAt,
            dueAt: dueAt,
          ),
        );
      }
    }
    due.sort((a, b) {
      final byTime = a.dueAt.compareTo(b.dueAt);
      return byTime != 0 ? byTime : a.accountId.compareTo(b.accountId);
    });
    return (due: due, error: null);
  }

  Future<String?> _verifyNewestDigest(BackupSnapshot newest) async {
    final path = newest.path;
    if (path.isEmpty || !path.toLowerCase().endsWith('.tar.age')) {
      return 'newest_archive_invalid';
    }
    final file = File(path);
    if (!await file.exists()) return 'newest_archive_missing';
    final String actual;
    try {
      actual = await _sha256File(file);
    } catch (_) {
      return 'newest_archive_unreadable';
    }
    if (actual != newest.ageSha256) return 'newest_digest_mismatch';
    return null;
  }

  Future<String?> _reverify(BackupSnapshot newest) async {
    final root = _stagingRoot ?? Directory.systemTemp.path;
    Directory? temp;
    try {
      await Directory(root).create(recursive: true);
      temp = await Directory(root).createTemp('jingyu-rotation-verify-');
      final report = await _verify!.verify(
        BackupVerifyRequest(
          archivePath: newest.path,
          expectedSha256: newest.ageSha256,
          snapshotId: newest.id,
          evidenceSeq: newest.evidenceSeq,
          workDir: '${temp.path}/work',
        ),
      );
      if (report.outcome == RestoreOutcome.verified) return null;
      return report.failureReason ?? 'reverify_failed';
    } catch (_) {
      return 'reverify_error';
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _markFailed(
    String id,
    String reason, {
    required bool remoteVerified,
  }) => _database.execute(
    'UPDATE backup_snapshots SET state = ?, failure_reason = ?, '
    'remote_verified = ? WHERE id = ?',
    [BackupState.failed.name, reason, remoteVerified ? 1 : 0, id],
  );

  Future<void> _markDepartureRotated(String accountId, DateTime now) =>
      _database.transaction((tx) async {
        await tx.execute(
          "UPDATE deletion_receipts SET retention_state = 'rotated' "
          'WHERE account_id = ?',
          [accountId],
        );
        await tx.execute(
          "UPDATE departure_jobs SET retention_state = 'rotated', updated_at = ? "
          'WHERE account_id = ?',
          [backupIso(now), accountId],
        );
        await tx.execute(
          "UPDATE departure_ledger SET state = 'done' "
          "WHERE account_id = ? AND state <> 'done'",
          [accountId],
        );
      });

  Future<void> _insertRotation(BackupRotationRun run) async {
    final row = run.toRow();
    await _database.execute(
      'INSERT INTO backup_rotations(id, ran_at, verified_snapshot_id, '
      'removed_json, kept_json, departed_purged_json) VALUES (?, ?, ?, ?, ?, ?)',
      [
        row['id'],
        row['ran_at'],
        row['verified_snapshot_id'],
        row['removed_json'],
        row['kept_json'],
        row['departed_purged_json'],
      ],
    );
  }

  String _newRunId(DateTime now) {
    String two(int value) => value.toString().padLeft(2, '0');
    final bytes = List<int>.generate(3, (_) => _random.nextInt(256));
    final hex = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'rot-${now.year.toString().padLeft(4, '0')}${two(now.month)}'
        '${two(now.day)}T${two(now.hour)}${two(now.minute)}${two(now.second)}Z'
        '-$hex';
  }

  static String _ioReason(FileSystemException error) {
    final code = error.osError?.errorCode;
    if (code == 28 || code == 39 || code == 112) return 'disk_full';
    return 'delete_failed';
  }

  static Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).single;
    return digest.toString();
  }
}

/// 台账里最近一次轮转（路由/状态用）。
Future<Map<String, Object?>?> latestBackupRotation(Database database) async {
  final rows = await database.query(
    'SELECT * FROM backup_rotations ORDER BY ran_at DESC, id DESC LIMIT 1',
  );
  if (rows.isEmpty) return null;
  final run = BackupRotationRun.fromRow(rows.single);
  return {
    'id': run.id,
    'ranAt': backupIso(run.ranAt),
    'verifiedSnapshotId': run.verifiedSnapshotId,
    'removed': run.removedJson(),
    'kept': run.keptJson(),
    'departedPurged': run.departedPurgedJson(),
  };
}

/// 把轮转台账行 JSON 化（测试/路由复用）。
String rotationRunJson(BackupRotationRun run) => jsonEncode(run.toRow());
