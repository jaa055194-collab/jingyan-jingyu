/// R3/E2：离开作业（FR-64 / FR-65 / AC-15 / NFR-11）。
///
/// 持久化状态机（`departure_jobs`）：
/// `preflight → quiescing(冻结认领) → revoking(撤销授权) → purging(清理) →
/// blobs(独占 blob 删除) → receipting(回执/台账/审计) → done`。
///
/// 设计要点：
/// * **先验证再冻结**：`preflight` 与 purge 走同一删除计划但在提交前回滚；
///   显式拒绝（管理员带 AI、无接管运营者、不可变数据阻塞）发生在任何冻结/
///   撤销之前，不留下已停用/已吊销的账号，也不写回执/审计。
/// * **步骤即事务**：冻结/撤销/清理各自与计数、状态在**同一事务**内落盘
///   （`cleaned_json`），崩溃/中断后 resume 从缺失的步骤继续，不重复清理、
///   不丢已处理计数。
/// * **幂等重复离开**：`state='done'` 时重复 depart 直接返回已存
///   `receipt_json`（同一 `receiptId`），不再 purge、不再写审计；`resume` 对
///   失败 blob 做重试并刷新回执（同 `receiptId`，不重复清理/审计）。
/// * **回执诚实**：cleaned（实际处理计数）/ pending（共享附件保留、待轮转备份、
///   待重试 blob）/ failed（blob 删除失败原因），只含标识/计数/原因，不含正文。
///
/// 无 1333 迁移（旧库/缩减测试迁移集）时退化为一次性流程：仍执行
/// preflight→freeze→revoke→purge，但不写 `departure_jobs`/`deletion_receipts`。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import 'departure.dart';
import 'departure_job_store.dart';
import 'sqlite_departure_store.dart';

/// 离开作业步骤（顺序固定；测试可在步骤边界注入中断）。
enum DepartureJobStep { preflight, quiescing, revoking, purging, blobs, receipting }

