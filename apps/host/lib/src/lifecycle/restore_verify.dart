/// R3/E2 隔离恢复/演练验证服务（FR-64，§4.4）。
///
/// 实现 `backup_models.dart` 的 [BackupVerifyPort]，由快照步骤 6、轮转的前置
/// 校验与备份演练 CLI 共用。顺序是硬约定，任何一步失败都停在该步，工作目录
/// 保持未验证（`verified.json` 不写出），绝不提前打开写/后台任务：
///
/// 1. 隔离工作目录（不存在/空目录、非符号链接、0700、≠ 活数据目录）；
/// 2. 密文 SHA-256 与台账一致 → 隔离解密 → 严格 tar 校验/解包；
/// 3. `PRAGMA integrity_check` = ok，且 KEK 能解开 DEK 并读出一条真实消息；
/// 4. `PRAGMA foreign_key_check` = 0 行；
/// 5. 同点媒体清单：按域计数匹配恢复库、逐 blob 重算 SHA-256；缺失记入
///    `missing[]`（模型缺失 → 默认形象；strict 演练模式直接失败）；
/// 6. **证据门禁**：独立证据日志存在、结构有效、连续、`head_seq >=
///    snapshot.evidence_seq`；否则 `pending_verification` + 只读（不重放）；
/// 7. 证据重放（删除水位/墓碑/序号删除/离开/撤销/投递回执）；
/// 8. 最终断言（重放后完整性/FK/无墓碑残留/无可用离开者授权/投递不重复/
///    证据链对齐）全部通过 → 写 `verified.json` 并翻状态标记。
///
/// 进度落在工作目录的 `restore_job.json`；每一步边界都可崩溃，[resume] 从最后
/// 未完成步骤继续，已验证后的重复 resume 是无操作。固定时钟可注入。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;

import '../ai/context/organism_instance_ports.dart';
import '../storage/cipher.dart';
import '../storage/key_provider.dart';
import 'backup_models.dart';
import 'backup_tar.dart';
import 'evidence_log.dart';
import 'evidence_outbox.dart';
import 'restore_archive.dart';
import 'restore_data_dir_guard.dart';
import 'restore_job.dart';
import 'restore_replay.dart';
import 'restore_workdir.dart';

final class _StepResult {
  const _StepResult({
    required this.detail,
    this.mediaMissing,
    this.evidenceHeadSeq,
  });

  final String? detail;
  final List<String>? mediaMissing;
  final int? evidenceHeadSeq;
}

final class _StepFailure implements Exception {
  const _StepFailure(this.reason, {this.detail});

  final String reason;
  final String? detail;
}

final class _PendingVerification implements Exception {
  const _PendingVerification(this.verification);
  final EvidenceVerification verification;
}

String _evidenceDetail(EvidenceVerification verification) {
  final reason = verification.reason ?? 'evidence_missing';
  final detail = verification.detail;
  return detail == null ? reason : '$reason: $detail';
}

/// 隔离恢复/验证服务（构造注入证据目录、解密端口与重放器）。
final class RestoreVerifyService implements BackupVerifyPort {
  RestoreVerifyService({
    required String evidenceDir,
    required RestoreArchiveDecryptor decryptor,
    RestoreEvidenceReplay? replay,
    RestoreFaultInjector? faults,
    String? liveDataDir,
    bool strictMedia = false,
    DateTime Function()? now,
  }) : _evidenceDir = evidenceDir,
       _decryptor = decryptor,
       _replay = replay ?? RestoreEvidenceReplay(now: now),
       _faults = faults,
       _liveDataDir = liveDataDir,
       _strictMedia = strictMedia,
       _now = now ?? (() => DateTime.now().toUtc());

  final String _evidenceDir;
  final RestoreArchiveDecryptor _decryptor;
  final RestoreEvidenceReplay _replay;
  final RestoreFaultInjector? _faults;
  final String? _liveDataDir;

  /// 严格演练模式：任何媒体缺失都失败（运维恢复默认记录后继续）。
  final bool _strictMedia;
  final DateTime Function() _now;

  String get evidenceDir => _evidenceDir;

  /// 全新恢复（workDir 必须不存在或为空）；若同一 workDir 已有日志则等价于
  /// [resume]（同请求的幂等重试）。
  @override
  Future<RestoreVerifyReport> verify(BackupVerifyRequest request) async {
    RestoreJob? existing;
    try {
      existing = await RestoreJobStore.read(request.workDir);
    } on RestoreJobException catch (error) {
      return _syntheticReport(
        request,
        failureReason: error.reason,
        step: restoreStepWorkdir,
        detail: error.detail,
      );
    }
    if (existing != null) {
      if (existing.archivePath != request.archivePath ||
          existing.archiveSha256.toLowerCase() !=
              request.expectedSha256.toLowerCase() ||
          existing.snapshotId != request.snapshotId ||
          existing.snapshotEvidenceSeq != request.evidenceSeq) {
        return _syntheticReport(
          request,
          failureReason: 'work_dir_job_mismatch',
          step: restoreStepWorkdir,
          detail: 'workDir already holds a different restore job',
        );
      }
      if (existing.isVerified) {
        return _reportFor(existing, RestoreOutcome.verified);
      }
      return _run(existing, resume: true);
    }
    final type = await FileSystemEntity.type(
      request.workDir,
      followLinks: false,
    );
    if (type == FileSystemEntityType.link) {
      return _syntheticReport(
        request,
        failureReason: 'work_dir_is_symlink',
        step: restoreStepWorkdir,
      );
    }
    if (type == FileSystemEntityType.file) {
      return _syntheticReport(
        request,
        failureReason: 'work_dir_is_file',
        step: restoreStepWorkdir,
      );
    }
    if (type == FileSystemEntityType.directory) {
      final empty = await Directory(
        request.workDir,
      ).list(followLinks: false).isEmpty;
      if (!empty) {
        return _syntheticReport(
          request,
          failureReason: 'work_dir_not_empty',
          step: restoreStepWorkdir,
        );
      }
    }
    final nowIso = backupIso(_now());
    final job = RestoreJob(
      jobId: 'restore-${_now().millisecondsSinceEpoch}-${_randomSuffix()}',
      archivePath: request.archivePath,
      archiveSha256: request.expectedSha256.toLowerCase(),
      snapshotId: request.snapshotId,
      snapshotEvidenceSeq: request.evidenceSeq,
      workDir: Directory(request.workDir).absolute.path,
      state: RestoreJobState.running,
      currentStep: restoreStepWorkdir,
      startedAt: nowIso,
      updatedAt: nowIso,
    );
    return _run(job, resume: false);
  }

