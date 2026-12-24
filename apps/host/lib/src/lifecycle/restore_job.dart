/// R3/E2 隔离恢复作业日志（FR-64，§4.4 步骤 8 / F21）。
///
/// 日志写在恢复工作目录的 `restore_job.json`（不在快照内、不在快照 tar 内），
/// 每步开始/结束都落盘，崩溃后 [RestoreVerifyService.resume] 从最后未完成的
/// 步骤继续；已验证的作业重复 resume 是**无操作**（不重放、不重写）。
///
/// 状态机：`running → (pending_verification | verified | failed)`；
/// `pending_verification` 在证据补齐/修复后可 resume，`failed` 可修复后 resume，
/// 只有全流程通过才会出现 `verified` 与 `verified.json`。
library;

import 'dart:convert';
import 'dart:io';

import 'backup_models.dart';

const String restoreStepWorkdir = 'workdir';
const String restoreStepDigest = 'digest';
const String restoreStepDecrypt = 'decrypt';
const String restoreStepIntegrity = 'integrity';
const String restoreStepForeignKeys = 'foreignKeys';
const String restoreStepMedia = 'media';
const String restoreStepEvidence = 'evidence';
const String restoreStepReplay = 'replay';
const String restoreStepGate = 'gate';

/// 固定步骤顺序（顺序即契约；测试在每一步边界注入崩溃）。
const List<String> restoreStepOrder = [
  restoreStepWorkdir,
  restoreStepDigest,
  restoreStepDecrypt,
  restoreStepIntegrity,
  restoreStepForeignKeys,
  restoreStepMedia,
  restoreStepEvidence,
  restoreStepReplay,
  restoreStepGate,
];

/// `restore_job.state` 取值（与 `verified.json`/守卫口径一致）。
abstract final class RestoreJobState {
  static const String running = 'running';
  static const String pendingVerification = 'pending_verification';
  static const String verified = 'verified';
  static const String failed = 'failed';
}

/// 恢复作业日志损坏/缺失（fail-closed；不触碰工作目录里的数据）。
class RestoreJobException implements Exception {
  const RestoreJobException(this.reason, {this.detail});

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'RestoreJobException($reason${detail == null ? '' : ': $detail'})';
}

/// 崩溃注入端口（T3 故障注入；生产为 null）。
///
/// `beforeStep` 在步骤开始前被调用（此时日志 `currentStep` 已是该步骤）；
/// `afterStep` 在步骤成功并落盘后调用。抛出任意异常都会模拟"进程崩溃"：
/// 异常原样冒泡给调用方，日志停在该边界，不会写出 `verified.json`。
abstract interface class RestoreFaultInjector {
  Future<void> beforeStep(String step, RestoreJob job);
  Future<void> afterStep(String step, RestoreJob job);
}

/// 测试/故障注入用的"模拟崩溃"信号：`RestoreVerifyService` 原样向上抛出，
/// 不把这次调用记成 `failed`（真实崩溃时进程不会写任何收尾状态）。
class RestoreFaultInjected implements Exception {
  const RestoreFaultInjected(this.step, {this.phase = 'after'});

  final String step;

  /// `before` 或 `after`。
  final String phase;

  @override
  String toString() => 'RestoreFaultInjected($phase $step)';
}

/// 持久化的恢复作业。
final class RestoreJob {
  const RestoreJob({
    required this.jobId,
    required this.archivePath,
    required this.archiveSha256,
    required this.snapshotId,
    required this.snapshotEvidenceSeq,
    required this.workDir,
    required this.state,
    required this.startedAt,
    required this.updatedAt,
    this.currentStep,
    this.completedSteps = const [],
    this.steps = const [],
    this.failureReason,
    this.evidenceHeadSeq,
    this.mediaMissing = const [],
    this.resumes = 0,
  });

  static const int currentSchemaVersion = 1;

  final String jobId;
  final String archivePath;

  /// 请求声明的密文 SHA-256（期望值）。
  final String archiveSha256;
  final String snapshotId;

  /// 快照台账声明的 `evidence_seq`。
  final int snapshotEvidenceSeq;
  final String workDir;
  final String state;

  /// 当前进行中/失败/待验证的步骤；完成或已验证后为 null。
  final String? currentStep;

  /// 已完成步骤（按顺序）。
  final List<String> completedSteps;

  /// 已执行的步骤结果（含失败/待验证步骤），供报告与断点核对。
  final List<RestoreStepResult> steps;
  final String? failureReason;
  final int? evidenceHeadSeq;
  final List<String> mediaMissing;
  final String startedAt;
  final String updatedAt;

  /// 已发生的恢复/续跑次数（诊断；已验证后的 resume 不再增加）。
  final int resumes;

  bool get isVerified => state == RestoreJobState.verified;

  RestoreJob copyWith({
    String? state,
    Object? currentStep = _unset,
    List<String>? completedSteps,
    List<RestoreStepResult>? steps,
    Object? failureReason = _unset,
    Object? evidenceHeadSeq = _unset,
    List<String>? mediaMissing,
    String? updatedAt,
    int? resumes,
  }) => RestoreJob(
    jobId: jobId,
    archivePath: archivePath,
    archiveSha256: archiveSha256,
    snapshotId: snapshotId,
    snapshotEvidenceSeq: snapshotEvidenceSeq,
    workDir: workDir,
    state: state ?? this.state,
    startedAt: startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    currentStep: identical(currentStep, _unset)
        ? this.currentStep
        : currentStep as String?,
    completedSteps: completedSteps ?? this.completedSteps,
    steps: steps ?? this.steps,
    failureReason: identical(failureReason, _unset)
        ? this.failureReason
        : failureReason as String?,
    evidenceHeadSeq: identical(evidenceHeadSeq, _unset)
        ? this.evidenceHeadSeq
        : evidenceHeadSeq as int?,
    mediaMissing: mediaMissing ?? this.mediaMissing,
    resumes: resumes ?? this.resumes,
  );