/// 离开作业只读状态（管理端/验收观测；不含正文）。
class DepartureJobStatus {
  const DepartureJobStatus({
    required this.accountId,
    required this.aiDisposition,
    required this.state,
    required this.failureReason,
    required this.retentionState,
    required this.cleaned,
    required this.pending,
    required this.failed,
    required this.receipt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String accountId;
  final String aiDisposition;

  /// frozen | cleaning | done | failed。
  final String state;
  final String? failureReason;
  final String retentionState;
  final Map<String, Object?> cleaned;
  final List<Map<String, Object?>> pending;
  final List<Map<String, Object?>> failed;
  final DepartureReceipt? receipt;
  final String createdAt;
  final String updatedAt;

  bool get isDone => state == DepartureJobStates.done;

  Map<String, Object?> toJson() => <String, Object?>{
    'accountId': accountId,
    'aiDisposition': aiDisposition,
    'state': state,
    'failureReason': failureReason,
    'retentionState': retentionState,
    'cleaned': cleaned,
    'pending': pending,
    'failed': failed,
    'receipt': receipt?.toJson(),
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };
}

/// 离开作业执行器（持久化、可恢复、幂等）。
class DepartureJob {
  DepartureJob({
    required SqliteDepartureStore store,
    this.clock = const SystemClock(),
    AuditLog? audit,
    SqliteDepartureJobStore? jobStore,
    this.onBeforeStep,
  }) : _store = store,
       _audit = audit,
       _jobStore =
           jobStore ?? SqliteDepartureJobStore(database: store.database);

  final SqliteDepartureStore _store;
  final SqliteDepartureJobStore _jobStore;
  final AuditLog? _audit;
  final Clock clock;

  /// 测试接缝：每个步骤开始前调用；抛异常可模拟该步骤前的中断/崩溃。
  final Future<void> Function(DepartureJobStep step)? onBeforeStep;

  Future<void> _before(DepartureJobStep step) async {
    final hook = onBeforeStep;
    if (hook != null) await hook(step);
  }

  /// 离开（幂等）：首次执行全流程；中断/失败的作业在此继续；已完成作业返回
  /// 已存回执（不重复清理、不重复审计）。
  Future<Result<DepartureReceipt>> depart({
    required String accountId,
    required AiDisposition aiDisposition,
  }) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    try {
      return await _run(
        accountId: accountId,
        requested: aiDisposition,
        resumeOnly: false,
      );
    } on DepartureRefused catch (refused) {
      await _markFailed(accountId, refused.reason);
      return err(FailureCode.conflict, refused.reason);
    } catch (error) {
      await _markFailed(accountId, 'internal_error:${error.runtimeType}');
      return err(FailureCode.internal, '离开未完成');
    }
  }

  /// 恢复作业（幂等）。无作业 → notFound；已完成作业无失败项 → 返回已存
  /// 回执（no-op）；已完成但有失败 blob → 仅重试 blob 并刷新回执。
  Future<Result<DepartureReceipt>> resume(String accountId) async {
    if (accountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    try {
      return await _run(
        accountId: accountId,
        requested: null,
        resumeOnly: true,
      );
    } on DepartureRefused catch (refused) {
      await _markFailed(accountId, refused.reason);
      return err(FailureCode.conflict, refused.reason);
    } catch (error) {
      await _markFailed(accountId, 'internal_error:${error.runtimeType}');
      return err(FailureCode.internal, '离开未完成');
    }
  }

  /// 只读状态（无 1333 schema 或无作业 → null）。
  Future<DepartureJobStatus?> status(String accountId) async {
    if (!await _jobStore.hasSchema()) return null;
    final job = await _jobStore.read(accountId);
    if (job == null) return null;
    return DepartureJobStatus(
      accountId: job.accountId,
      aiDisposition: job.aiDisposition,
      state: job.state,
      failureReason: job.failureReason,
      retentionState: job.retentionState,
      cleaned: job.cleaned,
      pending: job.pending,
      failed: job.failed,
      receipt: _receiptFromJob(job),
      createdAt: job.createdAt,
      updatedAt: job.updatedAt,
    );
  }

  // --- 主流程 -----------------------------------------------------------------

  Future<Result<DepartureReceipt>> _run({
    required String accountId,
    required AiDisposition? requested,
    required bool resumeOnly,
  }) async {
    final schemaReady = await _jobStore.hasSchema();
    var job = schemaReady ? await _jobStore.read(accountId) : null;
    if (resumeOnly && job == null) {
      return err(FailureCode.notFound, '没有可恢复的离开作业');
    }
    // 已完成的作业：返回已存回执（同一 receiptId）；不重复清理/审计。
    if (job != null && job.isDone) {
      return _doneResult(
        job,
        requested: requested,
        resumeOnly: resumeOnly,
      );
    }
    if (!schemaReady) {
      return _runWithoutJobSchema(
        accountId: accountId,
        disposition: requested ?? AiDisposition.delete,
      );
    }

    final disposition = _disposition(job, requested);
    var cleaned = job == null
        ? <String, Object?>{}
        : Map<String, Object?>.of(job.cleaned);

    // 1) 预检：清理未提交前先验证计划可执行；拒绝时不冻结/不撤销/不建作业行。
    if (cleaned['purgedAt'] == null) {
      await _before(DepartureJobStep.preflight);
      try {
        await _store.preflight(accountId, aiDisposition: disposition);
      } on DepartureRefused catch (refused) {
        await _markFailed(accountId, refused.reason);
        return err(FailureCode.conflict, refused.reason);
      }
    }

    // 2) 建立作业行（已有则继续；并发创建时以库中行为准）。
    if (job == null) {
      final nowIso = clock.now().toUtc().toIso8601String();
      await _jobStore.begin(
        accountId: accountId,
        aiDisposition: disposition.name,
        nowIso: nowIso,
      );
      job = await _jobStore.read(accountId);
      if (job == null) {
        return err(FailureCode.internal, '离开未完成');
      }
      if (job.isDone) {
        return _doneResult(
          job,
          requested: requested,
          resumeOnly: false,
        );
      }
      cleaned = Map<String, Object?>.of(job.cleaned);
    }
    final effectiveDisposition = _disposition(job, requested);

    // 3) 冻结新任务认领（与计数/状态同事务）。
    if (cleaned['frozen'] == null) {
      await _before(DepartureJobStep.quiescing);
      await _store.freezeTaskClaims(
        accountId,
        now: clock.now().toUtc(),
        persistJob: true,
      );
      job = (await _jobStore.read(accountId))!;
      cleaned = Map<String, Object?>.of(job.cleaned);
      if (cleaned['frozen'] == null) {
        throw StateError('departure_job_missing_frozen');
      }
    }

    // 4) 撤销授权与在途执行资格（与计数同事务）。
    if (cleaned['revoked'] == null) {
      await _before(DepartureJobStep.revoking);
      await _store.revokeAuthorization(
        accountId,
        now: clock.now().toUtc(),
        persistJob: true,
      );
      job = (await _jobStore.read(accountId))!;
      cleaned = Map<String, Object?>.of(job.cleaned);
      if (cleaned['revoked'] == null) {
        throw StateError('departure_job_missing_revoked');
      }
    }

    // 5) 真实清理（与计数/保留清单同事务提交）。
    if (cleaned['purgedAt'] == null) {
      await _before(DepartureJobStep.purging);
      await _store.purgeWithDetails(
        accountId,
        aiDisposition: effectiveDisposition,
        persistJob: true,
        now: clock.now().toUtc(),
      );
      job = (await _jobStore.read(accountId))!;
      cleaned = Map<String, Object?>.of(job.cleaned);
      if (cleaned['purgedAt'] == null) {
        throw StateError('departure_job_missing_purge');
      }
    }

    // 6) 独占 blob 删除（逐项结果；失败/未尝试可重试；已删除不重删）。
    final entries = _blobEntriesOf(cleaned);
    final existing = _blobResultsOf(cleaned);
    if (existing.length < entries.length ||
        existing.any((result) => !result.isCleaned)) {
      await _before(DepartureJobStep.blobs);
      final retried = await _store.deleteBlobsDetailed(entries);
      final merged = _mergeBlobResults(existing, retried);
      final updatedAt = clock.now().toUtc().toIso8601String();
      cleaned = await _jobStore.updateCleaned(
        accountId: accountId,
        fields: <String, Object?>{
          'blobResults': [for (final result in merged) result.toJson()],
        },
        state: DepartureJobStates.cleaning,
        updatedAt: updatedAt,
      );
      job = (await _jobStore.read(accountId))!;
      cleaned = Map<String, Object?>.of(job.cleaned);
    }

    // 7) 回执 + 台账 + 审计（同一事务写回执/台账/作业完成态）。
    return _completeReceipt(
      accountId: accountId,
      disposition: effectiveDisposition,
      cleaned: cleaned,
      runReceiptingHook: true,
    );
  }

  /// 已完成作业的处理：返回已存回执；`resume` 且存在失败项时重试 blob。
  Future<Result<DepartureReceipt>> _doneResult(
    DepartureJobRecord job, {
    required AiDisposition? requested,
    required bool resumeOnly,
  }) async {
    final stored = _receiptFromJob(job);
    if (stored == null) {
      // receipt_json 损坏/缺失：以已存 cleaned 计数重建并补写回执（不重跑清理）。
      return _completeReceipt(
        accountId: job.accountId,
        disposition: _disposition(job, requested),
        cleaned: Map<String, Object?>.of(job.cleaned),
        runReceiptingHook: false,
      );
    }
    if (resumeOnly && stored.failed.isNotEmpty) {
      final refreshed = await _retryFailedBlobs(job, stored);
      if (refreshed != null) {
        await _ensureAudit(refreshed, justCompleted: false);
        return Ok(refreshed);
      }
    }
    await _ensureAudit(stored, justCompleted: false);
    return Ok(stored);
  }

  /// 对已完成的作业重试失败的 blob 删除；有变化时刷新回执（同一 receiptId /
  /// generatedAt / departedAt / 轮转到期日），不重复清理、不重复审计。
  Future<DepartureReceipt?> _retryFailedBlobs(
    DepartureJobRecord job,
    DepartureReceipt stored,
  ) async {
    var cleaned = Map<String, Object?>.of(job.cleaned);
    final entries = _blobEntriesOf(cleaned);
    final existing = _blobResultsOf(cleaned);
    if (entries.isEmpty || existing.every((result) => result.isCleaned)) {
      return null;
    }
    await _before(DepartureJobStep.blobs);
    final retried = await _store.deleteBlobsDetailed(entries);
    final merged = _mergeBlobResults(existing, retried);
    final updatedAt = clock.now().toUtc().toIso8601String();
    cleaned = await _jobStore.updateCleaned(
      accountId: job.accountId,
      fields: <String, Object?>{
        'blobResults': [for (final result in merged) result.toJson()],
      },
      updatedAt: updatedAt,
    );
    final storedRetentionDays =
        (stored.retention['retentionDays'] as num?)?.toInt();
    final retentionDays =
        storedRetentionDays ?? await _store.backupRetentionDays();
    final refreshed = _buildReceipt(
      accountId: job.accountId,
      disposition: _disposition(job, null),
      cleaned: cleaned,
      generatedAt: stored.generatedAt,
      departedAt: stored.departedAt,
      backupRotationDueAt: stored.backupRotationDueAt,
      retentionState: stored.retentionState,
      retentionDays: retentionDays,
    );
    if (_samePendingAndFailed(stored, refreshed)) {
      // 重试未改变结果：不重写回执（保持原 stored 的可核对结果）。
      return null;
    }
    final progress = jsonEncode(<String, Object?>{
      'steps': const <String, String>{
        'preflight': 'passed',
        'quiescing': 'done',
        'revoking': 'done',
        'purging': 'done',
        'blobs': 'retried',
        'receipting': 'done',
      },
      'updatedAt': updatedAt,
    });
    await _jobStore.persistReceipt(
      receipt: refreshed,
      cleaned: cleaned,
      pending: refreshed.pending,
      failed: refreshed.failed,
      progressJson: progress,
      updatedAt: updatedAt,
    );
    return refreshed;
  }

  /// 无 1333 schema 的退化流程：仍先预检，再冻结/撤销/清理，一次性返回回执。
  Future<Result<DepartureReceipt>> _runWithoutJobSchema({
    required String accountId,
    required AiDisposition disposition,
  }) async {
    try {
      await _before(DepartureJobStep.preflight);
      await _store.preflight(accountId, aiDisposition: disposition);
    } on DepartureRefused catch (refused) {
      return err(FailureCode.conflict, refused.reason);
    }
    try {
      await _before(DepartureJobStep.quiescing);
      final frozen = await _store.freezeTaskClaims(
        accountId,
        now: clock.now().toUtc(),
      );
      await _before(DepartureJobStep.revoking);
      final revoked = await _store.revokeAuthorization(
        accountId,
        now: clock.now().toUtc(),
      );
      await _before(DepartureJobStep.purging);
      final now = clock.now().toUtc();
      final outcome = await _store.purgeWithDetails(
        accountId,
        aiDisposition: disposition,
        now: now,
      );
      final cleaned = <String, Object?>{
        'frozen': frozen,
        'revoked': revoked,
        'purgedAt': now.toIso8601String(),
        'counts': outcome.counts,
        'momentsAnonymized': outcome.momentsAnonymized,
        'retainedShared': [
          for (final item in outcome.retainedShared) item.toJson(),
        ],
        'blobEntries': const <Object?>[],
        'blobResults': [
          for (final result in outcome.blobResults) result.toJson(),
        ],
      };
      final retentionDays = await _store.backupRetentionDays();
      final receipt = _buildReceipt(
        accountId: accountId,
        disposition: disposition,
        cleaned: cleaned,
        generatedAt: now,
        departedAt: now,
        backupRotationDueAt: now.add(Duration(days: retentionDays)),
        retentionState: BackupRetentionState.pendingRotation,
        retentionDays: retentionDays,
      );
      await _ensureAudit(receipt, justCompleted: true);
      return Ok(receipt);
    } on DepartureRefused catch (refused) {
      return err(FailureCode.conflict, refused.reason);
    } catch (_) {
      return err(FailureCode.internal, '离开未完成');
    }
  }

  // --- 回执构造与持久化 -------------------------------------------------------

  Future<Result<DepartureReceipt>> _completeReceipt({
    required String accountId,
    required AiDisposition disposition,
    required Map<String, Object?> cleaned,
    required bool runReceiptingHook,
  }) async {
    final now = clock.now().toUtc();
    final nowIso = now.toIso8601String();
    final retentionDays = await _store.backupRetentionDays();
    final dueAt = now.add(Duration(days: retentionDays));
    final receipt = _buildReceipt(
      accountId: accountId,
      disposition: disposition,
      cleaned: cleaned,
      generatedAt: now,
      departedAt: now,
      backupRotationDueAt: dueAt,
      retentionState: BackupRetentionState.pendingRotation,
      retentionDays: retentionDays,
    );
    if (runReceiptingHook) await _before(DepartureJobStep.receipting);
    final progress = jsonEncode(<String, Object?>{
      'steps': const <String, String>{
        'preflight': 'passed',
        'quiescing': 'done',
        'revoking': 'done',
        'purging': 'done',
        'blobs': 'done',
        'receipting': 'done',
      },
      'updatedAt': nowIso,
    });
    await _jobStore.persistReceipt(
      receipt: receipt,
      cleaned: cleaned,
      pending: receipt.pending,
      failed: receipt.failed,
      progressJson: progress,
      updatedAt: nowIso,
    );
    await _ensureAudit(receipt, justCompleted: true);
    return Ok(receipt);
  }

  DepartureReceipt _buildReceipt({
    required String accountId,
    required AiDisposition disposition,
    required Map<String, Object?> cleaned,
    required DateTime generatedAt,
    required DateTime departedAt,
    required DateTime backupRotationDueAt,
    required BackupRetentionState retentionState,
    required int retentionDays,
  }) {
    final counts = <String, int>{
      for (final entry
          in (((cleaned['counts'] as Map?) ?? const <Object?, Object?>{}))
              .entries)
        if (entry.key is String && entry.value is num)
          entry.key! as String: (entry.value! as num).toInt(),
    };
    final moments = (cleaned['momentsAnonymized'] as num?)?.toInt() ?? 0;
    final results = _blobResultsOf(cleaned);
    final pending = _buildPending(
      cleaned: cleaned,
      results: results,
      retentionState: retentionState,
      rotationDueAt: backupRotationDueAt,
      retentionDays: retentionDays,
    );
    final failed = _buildFailed(results);
    return DepartureReceipt(
      accountId: accountId,
      receiptId: departureReceiptId(accountId),
      generatedAt: generatedAt,
      departedAt: departedAt,
      objectCounts: Map<String, int>.unmodifiable(counts),
      momentsAnonymized: moments,
      aiDisposition: disposition,
      backupRotationDueAt: backupRotationDueAt,
      notice: DepartureService.honestNotice,
      cleaned: _cleanedForReceipt(cleaned, counts, moments, results),
      pending: List<Map<String, Object?>>.unmodifiable(pending),
      failed: List<Map<String, Object?>>.unmodifiable(failed),
      retentionState: retentionState,
      retention: Map<String, Object?>.unmodifiable(<String, Object?>{
        'state': retentionState.name,
        'rotationDueAt': backupRotationDueAt.toUtc().toIso8601String(),
        'retentionDays': retentionDays,
      }),
    );
  }

  Map<String, Object?> _cleanedForReceipt(
    Map<String, Object?> cleaned,
    Map<String, int> counts,
    int moments,
    List<DepartureBlobResult> results,
  ) {
    var deleted = 0;
    var alreadyAbsent = 0;
    var failedCount = 0;
    var notAttempted = 0;
    for (final result in results) {
      switch (result.status) {
        case DepartureBlobResult.deleted:
          deleted++;
        case DepartureBlobResult.alreadyAbsent:
          alreadyAbsent++;
        case DepartureBlobResult.failed:
          failedCount++;
        default:
          notAttempted++;
      }
    }
    final frozen = (cleaned['frozen'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    final revoked = (cleaned['revoked'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    final retained = (cleaned['retainedShared'] as List?) ?? const <Object?>[];
    return <String, Object?>{
      'counts': Map<String, int>.unmodifiable(counts),
      'momentsAnonymized': moments,
      'frozen': Map<String, Object?>.unmodifiable(frozen),
      'revoked': Map<String, Object?>.unmodifiable(revoked),
      'blobs': <String, Object?>{
        'total': results.length,
        'deleted': deleted,
        'alreadyAbsent': alreadyAbsent,
        'failed': failedCount,
        'notAttempted': notAttempted,
      },
      'retainedSharedCount': retained.length,
      'purgedAt': cleaned['purgedAt'],
    };
  }

  List<Map<String, Object?>> _buildPending({
    required Map<String, Object?> cleaned,
    required List<DepartureBlobResult> results,
    required BackupRetentionState retentionState,
    required DateTime rotationDueAt,
    required int retentionDays,
  }) {
    final items = <Map<String, Object?>>[];
    final retained = (cleaned['retainedShared'] as List?) ?? const <Object?>[];
    for (final raw in retained) {
      if (raw is! Map) continue;
      items.add(<String, Object?>{
        'kind': 'attachment',
        'id': raw['attachmentId'] as String? ?? '',
        'relPath': raw['relPath'] as String? ?? '',
        'reason': 'sharedActiveReference',
        'activeRefs': (raw['activeRefs'] as num?)?.toInt() ?? 0,
        'action': 'retained',
      });
    }
    for (final result in results) {
      if (result.isCleaned) continue;
      items.add(<String, Object?>{
        'kind': 'blob',
        'id': result.attachmentId,
        'relPath': result.relPath,
        'reason': result.status == DepartureBlobResult.notAttempted
            ? 'blobDeleteNotAttempted'
            : 'blobDeleteFailedAwaitingRetry',
        if (result.reason != null) 'detail': result.reason,
        'status': result.status,
        'action': 'retry',
      });
    }
    if (retentionState == BackupRetentionState.pendingRotation) {
      items.add(<String, Object?>{
        'kind': 'backup',
        'id': 'backups',
        'reason': 'pendingRotation',
        'scope': 'local+remoteIfConfigured',
        'rotationDueAt': rotationDueAt.toUtc().toIso8601String(),
        'retentionDays': retentionDays,
      });
    } else if (retentionState == BackupRetentionState.noSnapshot) {
      items.add(<String, Object?>{
        'kind': 'backup',
        'id': 'backups',
        'reason': 'noSnapshotToRotate',
      });
    }
    return items;
  }

  List<Map<String, Object?>> _buildFailed(List<DepartureBlobResult> results) {
    final items = <Map<String, Object?>>[];
    for (final result in results) {
      if (result.status != DepartureBlobResult.failed) continue;
      items.add(<String, Object?>{
        'kind': 'blob',
        'id': result.attachmentId,
        'relPath': result.relPath,
        'reason': result.reason ?? 'blobDeleteFailed',
      });
    }
    return items;
  }

  // --- 审计 -------------------------------------------------------------------

  DepartureReceipt? _receiptFromJob(DepartureJobRecord job) {
    final raw = job.receiptJson;
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return DepartureReceipt.fromJson(decodeDepartureJsonObject(raw));
    } catch (_) {
      return null;
    }
  }

  /// 审计恰好一次：若 `audit_log` 表存在则按 `(action, target_id)` 查重后写入
  /// （覆盖"回执已提交但审计未写"的崩溃窗口）；无 `audit_log` 表（内存审计）
  /// 只在本次完成回执时写入，重复离开不重复审计。
  Future<void> _ensureAudit(
    DepartureReceipt receipt, {
    required bool justCompleted,
  }) async {
    final audit = _audit;
    if (audit == null) return;
    try {
      final table = await _store.database.query(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'audit_log'",
      );
      if (table.isNotEmpty) {
        final existing = await _store.database.query(
          "SELECT 1 FROM audit_log WHERE action = 'account.departure' "
          'AND target_id = ? LIMIT 1',
          [receipt.accountId],
        );
        if (existing.isNotEmpty) return;
        await audit.record(_auditEntry(receipt));
        return;
      }
    } catch (_) {
      // 审计查重失败不改变已提交结果；仅按本次完成标志决定是否写一次。
    }
    if (justCompleted) await audit.record(_auditEntry(receipt));
  }

  AuditEntry _auditEntry(DepartureReceipt receipt) => AuditEntry(
    at: receipt.generatedAt,
    actorId: receipt.accountId,
    action: 'account.departure',
    targetKind: 'account',
    targetId: receipt.accountId,
    meta: <String, Object?>{
      'totalObjects': receipt.totalObjects,
      'momentsAnonymized': receipt.momentsAnonymized,
      'aiDisposition': receipt.aiDisposition.name,
      'backupRotationDueAt': receipt.backupRotationDueAt
          .toUtc()
          .toIso8601String(),
      'retentionState': receipt.retentionState.name,
      'pendingCount': receipt.pending.length,
      'failedCount': receipt.failed.length,
    },
  );

  // --- 辅助 -------------------------------------------------------------------

  AiDisposition _disposition(
    DepartureJobRecord? job,
    AiDisposition? requested,
  ) {
    if (job != null) {
      for (final value in AiDisposition.values) {
        if (value.name == job.aiDisposition) return value;
      }
    }
    return requested ?? AiDisposition.delete;
  }

  Future<void> _markFailed(String accountId, String reason) async {
    try {
      if (!await _jobStore.hasSchema()) return;
      final job = await _jobStore.read(accountId);
      if (job == null || job.isDone) return;
      await _jobStore.markFailed(
        accountId: accountId,
        reason: _safeReason(reason),
        updatedAt: clock.now().toUtc().toIso8601String(),
      );
    } catch (_) {
      // 失败记录不得掩盖原始失败结果。
    }
  }

  static String _safeReason(String raw) {
    final compact = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.isEmpty) return 'failed';
    return compact.length <= 200 ? compact : compact.substring(0, 200);
  }

  static List<DepartureBlobEntry> _blobEntriesOf(Map<String, Object?> cleaned) {
    final raw = (cleaned['blobEntries'] as List?) ?? const <Object?>[];
    return <DepartureBlobEntry>[
      for (final item in raw) ?DepartureBlobEntry.fromJson(item),
    ];
  }

  static List<DepartureBlobResult> _blobResultsOf(Map<String, Object?> cleaned) {
    final raw = (cleaned['blobResults'] as List?) ?? const <Object?>[];
    return <DepartureBlobResult>[
      for (final item in raw) ?DepartureBlobResult.fromJson(item),
    ];
  }

  /// 合并前后两次 blob 结果：之前由本次离开成功删除（deleted）的文件在重试时
  /// 必然 alreadyAbsent，保留 `deleted` 语义；其余以最新重试结果为准。
  static List<DepartureBlobResult> _mergeBlobResults(
    List<DepartureBlobResult> previous,
    List<DepartureBlobResult> current,
  ) {
    final prior = <String, DepartureBlobResult>{
      for (final result in previous)
        '${result.attachmentId}\u0000${result.relPath}': result,
    };
    final seen = <String>{};
    final merged = <DepartureBlobResult>[];
    for (final result in current) {
      final key = '${result.attachmentId}\u0000${result.relPath}';
      seen.add(key);
      final before = prior[key];
      if (before != null &&
          before.status == DepartureBlobResult.deleted &&
          result.status == DepartureBlobResult.alreadyAbsent) {
        merged.add(before);
      } else {
        merged.add(result);
      }
    }
    for (final before in previous) {
      final key = '${before.attachmentId}\u0000${before.relPath}';
      if (!seen.contains(key)) merged.add(before);
    }
    return merged;
  }

  static bool _samePendingAndFailed(
    DepartureReceipt before,
    DepartureReceipt after,
  ) =>
      jsonEncode(before.pending) == jsonEncode(after.pending) &&
      jsonEncode(before.failed) == jsonEncode(after.failed) &&
      jsonEncode(before.cleaned) == jsonEncode(after.cleaned);
}