  /// 从持久化日志继续未完成的恢复；已验证 → 无操作返回原结论。
  ///
  /// 日志缺失/损坏抛 [RestoreJobException]（fail-closed，不触碰目录数据）。
  Future<RestoreVerifyReport> resume(String workDir) async {
    final job = await RestoreJobStore.read(workDir);
    if (job == null) throw const RestoreJobException('journal_missing');
    if (job.isVerified) return _reportFor(job, RestoreOutcome.verified);
    return _run(job, resume: true);
  }

  /// 读取恢复作业日志（不存在返回 null；损坏抛 [RestoreJobException]）。
  Future<RestoreJob?> readJob(String workDir) => RestoreJobStore.read(workDir);

  Future<RestoreVerifyReport> _run(
    RestoreJob job, {
    required bool resume,
  }) async {
    var current = resume ? job.copyWith(resumes: job.resumes + 1) : job;
    for (var i = _startIndex(current); i < restoreStepOrder.length; i++) {
      final step = restoreStepOrder[i];
      current = current.copyWith(
        state: RestoreJobState.running,
        currentStep: step,
        updatedAt: backupIso(_now()),
      );
      // workdir 步骤在目录创建后才写日志；其余步骤开始时目录已存在。
      if (step != restoreStepWorkdir ||
          await Directory(current.workDir).exists()) {
        await RestoreJobStore.write(current.workDir, current);
      }
      try {
        final faults = _faults;
        if (faults != null) await faults.beforeStep(step, current);
        final outcome = await _executeStep(step, current);
        final state = step == restoreStepGate
            ? RestoreJobState.verified
            : RestoreJobState.running;
        current = current.copyWith(
          state: state,
          currentStep: null,
          steps: _upsertStep(
            current.steps,
            RestoreStepResult(step: step, ok: true, detail: outcome.detail),
          ),
          completedSteps: [...current.completedSteps, step],
          mediaMissing: outcome.mediaMissing ?? current.mediaMissing,
          evidenceHeadSeq: outcome.evidenceHeadSeq ?? current.evidenceHeadSeq,
          updatedAt: backupIso(_now()),
        );
        await RestoreJobStore.write(current.workDir, current);
        if (faults != null) await faults.afterStep(step, current);
      } on RestoreFaultInjected {
        // 模拟进程崩溃：不写收尾状态，异常原样冒泡给调用方。
        rethrow;
      } on _PendingVerification catch (pending) {
        final verification = pending.verification;
        current = current.copyWith(
          state: RestoreJobState.pendingVerification,
          currentStep: step,
          failureReason: verification.reason,
          evidenceHeadSeq: verification.headSeq,
          steps: _upsertStep(
            current.steps,
            RestoreStepResult(
              step: step,
              ok: false,
              detail: _evidenceDetail(verification),
            ),
          ),
          updatedAt: backupIso(_now()),
        );
        await _writeStateMarker(
          current,
          verified: false,
          outcome: RestoreJobState.pendingVerification,
        );
        await RestoreJobStore.write(current.workDir, current);
        return _reportFor(
          current,
          RestoreOutcome.pendingVerification,
          failureReason: verification.reason ?? 'evidence_missing',
        );
      } on _StepFailure catch (failure) {
        current = current.copyWith(
          state: RestoreJobState.failed,
          currentStep: step,
          failureReason: failure.reason,
          steps: _upsertStep(
            current.steps,
            RestoreStepResult(
              step: step,
              ok: false,
              detail: failure.detail == null
                  ? failure.reason
                  : '${failure.reason}: ${failure.detail}',
            ),
          ),
          updatedAt: backupIso(_now()),
        );
        if (await Directory(current.workDir).exists()) {
          await _writeStateMarker(
            current,
            verified: false,
            outcome: RestoreJobState.failed,
          );
          await RestoreJobStore.write(current.workDir, current);
        }
        return _reportFor(
          current,
          RestoreOutcome.failed,
          failureReason: failure.reason,
        );
      } catch (error) {
        // 任何未预期异常也必须 fail-closed，不能留下"running"假象。
        current = current.copyWith(
          state: RestoreJobState.failed,
          currentStep: step,
          failureReason: 'unexpected_error',
          steps: _upsertStep(
            current.steps,
            RestoreStepResult(
              step: step,
              ok: false,
              detail: 'unexpected_error: ${error.runtimeType}',
            ),
          ),
          updatedAt: backupIso(_now()),
        );
        if (await Directory(current.workDir).exists()) {
          await _writeStateMarker(
            current,
            verified: false,
            outcome: RestoreJobState.failed,
          );
          await RestoreJobStore.write(current.workDir, current);
        }
        return _reportFor(
          current,
          RestoreOutcome.failed,
          failureReason: 'unexpected_error',
        );
      }
    }
    // 循环正常结束且 gate 已成功（gate 会把 state 置为 verified）。
    if (current.state == RestoreJobState.verified) {
      return _reportFor(current, RestoreOutcome.verified);
    }
    if (current.state == RestoreJobState.pendingVerification) {
      return _reportFor(
        current,
        RestoreOutcome.pendingVerification,
        failureReason: current.failureReason,
      );
    }
    final failure = _syntheticReportForJob(
      current,
      failureReason: current.failureReason ?? 'restore_incomplete',
      step: current.currentStep ?? restoreStepGate,
    );
    return failure;
  }

  int _startIndex(RestoreJob job) {
    if (job.state == RestoreJobState.verified) return restoreStepOrder.length;
    final currentStep = job.currentStep;
    if (currentStep != null) {
      final index = restoreStepOrder.indexOf(currentStep);
      if (index >= 0) return index;
    }
    final completed = job.completedSteps.toSet();
    for (var i = 0; i < restoreStepOrder.length; i++) {
      if (!completed.contains(restoreStepOrder[i])) return i;
    }
    return restoreStepOrder.length;
  }

  Future<_StepResult> _executeStep(String step, RestoreJob job) async {
    switch (step) {
      case restoreStepWorkdir:
        return _workdirStep(job);
      case restoreStepDigest:
        return _digestStep(job);
      case restoreStepDecrypt:
        return _decryptStep(job);
      case restoreStepIntegrity:
        return _integrityStep(job);
      case restoreStepForeignKeys:
        return _foreignKeysStep(job);
      case restoreStepMedia:
        return _mediaStep(job);
      case restoreStepEvidence:
        return _evidenceStep(job);
      case restoreStepReplay:
        return _replayStep(job);
      case restoreStepGate:
        return _gateStep(job);
      default:
        throw _StepFailure('unknown_step', detail: step);
    }
  }

  // --- 1) 隔离工作目录 -------------------------------------------------------

  Future<_StepResult> _workdirStep(RestoreJob job) async {
    try {
      final prepared = await prepareIsolatedRestoreDir(
        workDir: job.workDir,
        liveDataDir: _liveDataDir,
      );
      if (prepared != job.workDir) {
        throw const _StepFailure('work_dir_mismatch');
      }
    } on RestoreWorkDirException catch (error) {
      throw _StepFailure(error.reason, detail: error.detail);
    }
    // 目录已存在：立即写日志与未验证状态标记（守卫据此拒绝写打开）。
    await RestoreJobStore.write(job.workDir, job);
    await _writeStateMarker(
      job,
      verified: false,
      outcome: RestoreJobState.running,
    );
    return const _StepResult(detail: 'isolated');
  }

