/// R3/E2 恢复数据目录守卫（FR-64，§4.4 步骤 8 / F22）。
///
/// 隔离恢复把结果放在工作目录（通常就是待提升的数据目录）里，并写下
/// `restore_state.json`（restored=true, verified=false）与 `restore_job.json`。
/// 只有全流程通过后才会写 `verified.json` 并把状态标记翻成 verified=true。
///
/// 宿主在打开数据目录前必须调用 [RestoreDataDirGuard.inspect]/[requireWritable]：
/// * 没有任何恢复标记的目录 = 正常安装/活目录 → 可写；
/// * 有恢复标记但 `verified.json` 缺失/无效/与状态标记不一致，或 `host.sqlite`
///   缺失 → **只读 + pending_verification**（不启动调度器/代理认领/主动投递）；
/// * 仅当 `verified.json` 有效、与状态标记/任务一致且数据库文件存在 → 可写。
///
/// 这是应用层 fail-closed 守卫；未验证目录的 `verified=false` 状态标记与
/// 只读报告由恢复流程/路由共同呈现。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'backup_models.dart';

const String restoreStateFileName = 'restore_state.json';
const String restoreJobFileName = 'restore_job.json';
const String verifiedFileName = 'verified.json';

/// 恢复状态标记（`restore_state.json`）。工作目录创建时写入 verified=false，
/// 只有最终门禁通过才翻成 true。
final class RestoreStateMarker {
  const RestoreStateMarker({
    required this.jobId,
    required this.snapshotId,
    required this.archiveSha256,
    required this.verified,
    required this.evidenceSeq,
    this.evidenceHeadSeq,
    this.outcome,
    this.updatedAt,
  });

  static const int currentSchemaVersion = 1;

  final String jobId;
  final String snapshotId;
  final String archiveSha256;
  final bool verified;
  final int evidenceSeq;
  final int? evidenceHeadSeq;

  /// `running` / `pending_verification` / `verified` / `failed`。
  final String? outcome;
  final String? updatedAt;

  Map<String, Object?> toJson() => {
    'schemaVersion': currentSchemaVersion,
    'jobId': jobId,
    'snapshotId': snapshotId,
    'archiveSha256': archiveSha256,
    'verified': verified,
    'evidenceSeq': evidenceSeq,
    'evidenceHeadSeq': evidenceHeadSeq,
    'outcome': outcome,
    'updatedAt': updatedAt,
  };

  factory RestoreStateMarker.fromJson(Map<String, Object?> json) {
    return RestoreStateMarker(
      jobId: json['jobId']! as String,
      snapshotId: json['snapshotId']! as String,
      archiveSha256: json['archiveSha256']! as String,
      verified: json['verified']! as bool,
      evidenceSeq: (json['evidenceSeq']! as num).toInt(),
      evidenceHeadSeq: (json['evidenceHeadSeq'] as num?)?.toInt(),
      outcome: json['outcome'] as String?,
      updatedAt: json['updatedAt'] as String?,
    );
  }
}

/// 验证通过标记（`verified.json`）：只由恢复门禁在 1–7 步全部通过后写入。
final class VerifiedMarker {
  const VerifiedMarker({
    required this.jobId,
    required this.snapshotId,
    required this.archiveSha256,
    required this.dbSha256,
    required this.evidenceSeq,
    required this.evidenceHeadSeq,
    required this.steps,
    required this.verifiedAt,
    this.mediaMissing = const [],
  });

  static const int currentSchemaVersion = 1;

  final String jobId;
  final String snapshotId;
  final String archiveSha256;
  final String dbSha256;
  final int evidenceSeq;
  final int evidenceHeadSeq;
  final List<RestoreStepResult> steps;
  final String verifiedAt;
  final List<String> mediaMissing;

  Map<String, Object?> toJson() => {
    'schemaVersion': currentSchemaVersion,
    'outcome': 'verified',
    'jobId': jobId,
    'snapshotId': snapshotId,
    'archiveSha256': archiveSha256,
    'dbSha256': dbSha256,
    'evidenceSeq': evidenceSeq,
    'evidenceHeadSeq': evidenceHeadSeq,
    'mediaMissing': mediaMissing,
    'verifiedAt': verifiedAt,
    'steps': [for (final step in steps) step.toJson()],
  };