  Map<String, Object?> toJson() => {
    'schemaVersion': currentSchemaVersion,
    'jobId': jobId,
    'archivePath': archivePath,
    'archiveSha256': archiveSha256,
    'snapshotId': snapshotId,
    'snapshotEvidenceSeq': snapshotEvidenceSeq,
    'workDir': workDir,
    'state': state,
    'currentStep': currentStep,
    'completedSteps': completedSteps,
    'steps': [for (final step in steps) step.toJson()],
    'failureReason': failureReason,
    'evidenceHeadSeq': evidenceHeadSeq,
    'mediaMissing': mediaMissing,
    'startedAt': startedAt,
    'updatedAt': updatedAt,
    'resumes': resumes,
  };

  factory RestoreJob.fromJson(Map<String, Object?> json) {
    if (json['schemaVersion'] != currentSchemaVersion) {
      throw const RestoreJobException('journal_corrupt', detail: 'schemaVersion');
    }
    String requiredString(String key) {
      final value = json[key];
      if (value is! String || value.isEmpty) {
        throw RestoreJobException('journal_corrupt', detail: key);
      }
      return value;
    }

    int requiredInt(String key) {
      final value = json[key];
      if (value is! int) {
        throw RestoreJobException('journal_corrupt', detail: key);
      }
      return value;
    }

    final stepsRaw = json['steps'];
    if (stepsRaw is! List) {
      throw const RestoreJobException('journal_corrupt', detail: 'steps');
    }
    final steps = <RestoreStepResult>[];
    for (final raw in stepsRaw) {
      if (raw is! Map) {
        throw const RestoreJobException('journal_corrupt', detail: 'steps[]');
      }
      try {
        steps.add(RestoreStepResult.fromJson(raw.cast<String, Object?>()));
      } on FormatException {
        throw const RestoreJobException('journal_corrupt', detail: 'steps[]');
      }
    }
    final completedRaw = json['completedSteps'];
    if (completedRaw is! List || completedRaw.any((item) => item is! String)) {
      throw const RestoreJobException(
        'journal_corrupt',
        detail: 'completedSteps',
      );
    }
    final missingRaw = json['mediaMissing'];
    if (missingRaw is! List || missingRaw.any((item) => item is! String)) {
      throw const RestoreJobException('journal_corrupt', detail: 'mediaMissing');
    }
    final currentStep = json['currentStep'];
    if (currentStep != null && currentStep is! String) {
      throw const RestoreJobException('journal_corrupt', detail: 'currentStep');
    }
    final failureReason = json['failureReason'];
    if (failureReason != null && failureReason is! String) {
      throw const RestoreJobException('journal_corrupt', detail: 'failureReason');
    }
    final head = json['evidenceHeadSeq'];
    if (head != null && head is! int) {
      throw const RestoreJobException('journal_corrupt', detail: 'evidenceHeadSeq');
    }
    final resumes = json['resumes'];
    return RestoreJob(
      jobId: requiredString('jobId'),
      archivePath: requiredString('archivePath'),
      archiveSha256: requiredString('archiveSha256'),
      snapshotId: requiredString('snapshotId'),
      snapshotEvidenceSeq: requiredInt('snapshotEvidenceSeq'),
      workDir: requiredString('workDir'),
      state: requiredString('state'),
      startedAt: requiredString('startedAt'),
      updatedAt: requiredString('updatedAt'),
      currentStep: currentStep as String?,
      completedSteps: completedRaw.cast<String>(),
      steps: List.unmodifiable(steps),
      failureReason: failureReason as String?,
      evidenceHeadSeq: head as int?,
      mediaMissing: missingRaw.cast<String>(),
      resumes: resumes is int ? resumes : 0,
    );
  }
}

/// `restore_job.json` 的读写（原子写；读失败抛 [RestoreJobException]）。
final class RestoreJobStore {
  const RestoreJobStore._();

  static String path(String workDir) =>
      '$workDir${Platform.pathSeparator}restore_job.json';

  /// 读取日志；不存在返回 null；损坏抛 [RestoreJobException]。
  static Future<RestoreJob?> read(String workDir) async {
    final file = File(path(workDir));
    if (!await file.exists()) return null;
    final String raw;
    try {
      raw = await file.readAsString();
    } on FileSystemException {
      throw const RestoreJobException('journal_unreadable');
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const RestoreJobException('journal_corrupt');
      }
      return RestoreJob.fromJson(decoded.cast<String, Object?>());
    } on FormatException {
      throw const RestoreJobException('journal_corrupt');
    }
  }

  /// 原子写入日志（临时文件 + fsync + rename）。
  static Future<void> write(String workDir, RestoreJob job) async {
    final target = File(path(workDir));
    await target.parent.create(recursive: true);
    final temp = File(
      '${target.path}.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}',
    );
    final sink = await temp.open(mode: FileMode.writeOnly);
    try {
      await sink.writeString(jsonEncode(job.toJson()));
      await sink.flush();
    } finally {
      await sink.close();
    }
    try {
      if (await target.exists()) await target.delete();
      await temp.rename(target.path);
    } catch (_) {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }
}

const Object _unset = Object();