  // --- 2a) 密文摘要 ----------------------------------------------------------

  Future<_StepResult> _digestStep(RestoreJob job) async {
    final archive = File(job.archivePath);
    if (!await archive.exists()) {
      throw const _StepFailure('archive_missing');
    }
    final actual = await _sha256File(job.archivePath);
    if (actual != job.archiveSha256.toLowerCase()) {
      throw const _StepFailure(
        'digest_mismatch',
        detail: 'archive sha256 differs from the recorded value',
      );
    }
    return _StepResult(detail: actual);
  }

  // --- 2b) 隔离解密 + 严格 tar 解包 -----------------------------------------

  Future<_StepResult> _decryptStep(RestoreJob job) async {
    final workDir = job.workDir;
    final sep = Platform.pathSeparator;
    final staging = Directory('$workDir$sep.restore');
    await staging.create(recursive: true);
    final tarFile = File('${staging.path}${sep}archive.tar');
    try {
      await _decryptor.decrypt(
        archivePath: job.archivePath,
        outputTar: tarFile.path,
      );
    } on RestoreDecryptException catch (error) {
      throw _StepFailure(error.reason, detail: error.detail);
    } catch (_) {
      throw const _StepFailure('decrypt_failed');
    }
    Map<String, ({int size, String sha256})> members;
    try {
      members = await inspectBackupTar(tarFile);
    } on BackupTarException catch (error) {
      await _deleteQuietly(tarFile);
      throw _StepFailure('archive_invalid', detail: error.reason);
    }
    const requiredMembers = {
      backupDatabaseMember,
      backupKeyMember,
      backupManifestMember,
    };
    for (final name in requiredMembers) {
      if (!members.containsKey(name)) {
        await _deleteQuietly(tarFile);
        throw _StepFailure('archive_invalid', detail: 'missing member $name');
      }
    }
    final extracted = Directory('${staging.path}${sep}extracted');
    try {
      if (await extracted.exists()) await extracted.delete(recursive: true);
      await extractBackupTar(tarFile, extracted);
    } on BackupTarException catch (error) {
      await _deleteQuietly(tarFile);
      throw _StepFailure('archive_invalid', detail: error.reason);
    } on FileSystemException {
      await _deleteQuietly(tarFile);
      throw const _StepFailure('archive_extract_failed');
    }
    try {
      for (final name in requiredMembers) {
        final source = File(
          '${extracted.path}$sep${name.replaceAll('/', sep)}',
        );
        final target = File('$workDir$sep$name');
        await target.parent.create(recursive: true);
        await source.copy(target.path);
      }
      // 恢复出的 KEK 经普通文件复制落盘会带上 umask 默认权限（Linux 常为 0644），
      // 而 POSIX 上 readKekFile 以 0600-or-stricter 为 fail-closed 边界；这里把
      // 恢复目录里的 KEK 降到 0600，使后续完整性/解包步骤能读取真实密钥。
      try {
        await secureRestoredKekFile('$workDir$sep$backupKeyMember');
      } catch (_) {
        await _deleteQuietly(tarFile);
        throw const _StepFailure('kek_invalid');
      }
    } on FileSystemException {
      await _deleteQuietly(tarFile);
      throw const _StepFailure('archive_extract_failed');
    }
    // 明文 tar 用完即删；解出的明文媒体在 media 步骤结束后清理。
    await _deleteQuietly(tarFile);
    return _StepResult(detail: 'members=${members.length}');
  }

  // --- 3) integrity_check + KEK 解包 DEK -------------------------------------