  /// 宽松解析：任何缺键/类型错误都返回 null（调用方按无效标记处理）。
  static VerifiedMarker? tryParse(Map<String, Object?> json) {
    try {
      if (json['schemaVersion'] != currentSchemaVersion) return null;
      if (json['outcome'] != 'verified') return null;
      final archiveSha = json['archiveSha256'];
      final dbSha = json['dbSha256'];
      final snapshotId = json['snapshotId'];
      final jobId = json['jobId'];
      final evidenceSeq = json['evidenceSeq'];
      final evidenceHeadSeq = json['evidenceHeadSeq'];
      final verifiedAt = json['verifiedAt'];
      if (archiveSha is! String || archiveSha.isEmpty) return null;
      if (dbSha is! String || dbSha.isEmpty) return null;
      if (snapshotId is! String || snapshotId.isEmpty) return null;
      if (jobId is! String || jobId.isEmpty) return null;
      if (evidenceSeq is! int || evidenceHeadSeq is! int) return null;
      if (evidenceHeadSeq < evidenceSeq) return null;
      if (verifiedAt is! String || verifiedAt.isEmpty) return null;
      final rawSteps = json['steps'];
      if (rawSteps is! List) return null;
      final steps = <RestoreStepResult>[];
      for (final raw in rawSteps) {
        if (raw is! Map) return null;
        steps.add(RestoreStepResult.fromJson(raw.cast<String, Object?>()));
      }
      final rawMissing = json['mediaMissing'];
      if (rawMissing is! List || rawMissing.any((item) => item is! String)) {
        return null;
      }
      return VerifiedMarker(
        jobId: jobId,
        snapshotId: snapshotId,
        archiveSha256: archiveSha,
        dbSha256: dbSha,
        evidenceSeq: evidenceSeq,
        evidenceHeadSeq: evidenceHeadSeq,
        steps: List.unmodifiable(steps),
        verifiedAt: verifiedAt,
        mediaMissing: List.unmodifiable(rawMissing.cast<String>()),
      );
    } on FormatException {
      return null;
    }
  }
}

/// 数据目录打开模式。
enum RestoreDataDirMode { writable, pendingVerification }

/// 数据目录守卫结论。
final class RestoreDataDirState {
  const RestoreDataDirState({
    required this.mode,
    required this.restored,
    required this.verified,
    required this.reason,
    this.detail,
    this.verifiedMarker,
    this.stateMarker,
  });

  final RestoreDataDirMode mode;

  /// 目录带恢复标记（曾被隔离恢复写入），而不是普通活目录/全新安装。
  final bool restored;
  final bool verified;

  /// 只读原因码；可写时为 null。
  final String? reason;
  final String? detail;
  final VerifiedMarker? verifiedMarker;
  final RestoreStateMarker? stateMarker;

  bool get writable => mode == RestoreDataDirMode.writable;
  bool get pendingVerification => !writable;

  Map<String, Object?> toJson() => {
    'mode': mode.name,
    'restored': restored,
    'verified': verified,
    'writable': writable,
    'pendingVerification': pendingVerification,
    'reason': reason,
    'detail': detail,
    'jobId': verifiedMarker?.jobId ?? stateMarker?.jobId,
    'snapshotId': verifiedMarker?.snapshotId ?? stateMarker?.snapshotId,
    'archiveSha256': verifiedMarker?.archiveSha256 ?? stateMarker?.archiveSha256,
    'evidenceSeq': verifiedMarker?.evidenceSeq ?? stateMarker?.evidenceSeq,
    'evidenceHeadSeq': verifiedMarker?.evidenceHeadSeq ?? stateMarker?.evidenceHeadSeq,
  };
}

/// 守卫拒绝写打开（调用方应改为只读启动并报告 pending_verification）。
class RestoreDataDirBlocked implements Exception {
  const RestoreDataDirBlocked(this.state);

  final RestoreDataDirState state;

  String get reason => state.reason ?? 'restore_unverified';

  @override
  String toString() => 'RestoreDataDirBlocked($reason)';
}

/// 恢复数据目录守卫。
final class RestoreDataDirGuard {
  const RestoreDataDirGuard._();

