/// R3/E2 备份隔离恢复演练服务（FR-64，§4.4）。
///
/// 管理员/运维触发：取最新的 `verified` 快照，交给注入的 `BackupVerifyPort`
/// 在隔离目录做完整恢复验证，并把结果（完整性/FK/媒体/证据重放/门禁）写入
/// `backup_drill_runs`。演练工作目录保留供人工核查（含 `verified.json`），
/// 不在活数据目录内，也不会被任何后续快照 tar 收纳。
///
/// 生产验证端口由 `RestoreVerifyService` + `age` 实现（身份仅由操作者经 stdin
/// 提供）；真实 age 加解密属于本 PR 未验证边界。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'backup_config.dart';
import 'backup_models.dart';
import 'restore_job.dart';

/// 一次演练的结果。
class BackupDrillReport {
  const BackupDrillReport({
    required this.id,
    required this.ranAt,
    required this.snapshotId,
    required this.outcome,
    required this.integrityOk,
    required this.foreignKeysOk,
    required this.mediaOk,
    required this.replayOk,
    required this.verifyReport,
    required this.workDir,
  });

  final String id;
  final DateTime ranAt;
  final String snapshotId;
  final RestoreOutcome outcome;
  final bool integrityOk;
  final bool foreignKeysOk;
  final bool mediaOk;
  final bool replayOk;
  final RestoreVerifyReport verifyReport;

  /// 保留的隔离演练目录（含 `verified.json`；位于备份根下，不在 dataDir）。
  final String workDir;

  String get state => switch (outcome) {
    RestoreOutcome.verified => 'passed',
    RestoreOutcome.pendingVerification => 'pending_verification',
    RestoreOutcome.failed => 'failed',
  };

  Map<String, Object?> toJson() => {
    'id': id,
    'ranAt': backupIso(ranAt),
    'snapshotId': snapshotId,
    'state': state,
    'outcome': outcome.name,
    'integrityOk': integrityOk,
    'foreignKeysOk': foreignKeysOk,
    'mediaOk': mediaOk,
    'replayOk': replayOk,
    'workDir': workDir,
    'report': verifyReport.toJson(),
  };
}

/// 最新已核验快照的隔离恢复演练。
class BackupDrillService {
  BackupDrillService({
    required Database database,
    required BackupConfig config,
    required BackupVerifyPort verify,
    Clock clock = const SystemClock(),
    String? workRoot,
    Random? random,
  }) : _database = database,
       _config = config,
       _verify = verify,
       _clock = clock,
       _workRoot = workRoot,
       _random = random ?? Random.secure();

  final Database _database;
  final BackupConfig _config;
  final BackupVerifyPort _verify;
  final Clock _clock;
  final String? _workRoot;
  final Random _random;

  /// 对最新 `verified` 且未轮转出的快照执行演练；没有可用快照返回 null。
  Future<BackupDrillReport?> runLatest() async {
    final rows = await _database.query(
      "SELECT * FROM backup_snapshots WHERE state = 'verified' "
      'AND rotated_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final snapshot = BackupSnapshot.fromRow(row);
    final now = _clock.now().toUtc();
    final id = 'drill-${now.millisecondsSinceEpoch}-${_suffix()}';
    final root = _workRoot ?? '${_config.backupRoot}/drills';
    final workDir = Directory('$root/$id/restore').absolute.path;
    final report = await _verify.verify(
      BackupVerifyRequest(
        archivePath: snapshot.path,
        expectedSha256: snapshot.ageSha256,
        snapshotId: snapshot.id,
        evidenceSeq: snapshot.evidenceSeq,
        workDir: workDir,
      ),
    );
    final byStep = <String, bool>{
      for (final step in report.steps) step.step: step.ok,
    };
    final integrityOk = byStep[restoreStepIntegrity] ?? false;
    final foreignKeysOk = byStep[restoreStepForeignKeys] ?? false;
    final mediaOk = byStep[restoreStepMedia] ?? false;
    final replayOk = byStep[restoreStepReplay] ?? false;
    final drill = BackupDrillReport(
      id: id,
      ranAt: now,
      snapshotId: snapshot.id,
      outcome: report.outcome,
      integrityOk: integrityOk,
      foreignKeysOk: foreignKeysOk,
      mediaOk: mediaOk,
      replayOk: replayOk,
      verifyReport: report,
      workDir: workDir,
    );
    final ranAt = backupIso(now);
    await _database.execute(
      'INSERT INTO backup_drill_runs '
      '(id, ran_at, snapshot_id, integrity_ok, foreign_keys_ok, media_ok, '
      'replay_ok, state, report_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        drill.id,
        ranAt,
        drill.snapshotId,
        drill.integrityOk ? 1 : 0,
        drill.foreignKeysOk ? 1 : 0,
        drill.mediaOk ? 1 : 0,
        drill.replayOk ? 1 : 0,
        drill.state,
        jsonEncode(report.toJson()),
      ],
    );
    return drill;
  }

  String _suffix() {
    final bytes = List<int>.generate(6, (_) => _random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