  Future<_StepResult> _integrityStep(RestoreJob job) async {
    final sep = Platform.pathSeparator;
    final dbPath = '${job.workDir}${sep}host.sqlite';
    if (!await File(dbPath).exists()) {
      throw const _StepFailure('host_database_missing');
    }
    final sqlite3.Database db;
    try {
      db = sqlite3.sqlite3.open(dbPath, mode: sqlite3.OpenMode.readOnly);
    } on sqlite3.SqliteException {
      throw const _StepFailure('integrity_failed', detail: 'sqllite_open');
    }
    Uint8List? kek;
    Uint8List? dek;
    AesGcmColumnCipher? kekCipher;
    AesGcmColumnCipher? dekCipher;
    try {
      final integrity = db.select('PRAGMA integrity_check');
      if (integrity.length != 1 || integrity.single.values.single != 'ok') {
        throw const _StepFailure('integrity_failed');
      }
      final kekPath = '${job.workDir}${sep}host.sqlite.kek';
      if (!await File(kekPath).exists()) {
        throw const _StepFailure('kek_missing');
      }
      try {
        kek = await readKekFile(kekPath);
      } catch (_) {
        throw const _StepFailure('kek_invalid');
      }
      final hasKeyStore = db
          .select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'key_store'",
          )
          .isNotEmpty;
      if (!hasKeyStore) throw const _StepFailure('key_store_missing');
      final keyRows = db.select(
        "SELECT wrapped_dek FROM key_store WHERE id = 'primary' LIMIT 2",
      );
      if (keyRows.length != 1) {
        throw const _StepFailure('key_store_invalid');
      }
      final wrapped = keyRows.single['wrapped_dek'];
      if (wrapped is! String || wrapped.isEmpty) {
        throw const _StepFailure('key_store_invalid');
      }
      kekCipher = AesGcmColumnCipher(kek);
      final opened = kekCipher.decrypt(
        wrapped,
        aad: 'key_store:wrapped_dek:primary',
      );
      if (opened.isErr) {
        throw const _StepFailure('kek_unwrap_failed');
      }
      try {
        dek = Uint8List.fromList(base64Decode(opened.value));
      } on FormatException {
        throw const _StepFailure('dek_invalid');
      }
      if (dek.length != 32) {
        throw const _StepFailure('dek_invalid');
      }
      dekCipher = AesGcmColumnCipher(dek);
      final hasMessages = db
          .select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'messages'",
          )
          .isNotEmpty;
      if (hasMessages) {
        final sample = db.select(
          'SELECT message_id, body FROM messages ORDER BY rowid LIMIT 1',
        );
        if (sample.isNotEmpty) {
          final messageId = sample.single['message_id'];
          final body = sample.single['body'];
          if (messageId is! String || body is! String) {
            throw const _StepFailure('message_row_invalid');
          }
          final openedBody = dekCipher.decrypt(
            body,
            aad: 'messages:body:$messageId',
          );
          if (openedBody.isErr) {
            throw const _StepFailure('message_body_unreadable');
          }
          try {
            final decoded = jsonDecode(openedBody.value);
            if (decoded is! Map) {
              throw const _StepFailure('message_body_unreadable');
            }
          } on FormatException {
            throw const _StepFailure('message_body_unreadable');
          }
        }
      }
      return const _StepResult(detail: 'integrity_ok kek_unwrapped');
    } on sqlite3.SqliteException {
      // 数据库损坏/不可读：完整性/密钥探针一律 fail-closed。
      throw const _StepFailure('integrity_failed', detail: 'sqlite_error');
    } finally {
      kekCipher?.dispose();
      dekCipher?.dispose();
      if (kek != null) kek.fillRange(0, kek.length, 0);
      if (dek != null) dek.fillRange(0, dek.length, 0);
      db.close();
    }
  }

  // --- 4) foreign_key_check ---------------------------------------------------

  Future<_StepResult> _foreignKeysStep(RestoreJob job) async {
    final sep = Platform.pathSeparator;
    final db = sqlite3.sqlite3.open(
      '${job.workDir}${sep}host.sqlite',
      mode: sqlite3.OpenMode.readOnly,
    );
    try {
      final violations = db.select('PRAGMA foreign_key_check');
      if (violations.isNotEmpty) {
        final first = violations.first;
        throw _StepFailure(
          'foreign_key_violation',
          detail: 'table=${first['table']}',
        );
      }
      return const _StepResult(detail: 'foreign_keys_ok');
    } finally {
      db.close();
    }
  }

  // --- 5) 同点媒体清单校验 + 落位 --------------------------------------------

  Future<_StepResult> _mediaStep(RestoreJob job) async {
    final sep = Platform.pathSeparator;
    final workDir = job.workDir;
    final manifestFile = File('$workDir${sep}manifest.json');
    if (!await manifestFile.exists()) {
      throw const _StepFailure('manifest_missing');
    }
    BackupManifest manifest;
    try {
      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map) {
        throw const FormatException('manifest root is not an object');
      }
      manifest = BackupManifest.fromJson(decoded.cast<String, Object?>());
    } on FormatException catch (error) {
      throw _StepFailure('manifest_invalid', detail: error.message);
    }
    if (manifest.snapshotId != job.snapshotId) {
      throw const _StepFailure('manifest_snapshot_mismatch');
    }
    if (manifest.mismatch.isNotEmpty) {
      throw _StepFailure(
        'manifest_has_mismatch',
        detail: '${manifest.mismatch.length} recorded mismatches',
      );
    }
    final index = await _readMediaIndex('$workDir${sep}host.sqlite');
    final entries = <String, BackupMediaEntry>{};
    for (final entry in manifest.entries) {
      if (entry.kind != 'attachment' && entry.kind != 'vrm') {
        throw _StepFailure('media_kind_unknown', detail: entry.kind);
      }
      if (entries.containsKey(entry.id) ||
          manifest.missing.any((gap) => gap.id == entry.id)) {
        throw _StepFailure('manifest_invalid', detail: 'duplicate media id');
      }
      entries[entry.id] = entry;
    }
    final missingGaps = <String, BackupMediaGap>{};
    for (final gap in manifest.missing) {
      if (gap.kind != 'attachment' && gap.kind != 'vrm') {
        throw _StepFailure('media_kind_unknown', detail: gap.kind);
      }
      if (missingGaps.containsKey(gap.id)) {
        throw _StepFailure('manifest_invalid', detail: 'duplicate media gap');
      }
      missingGaps[gap.id] = gap;
    }

    final mediaMissing = <String>[];
    final extractedDir = '$workDir$sep.restore${sep}extracted';
    final placements = <({String source, String target})>[];
    // 归档成员白名单之外的多余媒体成员必须拒绝（防止夹带未登记内容）。
    final expectedMembers = <String>{
      backupDatabaseMember,
      backupKeyMember,
      backupManifestMember,
      for (final entry in manifest.entries) entry.member,
    };
    for (final root in const ['media', 'vrm']) {
      final rootDir = Directory('$extractedDir$sep$root');
      if (!await rootDir.exists()) continue;
      await for (final entity in rootDir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        final relative = entity.path
            .substring(extractedDir.length + 1)
            .replaceAll(sep, '/');
        if (!expectedMembers.contains(relative)) {
          throw _StepFailure('archive_unexpected_member', detail: relative);
        }
      }
    }

    // 索引里的每个对象都必须落在 manifest 的 entries 或 missing 中。
    for (final row in index.values) {
      final entry = entries[row.id];
      if (entry == null) {
        final gap = missingGaps[row.id];
        if (gap == null) {
          throw _StepFailure(
            'media_count_mismatch',
            detail: '${row.kind} ${row.id} missing from manifest',
          );
        }
        mediaMissing.add('${row.kind}:${row.id}');
        // manifest 记录缺失：确保最终目录里没有旧残留。
        final stray = File(
          '$workDir$sep${row.storageRoot}'
          '$sep${row.relPath.replaceAll('/', sep)}',
        );
        if (await stray.exists()) await _deleteQuietly(stray);
        continue;
      }
      if (entry.kind != row.kind) {
        throw _StepFailure(
          'media_index_mismatch',
          detail: '${row.id} kind mismatch',
        );
      }
      if (entry.ownerId != row.ownerId ||
          entry.storagePath != row.relPath ||
          entry.size != row.size ||
          entry.sha256.toLowerCase() != row.sha256.toLowerCase()) {
        throw _StepFailure(
          'media_index_mismatch',
          detail: '${row.kind} ${row.id} index differs from manifest',
        );
      }
      final source = File(
        '$extractedDir$sep${entry.member.replaceAll('/', sep)}',
      );
      if (!await source.exists()) {
        throw _StepFailure(
          'media_member_missing',
          detail: '${entry.member} missing from archive',
        );
      }
      final size = await source.length();
      if (size != entry.size) {
        throw _StepFailure(
          'media_digest_mismatch',
          detail: '${entry.id} size mismatch',
        );
      }
      final digest = await _sha256File(source.path);
      if (digest != entry.sha256.toLowerCase()) {
        throw _StepFailure(
          'media_digest_mismatch',
          detail: '${entry.id} sha256 mismatch',
        );
      }
      if (!_isSafeRelative(entry.storagePath)) {
        throw const _StepFailure('media_path_unsafe');
      }
      final target =
          '$workDir$sep${row.storageRoot}$sep'
          '${entry.storagePath.replaceAll('/', sep)}';
      placements.add((source: source.path, target: target));
    }
    // manifest 的每个条目/缺口都必须在恢复库里存在。
    for (final entry in manifest.entries) {
      if (!index.containsKey(entry.id)) {
        throw _StepFailure(
          'media_count_mismatch',
          detail: 'manifest entry ${entry.id} not in restored index',
        );
      }
    }
    for (final gap in manifest.missing) {
      if (!index.containsKey(gap.id)) {
        throw _StepFailure(
          'media_missing_index_mismatch',
          detail: 'manifest gap ${gap.id} not in restored index',
        );
      }
    }
    if (_strictMedia && mediaMissing.isNotEmpty) {
      throw _StepFailure(
        'media_missing',
        detail: '${mediaMissing.length} missing media objects (strict)',
      );
    }
    for (final placement in placements) {
      final target = File(placement.target);
      try {
        await target.parent.create(recursive: true);
        await File(placement.source).copy(placement.target);
      } on FileSystemException {
        throw const _StepFailure('media_write_failed');
      }
    }
    // 明文解包暂存区用完即删（.restore 仅含已被校验/落位的副本）。
    final staging = Directory('$workDir$sep.restore');
    if (await staging.exists()) {
      try {
        await staging.delete(recursive: true);
      } on FileSystemException {
        // 清理失败不影响已校验结果；.restore 不是数据目录内容。
      }
    }
    return _StepResult(
      detail: jsonEncode({
        'entries': manifest.entries.length,
        'missing': mediaMissing,
        'placed': placements.length,
      }),
      mediaMissing: mediaMissing,
    );
  }

  // --- 6) 证据门禁（关键）---------------------------------------------------

  Future<_StepResult> _evidenceStep(RestoreJob job) async {
    final verification = verifyEvidenceForRestore(
      evidenceDir: _evidenceDir,
      requiredSeq: job.snapshotEvidenceSeq,
    );
    if (!verification.ok) {
      throw _PendingVerification(verification);
    }
    return _StepResult(
      detail:
          'head_seq=${verification.headSeq} base_seq=${verification.baseSeq} '
          'entries=${verification.entryCount}',
      evidenceHeadSeq: verification.headSeq,
    );
  }

  // --- 7) 证据重放 ------------------------------------------------------------

  Future<_StepResult> _replayStep(RestoreJob job) async {
    final head = job.evidenceHeadSeq;
    if (head == null) {
      throw const _StepFailure('evidence_head_missing');
    }
    final sep = Platform.pathSeparator;
    final List<EvidenceEvent> events;
    try {
      events = readEvidenceEvents(
        evidenceDir: _evidenceDir,
        afterSeq: job.snapshotEvidenceSeq,
      );
    } catch (_) {
      throw const _StepFailure('evidence_unreadable');
    }
    try {
      final counts = await _replay.replay(
        restoredDatabasePath: '${job.workDir}${sep}host.sqlite',
        mediaDir: '${job.workDir}${sep}media',
        vrmDir: '${job.workDir}${sep}vrm',
        snapshotEvidenceSeq: job.snapshotEvidenceSeq,
        evidenceHeadSeq: head,
        events: events,
      );
      return _StepResult(detail: jsonEncode(counts.toJson()));
    } on RestoreReplayFailure catch (error) {
      throw _StepFailure(error.reason, detail: error.detail);
    } catch (error) {
      throw _StepFailure('replay_failed', detail: error.runtimeType.toString());
    }
  }

  // --- 8) 最终断言 + verified.json -------------------------------------------

  Future<_StepResult> _gateStep(RestoreJob job) async {
    final head = job.evidenceHeadSeq;
    if (head == null) {
      throw const _StepFailure('evidence_head_missing');
    }
    final List<EvidenceEvent> events;
    try {
      events = readEvidenceEvents(
        evidenceDir: _evidenceDir,
        afterSeq: job.snapshotEvidenceSeq,
      );
    } catch (_) {
      throw const _StepFailure('evidence_unreadable');
    }
    await _postReplayAssertions(job, events);
    final sep = Platform.pathSeparator;
    // 离开者的模型字节在重放中被清除：恢复后的状态是"模型缺失 → 默认形象"，
    // 在报告里如实列为缺失（vrm:<owner>/<asset>）。
    final departed = <String>{
      for (final event in events)
        if (event.kind == EvidenceKind.accountDeparted)
          event.payload['account_id'] as String,
    };
    final mediaMissing = <String>[...job.mediaMissing];
    if (departed.isNotEmpty) {
      final manifestFile = File('${job.workDir}${sep}manifest.json');
      if (await manifestFile.exists()) {
        try {
          final decoded = jsonDecode(await manifestFile.readAsString());
          if (decoded is Map) {
            final manifest = BackupManifest.fromJson(
              decoded.cast<String, Object?>(),
            );
            for (final entry in manifest.entries) {
              if (entry.kind == 'vrm' && departed.contains(entry.ownerId)) {
                final key = 'vrm:${entry.id}';
                if (!mediaMissing.contains(key)) mediaMissing.add(key);
              }
            }
          }
        } on FormatException {
          // 已在 media 步骤校验过清单；此处解析失败不改变已验证结论。
        }
      }
    }
    final dbSha = await _sha256File('${job.workDir}${sep}host.sqlite');
    final stepsForMarker = _upsertStep(
      job.steps,
      const RestoreStepResult(
        step: restoreStepGate,
        ok: true,
        detail: 'verified',
      ),
    );
    final marker = VerifiedMarker(
      jobId: job.jobId,
      snapshotId: job.snapshotId,
      archiveSha256: job.archiveSha256,
      dbSha256: dbSha,
      evidenceSeq: job.snapshotEvidenceSeq,
      evidenceHeadSeq: head,
      steps: stepsForMarker,
      verifiedAt: backupIso(_now()),
      mediaMissing: mediaMissing,
    );
    await RestoreDataDirGuard.writeVerifiedMarker(job.workDir, marker);
    await _writeStateMarker(
      job.copyWith(evidenceHeadSeq: head),
      verified: true,
      outcome: RestoreJobState.verified,
    );
    return _StepResult(
      detail: 'verified db_sha256=$dbSha',
      mediaMissing: mediaMissing,
    );
  }

  /// 重放后的最终断言：完整性/FK 重跑、墓碑对象确实不存在、离开者无可用授权、
  /// 投递不重复（回执或墓碑 + 槽位不可认领）、恢复库证据链与独立日志对齐。
  Future<void> _postReplayAssertions(
    RestoreJob job,
    List<EvidenceEvent> events,
  ) async {
    final sep = Platform.pathSeparator;
    final head = job.evidenceHeadSeq!;
    final db = sqlite3.sqlite3.open(
      '${job.workDir}${sep}host.sqlite',
      mode: sqlite3.OpenMode.readOnly,
    );
    void check(bool condition, String code, [String? detail]) {
      if (!condition) {
        throw _StepFailure('post_replay_$code', detail: detail);
      }
    }

    try {
      final integrity = db.select('PRAGMA integrity_check');
      check(
        integrity.length == 1 && integrity.single.values.single == 'ok',
        'integrity',
      );
      final foreignKeys = db.select('PRAGMA foreign_key_check');
      check(foreignKeys.isEmpty, 'foreign_keys');

      final tables = {
        for (final row in db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        ))
          row['name']! as String,
      };
      bool has(String table) => tables.contains(table);
      int count(String sql, List<Object?> args) =>
          (db.select(sql, args).single.values.first! as num).toInt();
      bool exists(String sql, List<Object?> args) =>
          db.select(sql, args).isNotEmpty;

      final departedOwnerIds = <String>{
        for (final event in events)
          if (event.kind == EvidenceKind.accountDeparted)
            event.payload['account_id'] as String,
      };
      final departures = <String, String?>{};
      for (final event in events) {
        final payload = event.payload;
        switch (event.kind) {
          case EvidenceKind.messageTombstone:
            final id = payload['item_id'] as String;
            if (has('messages')) {
              check(
                !exists('SELECT 1 FROM messages WHERE message_id = ?', [id]),
                'message_resurrected',
                'message=$id',
              );
            }
            if (has('owner_delete_tombstones')) {
              check(
                exists(
                  'SELECT 1 FROM owner_delete_tombstones '
                  "WHERE owner_id = ? AND kind = 'message' AND item_id = ?",
                  [payload['owner_id'], id],
                ),
                'message_tombstone_missing',
                'message=$id',
              );
            }
            break;
          case EvidenceKind.memoryTombstone:
            final id = payload['item_id'] as String;
            if (has('encrypted_memory')) {
              check(
                !exists('SELECT 1 FROM encrypted_memory WHERE id = ?', [id]),
                'memory_resurrected',
                'memory=$id',
              );
            }
            if (has('owner_delete_tombstones')) {
              check(
                exists(
                  'SELECT 1 FROM owner_delete_tombstones '
                  "WHERE owner_id = ? AND kind = 'memory' AND item_id = ?",
                  [payload['owner_id'], id],
                ),
                'memory_tombstone_missing',
                'memory=$id',
              );
            }
            break;
          case EvidenceKind.seqDeletion:
            if (has('message_seq_deletions')) {
              check(
                exists(
                  'SELECT 1 FROM message_seq_deletions '
                  'WHERE conversation_id = ? AND seq = ?',
                  [payload['conversation_id'], payload['seq']],
                ),
                'seq_deletion_missing',
              );
            }
            break;
          case EvidenceKind.ownerWatermark:
            if (has('owner_delete_watermarks')) {
              final rows = db.select(
                'SELECT sequence FROM owner_delete_watermarks '
                'WHERE owner_id = ? AND scope_key = ? AND kind = ?',
                [payload['owner_id'], payload['scope_key'], payload['kind']],
              );
              check(
                rows.isNotEmpty &&
                    (rows.single['sequence']! as num).toInt() >=
                        (payload['sequence']! as num).toInt(),
                'watermark_missing',
              );
            }
            break;
          case EvidenceKind.accountDeparted:
            departures[payload['account_id'] as String] =
                payload['ai_disposition'] as String?;
            break;
          case EvidenceKind.organismGrantRevoked:
            check(
              has('owner_ai_direct_grants') && has('ai_action_preferences'),
              'organism_tables_missing',
            );
            // 离开者偏好/授权已按权威 purge 清除，不要求恢复这些已删除行。
            if (departedOwnerIds.contains(payload['owner_id'])) break;
            final grantRows = db.select(
              'SELECT enabled, revision FROM owner_ai_direct_grants '
              'WHERE owner_account_id = ? AND ai_profile_id = ?',
              [payload['owner_id'], payload['ai_profile_id']],
            );
            // 授权行不存在本身即 fail-closed（无可用授权）；存在则必须已失效
            // 且代次不小于证据代次。
            check(
              grantRows.isEmpty ||
                  ((grantRows.single['enabled'] as num) == 0 &&
                      (grantRows.single['revision'] as num).toInt() >=
                          (payload['auth_epoch'] as num).toInt()),
              'organism_grant_not_revoked',
            );
            break;
          case EvidenceKind.organismActionRevoked:
            check(has('ai_action_preferences'), 'organism_tables_missing');
            if (departedOwnerIds.contains(payload['owner_id'])) break;
            final evidencePref = organismPreferenceFromWire(
              payload['preference'] as String?,
            );
            final prefRows = db.select(
              'SELECT preference, revision FROM ai_action_preferences '
              'WHERE owner_id = ? AND ai_profile_id = ? '
              'AND action_id = ? AND scope_id = ?',
              [
                payload['owner_id'],
                payload['ai_profile_id'],
                payload['action_id'],
                payload['scope_id'],
              ],
            );
            check(
              evidencePref != null &&
                  prefRows.isNotEmpty &&
                  (organismPreferenceStrictness(
                        organismPreferenceFromWire(
                          prefRows.single['preference'] as String?,
                        )!,
                      ) >=
                      organismPreferenceStrictness(evidencePref)) &&
                  (prefRows.single['revision'] as num).toInt() >=
                      (payload['revision'] as num).toInt(),
              'organism_preference_widened',
            );
            break;
          default:
            break;
        }
      }

      // 离开者：无可用设备/刷新令牌，账号已删除或停用；离开台账与回执存在；
      // 其 VRM 模型行不再存在（默认形象）。
      for (final entry in departures.entries) {
        final accountId = entry.key;
        if (has('account')) {
          final rows = db.select('SELECT disabled FROM account WHERE id = ?', [
            accountId,
          ]);
          if (rows.isNotEmpty) {
            check(
              (rows.single['disabled']! as num).toInt() == 1,
              'departed_account_active',
              'account=$accountId',
            );
          }
        }
        if (has('device')) {
          check(
            count('SELECT COUNT(*) FROM device WHERE account_id = ?', [
                  accountId,
                ]) ==
                0,
            'departed_device_remains',
            'account=$accountId',
          );
        }
        if (has('refresh_token')) {
          check(
            count(
                  'SELECT COUNT(*) FROM refresh_token WHERE device_id IN '
                  '(SELECT id FROM device WHERE account_id = ?)',
                  [accountId],
                ) ==
                0,
            'departed_token_remains',
            'account=$accountId',
          );
        }
        if (has('vrm_assets')) {
          check(
            count('SELECT COUNT(*) FROM vrm_assets WHERE owner_id = ?', [
                  accountId,
                ]) ==
                0,
            'departed_model_remains',
            'account=$accountId',
          );
        }
        if (has('departure_ledger')) {
          final columns = {
            for (final row in db.select(
              'PRAGMA table_info("departure_ledger")',
            ))
              row['name']! as String,
          };
          if (columns.contains('departed_at')) {
            final rows = db.select(
              'SELECT departed_at FROM departure_ledger WHERE account_id = ?',
              [accountId],
            );
            check(
              rows.isNotEmpty && rows.single['departed_at'] is String,
              'departure_ledger_missing',
              'account=$accountId',
            );
          } else {
            check(
              exists('SELECT 1 FROM departure_ledger WHERE account_id = ?', [
                accountId,
              ]),
              'departure_ledger_missing',
              'account=$accountId',
            );
          }
        }
        if (has('deletion_receipts')) {
          check(
            count(
                  'SELECT COUNT(*) FROM deletion_receipts WHERE account_id = ?',
                  [accountId],
                ) >=
                1,
            'departure_receipt_missing',
            'account=$accountId',
          );
        }
      }

      // 撤销与投递回执。
      for (final event in events) {
        final payload = event.payload;
        switch (event.kind) {
          case EvidenceKind.accountDisabled:
            if (has('account')) {
              final rows = db.select(
                'SELECT disabled FROM account WHERE id = ?',
                [payload['account_id']],
              );
              if (rows.isNotEmpty) {
                check(
                  (rows.single['disabled']! as num).toInt() == 1,
                  'account_not_disabled',
                  'account=${payload['account_id']}',
                );
              }
            }
            break;
          case EvidenceKind.deviceRevoked:
            final deviceId = payload['device_id'] as String;
            if (has('device')) {
              check(
                !exists('SELECT 1 FROM device WHERE id = ?', [deviceId]),
                'device_resurrected',
                'device=$deviceId',
              );
            }
            if (has('refresh_token')) {
              check(
                !exists('SELECT 1 FROM refresh_token WHERE device_id = ?', [
                  deviceId,
                ]),
                'refresh_token_resurrected',
                'device=$deviceId',
              );
            }
            break;
          case EvidenceKind.refreshTokenRevoked:
            final deviceId = payload['device_id'] as String;
            if (has('refresh_token')) {
              check(
                !exists('SELECT 1 FROM refresh_token WHERE device_id = ?', [
                  deviceId,
                ]),
                'refresh_token_resurrected',
                'device=$deviceId',
              );
            }
            break;
          case EvidenceKind.deliveryReceipt:
            if (payload['kind'] == EvidenceKind.receiptProactive) {
              final slotId = payload['slot_id'] as String;
              final ownerId = payload['owner_id'] as String;
              final aiProfileId = payload['ai_profile_id'] as String;
              final localDay = payload['local_day'] as String;
              final planSlot = payload['plan_slot'] as int;
              final occurrenceKey =
                  'occurrence:$ownerId|$aiProfileId|$localDay|$planSlot';
              final receiptState = has('proactive_receipts')
                  ? db.select(
                      'SELECT state FROM proactive_receipts WHERE slot_id = ?',
                      [slotId],
                    )
                  : const <sqlite3.Row>[];
              final tombstone =
                  has('delivery_tombstones') &&
                  exists(
                    "SELECT 1 FROM delivery_tombstones WHERE kind = 'proactive_slot' "
                    'AND key IN (?, ?)',
                    ['slot:$slotId', occurrenceKey],
                  );
              if (receiptState.isEmpty) {
                check(
                  tombstone,
                  'delivery_receipt_not_replayed',
                  'slot=$slotId',
                );
              } else {
                check(
                  receiptState.single['state'] == 'sent',
                  'delivery_receipt_state',
                  'slot=$slotId',
                );
                check(
                  count(
                        'SELECT COUNT(*) FROM proactive_receipts '
                        'WHERE owner_id = ? AND ai_profile_id = ? AND '
                        "local_day = ? AND plan_slot = ? AND state = 'sent'",
                        [ownerId, aiProfileId, localDay, planSlot],
                      ) ==
                      1,
                  'delivery_duplicate_visible_plan',
                  'slot=$slotId',
                );
              }
              if (has('proactive_slots')) {
                final slotRows = db.select(
                  'SELECT state FROM proactive_slots WHERE slot_id = ?',
                  [slotId],
                );
                if (slotRows.isNotEmpty) {
                  final slotState = slotRows.single['state'] as String;
                  check(
                    slotState == 'committed' || slotState == 'terminal',
                    'delivery_slot_reclaimable',
                    'slot=$slotId state=$slotState',
                  );
                }
              }
            } else if (payload['kind'] == EvidenceKind.receiptAgentWriteback) {
              final key = payload['operation_key'] as String;
              final receiptExists =
                  has('agent_writeback_receipts') &&
                  exists(
                    'SELECT 1 FROM agent_writeback_receipts '
                    'WHERE operation_key = ?',
                    [key],
                  );
              final tombstone =
                  has('delivery_tombstones') &&
                  exists(
                    "SELECT 1 FROM delivery_tombstones "
                    "WHERE kind = 'agent_writeback' AND key = ?",
                    ['operation:$key'],
                  );
              check(
                receiptExists || tombstone,
                'writeback_receipt_not_replayed',
                'operation=$key',
              );
            } else {
              check(false, 'delivery_receipt_kind');
            }
            break;
          default:
            break;
        }
      }

      // 恢复库证据链对齐：outbox 最大值与检查点都等于独立日志 head。
      if (has('evidence_outbox')) {
        final maxSeq = count(
          'SELECT COALESCE(MAX(seq), 0) FROM evidence_outbox',
          const [],
        );
        check(
          maxSeq == head,
          'evidence_outbox_not_aligned',
          'max=$maxSeq head=$head',
        );
        if (has('evidence_checkpoint')) {
          final checkpoint = count(
            'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
            const [],
          );
          check(
            checkpoint == head,
            'evidence_checkpoint_not_aligned',
            'checkpoint=$checkpoint head=$head',
          );
        } else {
          check(false, 'evidence_checkpoint_missing');
        }
        final afterSnapshot = count(
          'SELECT COUNT(*) FROM evidence_outbox WHERE seq > ?',
          [job.snapshotEvidenceSeq],
        );
        check(
          afterSnapshot >= events.length,
          'evidence_outbox_short',
          'count=$afterSnapshot events=${events.length}',
        );
        // 证据完整性：事件列表必须严格升序连续且覆盖到独立日志的 evidenceHeadSeq；
        // 尾部缺事件（列表短于 head - snapshotEvidenceSeq）同样视为证据不足。
        var expectedSeq = job.snapshotEvidenceSeq + 1;
        for (final event in events) {
          check(
            event.seq == expectedSeq,
            'evidence_event_sequence',
            'expected=$expectedSeq got=${event.seq}',
          );
          expectedSeq++;
        }
        if (head > job.snapshotEvidenceSeq) {
          check(
            expectedSeq - 1 == head,
            'evidence_events_incomplete',
            'last=${expectedSeq - 1} head=$head',
          );
        }

        // R3/G7 PR2 恢复屏障核对：快照里的执行权租约不得比独立证据更"新"
        // （旧快照恢复后旧端不能续租/领取/提交）。证据里出现过 read_only 的
        // 租约，恢复库里必须仍是 read_only。
        if (has('agent_execution_leases')) {
          final leaseRows = db.select(
            'SELECT owner_id, ai_id, generation, state '
            'FROM agent_execution_leases',
          );
          final evidenceByPair = <String, (int, String)>{};
          for (final event in events) {
            if (event.kind != EvidenceKind.agentExecutionLease) continue;
            final payload = event.payload;
            final key =
                '${payload['owner_id']}|${payload['ai_id']}';
            final generation = payload['generation'] as int? ?? 0;
            final state = payload['state'] as String? ?? 'active';
            final current = evidenceByPair[key];
            final maxGeneration =
                current == null
                ? generation
                : (generation > current.$1 ? generation : current.$1);
            final stateNow = state == 'read_only'
                ? 'read_only'
                : (current?.$2 ?? state);
            evidenceByPair[key] = (maxGeneration, stateNow);
          }
          for (final row in leaseRows) {
            final key = '${row['owner_id']}|${row['ai_id']}';
            final evidence = evidenceByPair[key];
            if (evidence == null) continue;
            final restoredGeneration = row['generation'] as int;
            check(
              restoredGeneration >= evidence.$1,
              'execution_lease_not_aligned',
              'pair=$key restored=$restoredGeneration evidence=${evidence.$1}',
            );
            if (evidence.$2 == 'read_only') {
              check(
                row['state'] == 'read_only',
                'execution_lease_not_readonly',
                'pair=$key state=${row['state']}',
              );
            }
          }
        }
      } else {
        check(false, 'evidence_outbox_missing');
      }
    } finally {
      db.close();
    }
  }

  // --- helpers ----------------------------------------------------------------

  Future<Map<String, _MediaIndexRow>> _readMediaIndex(String path) async {
    sqlite3.Database? db;
    try {
      db = sqlite3.sqlite3.open(path, mode: sqlite3.OpenMode.readOnly);
    } catch (_) {
      throw const _StepFailure('media_index_unreadable');
    }
    try {
      final tables = {
        for (final row in db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        ))
          row['name']! as String,
      };
      final result = <String, _MediaIndexRow>{};
      if (tables.contains('attachments')) {
        for (final row in db.select(
          'SELECT id, owner_account_id, size, sha256, rel_path FROM attachments',
        )) {
          final id = row['id']! as String;
          result[id] = _MediaIndexRow(
            kind: 'attachment',
            id: id,
            ownerId: row['owner_account_id']! as String,
            size: (row['size']! as num).toInt(),
            sha256: row['sha256']! as String,
            relPath: row['rel_path']! as String,
            storageRoot: 'media',
          );
        }
      }
      if (tables.contains('vrm_assets')) {
        for (final row in db.select(
          'SELECT owner_id, asset_id, sha256, size_bytes FROM vrm_assets',
        )) {
          final ownerId = row['owner_id']! as String;
          final assetId = row['asset_id']! as String;
          final size = (row['size_bytes']! as num).toInt();
          final sha = row['sha256'] as String? ?? '';
          if (size <= 0 || sha.isEmpty) continue; // 草稿/未发布模型不参与备份
          final id = '$ownerId/$assetId';
          result[id] = _MediaIndexRow(
            kind: 'vrm',
            id: id,
            ownerId: ownerId,
            size: size,
            sha256: sha,
            relPath: '$ownerId/$assetId.glb',
            storageRoot: 'vrm',
          );
        }
      }
      return result;
    } finally {
      db.close();
    }
  }

  Future<void> _writeStateMarker(
    RestoreJob job, {
    required bool verified,
    required String outcome,
  }) async {
    await RestoreDataDirGuard.writeStateMarker(
      job.workDir,
      RestoreStateMarker(
        jobId: job.jobId,
        snapshotId: job.snapshotId,
        archiveSha256: job.archiveSha256,
        verified: verified,
        evidenceSeq: job.snapshotEvidenceSeq,
        evidenceHeadSeq: job.evidenceHeadSeq,
        outcome: outcome,
        updatedAt: backupIso(_now()),
      ),
    );
  }

  RestoreVerifyReport _reportFor(
    RestoreJob job,
    RestoreOutcome outcome, {
    String? failureReason,
  }) => RestoreVerifyReport(
    archiveSha256: job.archiveSha256,
    snapshotId: job.snapshotId,
    evidenceSeq: job.snapshotEvidenceSeq,
    outcome: outcome,
    steps: job.steps,
    evidenceHeadSeq: job.evidenceHeadSeq,
    failureReason: failureReason,
    mediaMissing: job.mediaMissing,
  );

  RestoreVerifyReport _syntheticReport(
    BackupVerifyRequest request, {
    required String failureReason,
    required String step,
    String? detail,
  }) => RestoreVerifyReport(
    archiveSha256: request.expectedSha256.toLowerCase(),
    snapshotId: request.snapshotId,
    evidenceSeq: request.evidenceSeq,
    outcome: RestoreOutcome.failed,
    steps: [
      RestoreStepResult(
        step: step,
        ok: false,
        detail: detail == null ? failureReason : '$failureReason: $detail',
      ),
    ],
    failureReason: failureReason,
  );

  RestoreVerifyReport _syntheticReportForJob(
    RestoreJob job, {
    required String failureReason,
    required String step,
  }) => _reportFor(
    job.copyWith(
      steps: _upsertStep(
        job.steps,
        RestoreStepResult(step: step, ok: false, detail: failureReason),
      ),
      state: RestoreJobState.failed,
    ),
    RestoreOutcome.failed,
    failureReason: failureReason,
  );
}