  /// 只读检查 [dataDir]，不写任何文件、不创建目录。
  static RestoreDataDirState inspect(String dataDir) {
    final stateFile = File('$dataDir${Platform.pathSeparator}$restoreStateFileName');
    final jobFile = File('$dataDir${Platform.pathSeparator}$restoreJobFileName');
    final verifiedFile = File('$dataDir${Platform.pathSeparator}$verifiedFileName');
    final hasState = stateFile.existsSync();
    final hasJob = jobFile.existsSync();
    final hasVerified = verifiedFile.existsSync();
    final restored = hasState || hasJob || hasVerified;
    if (!restored) {
      return const RestoreDataDirState(
        mode: RestoreDataDirMode.writable,
        restored: false,
        verified: false,
        reason: null,
      );
    }

    RestoreStateMarker? state;
    String? stateProblem;
    if (hasState) {
      try {
        final decoded = jsonDecode(stateFile.readAsStringSync());
        if (decoded is! Map) {
          stateProblem = 'state_marker_invalid';
        } else {
          final map = decoded.cast<String, Object?>();
          if (map['schemaVersion'] != RestoreStateMarker.currentSchemaVersion) {
            stateProblem = 'state_marker_invalid';
          } else {
            state = RestoreStateMarker.fromJson(map);
          }
        }
      } catch (_) {
        stateProblem = 'state_marker_invalid';
      }
    }

    if (stateProblem != null) {
      return RestoreDataDirState(
        mode: RestoreDataDirMode.pendingVerification,
        restored: true,
        verified: false,
        reason: stateProblem,
        detail: 'restore_state.json is invalid',
      );
    }

    if (!hasVerified) {
      final pending =
          state?.outcome == 'pending_verification' ||
          state?.outcome == 'running' ||
          state?.outcome == 'failed' ||
          state == null;
      return RestoreDataDirState(
        mode: RestoreDataDirMode.pendingVerification,
        restored: true,
        verified: false,
        reason: pending && state?.outcome == 'pending_verification'
            ? 'pending_verification'
            : (state?.outcome == 'failed' ? 'restore_failed' : 'verified_marker_missing'),
        detail: 'verified.json is missing; restored data dir stays read-only',
        stateMarker: state,
      );
    }

    VerifiedMarker? verified;
    try {
      final decoded = jsonDecode(verifiedFile.readAsStringSync());
      if (decoded is Map) {
        verified = VerifiedMarker.tryParse(decoded.cast<String, Object?>());
      }
    } catch (_) {
      verified = null;
    }
    if (verified == null) {
      return RestoreDataDirState(
        mode: RestoreDataDirMode.pendingVerification,
        restored: true,
        verified: false,
        reason: 'verified_marker_invalid',
        detail: 'verified.json is invalid or not verified',
        stateMarker: state,
      );
    }
    if (state != null) {
      if (!state.verified) {
        return RestoreDataDirState(
          mode: RestoreDataDirMode.pendingVerification,
          restored: true,
          verified: false,
          reason: 'marker_mismatch',
          detail: 'restore_state.json says unverified while verified.json exists',
          verifiedMarker: verified,
          stateMarker: state,
        );
      }
      if (state.jobId != verified.jobId ||
          state.snapshotId != verified.snapshotId ||
          state.archiveSha256 != verified.archiveSha256 ||
          state.evidenceSeq != verified.evidenceSeq) {
        return RestoreDataDirState(
          mode: RestoreDataDirMode.pendingVerification,
          restored: true,
          verified: false,
          reason: 'marker_mismatch',
          detail: 'verified.json does not match restore_state.json',
          verifiedMarker: verified,
          stateMarker: state,
        );
      }
    }
    if (hasJob) {
      // 作业日志若存在，必须与验证标记一致且已到达 verified；否则视为崩溃残留。
      try {
        final decoded = jsonDecode(jobFile.readAsStringSync());
        if (decoded is! Map) {
          return RestoreDataDirState(
            mode: RestoreDataDirMode.pendingVerification,
            restored: true,
            verified: false,
            reason: 'job_marker_invalid',
            detail: 'restore_job.json is invalid',
            verifiedMarker: verified,
            stateMarker: state,
          );
        }
        final job = decoded.cast<String, Object?>();
        if (job['state'] != 'verified' ||
            job['jobId'] != verified.jobId ||
            job['snapshotId'] != verified.snapshotId ||
            job['archiveSha256'] != verified.archiveSha256) {
          return RestoreDataDirState(
            mode: RestoreDataDirMode.pendingVerification,
            restored: true,
            verified: false,
            reason: 'job_marker_mismatch',
            detail: 'restore_job.json is not a verified job matching verified.json',
            verifiedMarker: verified,
            stateMarker: state,
          );
        }
      } catch (_) {
        return RestoreDataDirState(
          mode: RestoreDataDirMode.pendingVerification,
          restored: true,
          verified: false,
          reason: 'job_marker_invalid',
          detail: 'restore_job.json is unreadable',
          verifiedMarker: verified,
          stateMarker: state,
        );
      }
    }
    final database = File('$dataDir${Platform.pathSeparator}host.sqlite');
    if (!database.existsSync()) {
      return RestoreDataDirState(
        mode: RestoreDataDirMode.pendingVerification,
        restored: true,
        verified: false,
        reason: 'host_database_missing',
        detail: 'verified marker exists but host.sqlite is missing',
        verifiedMarker: verified,
        stateMarker: state,
      );
    }
    // 轻量一致性：dbSha256 非空时只做格式校验；完整重算由显式调用完成。
    if (verified.dbSha256.length != 64) {
      return RestoreDataDirState(
        mode: RestoreDataDirMode.pendingVerification,
        restored: true,
        verified: false,
        reason: 'verified_marker_invalid',
        detail: 'dbSha256 is not a sha256 hex digest',
        verifiedMarker: verified,
        stateMarker: state,
      );
    }
    return RestoreDataDirState(
      mode: RestoreDataDirMode.writable,
      restored: true,
      verified: true,
      reason: null,
      verifiedMarker: verified,
      stateMarker: state,
    );
  }