List<RestoreStepResult> _upsertStep(
  List<RestoreStepResult> steps,
  RestoreStepResult next,
) {
  final result = <RestoreStepResult>[];
  var replaced = false;
  for (final step in steps) {
    if (step.step == next.step) {
      result.add(next);
      replaced = true;
    } else {
      result.add(step);
    }
  }
  if (!replaced) result.add(next);
  return List.unmodifiable(result);
}

bool _isSafeRelative(String path) {
  if (path.isEmpty) return false;
  if (path.startsWith('/') || path.startsWith('\\')) return false;
  if (path.length >= 2 && path[1] == ':') return false;
  for (final segment in path.replaceAll('\\', '/').split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') return false;
    if (segment.contains('\x00')) return false;
  }
  return true;
}

Future<String> _sha256File(String path) async {
  final digest = await sha256.bind(File(path).openRead()).single;
  return digest.toString();
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // best effort
  }
}

String _randomSuffix() {
  final random = Random.secure();
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return List.generate(
    8,
    (_) => alphabet[random.nextInt(alphabet.length)],
  ).join();
}

final class _MediaIndexRow {
  const _MediaIndexRow({
    required this.kind,
    required this.id,
    required this.ownerId,
    required this.size,
    required this.sha256,
    required this.relPath,
    required this.storageRoot,
  });

  final String kind;
  final String id;
  final String ownerId;
  final int size;
  final String sha256;
  final String relPath;
  final String storageRoot;
}