  /// [inspect] 的可写断言；未验证目录抛 [RestoreDataDirBlocked]。
  static RestoreDataDirState requireWritable(String dataDir) {
    final state = inspect(dataDir);
    if (!state.writable) throw RestoreDataDirBlocked(state);
    return state;
  }

  /// 目录是否带恢复标记（即使已验证）。
  static bool isRestored(String dataDir) => inspect(dataDir).restored;

  /// 校验 `verified.json` 的 `dbSha256` 是否与当前 host.sqlite 字节一致。
  ///
  /// 可选的重校验（宿主启动/运维检查）；默认开启会随数据库大小线性耗时。
  static Future<bool> verifyDatabaseDigest(String dataDir) async {
    final state = inspect(dataDir);
    final marker = state.verifiedMarker;
    if (marker == null) return false;
    final database = File('$dataDir${Platform.pathSeparator}host.sqlite');
    if (!await database.exists()) return false;
    final digest = await sha256.bind(database.openRead()).single;
    return digest.toString() == marker.dbSha256;
  }

  /// 原子写入 `restore_state.json`。
  static Future<void> writeStateMarker(
    String dataDir,
    RestoreStateMarker marker,
  ) async {
    await _atomicWrite(
      '$dataDir${Platform.pathSeparator}$restoreStateFileName',
      jsonEncode(marker.toJson()),
    );
  }

  /// 原子写入 `verified.json`（只由恢复门禁调用）。
  static Future<void> writeVerifiedMarker(
    String dataDir,
    VerifiedMarker marker,
  ) async {
    await _atomicWrite(
      '$dataDir${Platform.pathSeparator}$verifiedFileName',
      jsonEncode(marker.toJson()),
    );
  }

  /// 读取 `restore_state.json`；缺失/损坏返回 null。
  static RestoreStateMarker? readStateMarker(String dataDir) {
    final file = File('$dataDir${Platform.pathSeparator}$restoreStateFileName');
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      return RestoreStateMarker.fromJson(decoded.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }

  /// 读取 `verified.json`；缺失/损坏返回 null。
  static VerifiedMarker? readVerifiedMarker(String dataDir) {
    final file = File('$dataDir${Platform.pathSeparator}$verifiedFileName');
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      return VerifiedMarker.tryParse(decoded.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }
}

Future<void> _atomicWrite(String path, String content) async {
  final target = File(path);
  await target.parent.create(recursive: true);
  final temp = File('$path.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}');
  await temp.writeAsString(content, flush: true);
  try {
    if (await target.exists()) await target.delete();
    await temp.rename(path);
  } catch (_) {
    if (await temp.exists()) await temp.delete();
    rethrow;
  }
}
