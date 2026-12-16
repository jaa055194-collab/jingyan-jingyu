import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import 'database.dart';

enum DurableTaskStatus {
  pending,
  running,
  awaitingReview,
  completed,
  failed,
  cancelled,
  rejected,
}

/// Persistent authorization generation for one owner/AI scope. Revocation is
/// retained even after the upgrade framework rolls back.
final class ExecutionGrant {
  const ExecutionGrant({
    required this.scopeKey,
    required this.ownerAccountId,
    required this.aiId,
    required this.version,
    required this.revokedAt,
    required this.updatedAt,
  });

  final String scopeKey;
  final String ownerAccountId;
  final String? aiId;
  final int version;
  final DateTime? revokedAt;
  final DateTime updatedAt;

  bool get active => revokedAt == null;

  Map<String, Object?> toJson() => {
    'scopeKey': scopeKey,
    'ownerAccountId': ownerAccountId,
    'aiId': aiId,
    'version': version,
    'revokedAt': revokedAt?.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Input needed to register a long task. [businessId] is the stable external
/// identity; the same ID with the same content returns the original task and
/// receipt, while any changed field is a conflict.
final class DurableTaskSpec {
  const DurableTaskSpec({
    required this.businessId,
    required this.ownerAccountId,
    required this.aiId,
    required this.targetKind,
    required this.targetId,
    required this.executorId,
    required this.inputDigest,
    required this.grantScope,
    required this.grantVersion,
  });

  final String businessId;
  final String ownerAccountId;
  final String? aiId;
  final String targetKind;
  final String targetId;
  final String executorId;
  final String inputDigest;
  final String grantScope;
  final int grantVersion;
}

/// Persisted long-task record. Receipts and progress contain caller-supplied
/// metadata only; callers must not place raw private content here.
final class DurableTask {
  const DurableTask({
    required this.businessId,
    required this.ownerAccountId,
    required this.aiId,
    required this.targetKind,
    required this.targetId,
    required this.executorId,
    required this.inputDigest,
    required this.grantScope,
    required this.grantVersion,
    required this.status,
    required this.progress,
    required this.receiptId,
    required this.receipt,
    required this.resultDigest,
    required this.lastErrorCode,
    required this.createdAt,
    required this.updatedAt,
    required this.completedAt,
  });

  final String businessId;
  final String ownerAccountId;
  final String? aiId;
  final String targetKind;
  final String targetId;
  final String executorId;
  final String inputDigest;
  final String grantScope;
  final int grantVersion;
  final DurableTaskStatus status;
  final Map<String, Object?> progress;
  final String? receiptId;
  final Map<String, Object?>? receipt;
  final String? resultDigest;
  final String? lastErrorCode;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? completedAt;

  bool get terminal =>
      status == DurableTaskStatus.completed ||
      status == DurableTaskStatus.failed ||
      status == DurableTaskStatus.cancelled ||
      status == DurableTaskStatus.rejected;
}

/// Append-only audit record for a task transition or rejected late result.
final class DurableTaskEvent {
  const DurableTaskEvent({
    required this.id,
    required this.businessId,
    required this.ownerAccountId,
    required this.event,
    required this.actorId,
    required this.detail,
    required this.at,
  });

  final int id;
  final String businessId;
  final String ownerAccountId;
  final String event;
  final String actorId;
  final Map<String, Object?> detail;
  final DateTime at;
}

/// Durable ownership, progress, execution grant version and receipt store for
/// long tasks. Expected denials are returned as [Failure] values; external
/// calls must happen outside these short transactions, before or after the
/// store operations, never inside them.
final class DurableTaskStore {
  DurableTaskStore(this.database, {Clock clock = const SystemClock()})
    : _clock = clock;

  final Database database;
  final Clock _clock;

  String _now() => _clock.now().toUtc().toIso8601String();

  Result<T> _fail<T>(
    FailureCode code,
    String message, [
    Map<String, Object?> details = const {},
  ]) => Err<T>(Failure(code, message, details: details));

  bool _blank(String value) => value.trim().isEmpty;

  /// Returns the current grant record, or notFound when no grant was issued.
  Future<Result<ExecutionGrant>> grant(String scopeKey) async {
    if (_blank(scopeKey)) {
      return _fail(FailureCode.invalidArgument, 'scopeKey required');
    }
    final rows = await database.query(
      'SELECT * FROM execution_grants WHERE scope_key = ?',
      [scopeKey],
    );
    if (rows.isEmpty) {
      return _fail(FailureCode.notFound, 'grant not found');
    }
    return Ok(_grantFromRow(rows.single));
  }

  /// Issues or renews a grant. Reissuing the active version is idempotent. A
  /// revoked grant or a grant being upgraded must move to a strictly higher
  /// version so late results from older executions remain stale.
  Future<Result<ExecutionGrant>> issueGrant({
    required String scopeKey,
    required String ownerAccountId,
    required String? aiId,
    required int version,
  }) async {
    if (_blank(scopeKey) || _blank(ownerAccountId) || version < 1) {
      return _fail(FailureCode.invalidArgument, 'invalid grant');
    }
    if (aiId != null && _blank(aiId)) {
      return _fail(FailureCode.invalidArgument, 'invalid aiId');
    }
    final now = _now();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM execution_grants WHERE scope_key = ?',
        [scopeKey],
      );
      if (rows.isEmpty) {
        await tx.execute(
          'INSERT INTO execution_grants(scope_key, owner_account_id, ai_id, '
          'grant_version, revoked_at, updated_at) VALUES (?, ?, ?, ?, NULL, ?)',
          [scopeKey, ownerAccountId, aiId, version, now],
        );
        return Ok(
          ExecutionGrant(
            scopeKey: scopeKey,
            ownerAccountId: ownerAccountId,
            aiId: aiId,
            version: version,
            revokedAt: null,
            updatedAt: DateTime.parse(now),
          ),
        );
      }
      final existing = _grantFromRow(rows.single);
      if (existing.ownerAccountId != ownerAccountId || existing.aiId != aiId) {
        return _fail<ExecutionGrant>(
          FailureCode.forbidden,
          'grant belongs to another principal',
          const {'reason': 'grant_owner_mismatch'},
        );
      }
      if (existing.active) {
        if (version == existing.version) return Ok(existing);
        if (version < existing.version) {
          return _fail<ExecutionGrant>(
            FailureCode.conflict,
            'grant version is stale',
            const {'reason': 'stale_grant_version'},
          );
        }
      } else if (version <= existing.version) {
        return _fail<ExecutionGrant>(
          FailureCode.conflict,
          'revoked grant requires a newer version',
          const {'reason': 'grant_version_not_incremented'},
        );
      }
      await tx.execute(
        'UPDATE execution_grants SET grant_version = ?, revoked_at = NULL, '
        'updated_at = ? WHERE scope_key = ?',
        [version, now, scopeKey],
      );
      return Ok(
        ExecutionGrant(
          scopeKey: scopeKey,
          ownerAccountId: ownerAccountId,
          aiId: aiId,
          version: version,
          revokedAt: null,
          updatedAt: DateTime.parse(now),
        ),
      );
    });
  }

  /// Revokes the current grant. The version is retained and the revocation
  /// timestamp is idempotent, so late results fail closed until a strictly
  /// newer grant is explicitly issued.
  Future<Result<ExecutionGrant>> revokeGrant({
    required String scopeKey,
    required String ownerAccountId,
  }) async {
    if (_blank(scopeKey) || _blank(ownerAccountId)) {
      return _fail(FailureCode.invalidArgument, 'invalid revoke');
    }
    final now = _now();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM execution_grants WHERE scope_key = ?',
        [scopeKey],
      );
      if (rows.isEmpty) {
        return _fail<ExecutionGrant>(FailureCode.notFound, 'grant not found');
      }
      final existing = _grantFromRow(rows.single);
      if (existing.ownerAccountId != ownerAccountId) {
        return _fail<ExecutionGrant>(
          FailureCode.forbidden,
          'grant belongs to another principal',
          const {'reason': 'grant_owner_mismatch'},
        );
      }
      if (!existing.active) return Ok(existing);
      await tx.execute(
        'UPDATE execution_grants SET revoked_at = ?, updated_at = ? '
        'WHERE scope_key = ?',
        [now, now, scopeKey],
      );
      return Ok(
        ExecutionGrant(
          scopeKey: existing.scopeKey,
          ownerAccountId: existing.ownerAccountId,
          aiId: existing.aiId,
          version: existing.version,
          revokedAt: DateTime.parse(now),
          updatedAt: DateTime.parse(now),
        ),
      );
    });
  }

  Future<Result<DurableTask>> createTask(DurableTaskSpec spec) async {
    if (_blank(spec.businessId) ||
        _blank(spec.ownerAccountId) ||
        _blank(spec.targetKind) ||
        _blank(spec.targetId) ||
        _blank(spec.executorId) ||
        _blank(spec.inputDigest) ||
        _blank(spec.grantScope) ||
        spec.grantVersion < 1 ||
        (spec.aiId != null && _blank(spec.aiId!))) {
      return _fail(FailureCode.invalidArgument, 'invalid task spec');
    }
    final now = _now();
    return database.transaction((tx) async {
      final existingRows = await tx.query(
        'SELECT * FROM durable_tasks WHERE business_id = ?',
        [spec.businessId],
      );
      if (existingRows.isNotEmpty) {
        final existing = _taskFromRow(existingRows.single);
        final same =
            existing.ownerAccountId == spec.ownerAccountId &&
            existing.aiId == spec.aiId &&
            existing.targetKind == spec.targetKind &&
            existing.targetId == spec.targetId &&
            existing.executorId == spec.executorId &&
            existing.inputDigest == spec.inputDigest &&
            existing.grantScope == spec.grantScope &&
            existing.grantVersion == spec.grantVersion;
        if (same) return Ok(existing);
        return _fail<DurableTask>(
          FailureCode.conflict,
          'business ID already belongs to different task content',
          const {'reason': 'business_id_conflict'},
        );
      }
      final grantRows = await tx.query(
        'SELECT * FROM execution_grants WHERE scope_key = ?',
        [spec.grantScope],
      );
      final reason = _grantReason(
        grantRows.isEmpty ? null : _grantFromRow(grantRows.single),
        ownerAccountId: spec.ownerAccountId,
        aiId: spec.aiId,
        taskGrantVersion: spec.grantVersion,
        attemptGrantVersion: spec.grantVersion,
      );
      if (reason != null) {
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'task is not authorized',
          {'reason': reason},
        );
      }
      await tx.execute(
        'INSERT INTO durable_tasks(business_id, owner_account_id, ai_id, '
        'target_kind, target_id, executor_id, input_digest, grant_scope, '
        "grant_version, status, progress_json, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', '{}', ?, ?)",
        [
          spec.businessId,
          spec.ownerAccountId,
          spec.aiId,
          spec.targetKind,
          spec.targetId,
          spec.executorId,
          spec.inputDigest,
          spec.grantScope,
          spec.grantVersion,
          now,
          now,
        ],
      );
      await _appendEvent(
        tx,
        businessId: spec.businessId,
        ownerAccountId: spec.ownerAccountId,
        event: 'created',
        actorId: spec.executorId,
        detail: {
          'targetKind': spec.targetKind,
          'targetId': spec.targetId,
          'executorId': spec.executorId,
          'inputDigest': spec.inputDigest,
          'grantScope': spec.grantScope,
          'grantVersion': spec.grantVersion,
        },
        at: now,
      );
      return Ok(
        DurableTask(
          businessId: spec.businessId,
          ownerAccountId: spec.ownerAccountId,
          aiId: spec.aiId,
          targetKind: spec.targetKind,
          targetId: spec.targetId,
          executorId: spec.executorId,
          inputDigest: spec.inputDigest,
          grantScope: spec.grantScope,
          grantVersion: spec.grantVersion,
          status: DurableTaskStatus.pending,
          progress: const {},
          receiptId: null,
          receipt: null,
          resultDigest: null,
          lastErrorCode: null,
          createdAt: DateTime.parse(now),
          updatedAt: DateTime.parse(now),
          completedAt: null,
        ),
      );
    });
  }

  Future<Result<DurableTask>> getTask(
    String businessId, {
    required String ownerAccountId,
  }) async {
    if (_blank(businessId) || _blank(ownerAccountId)) {
      return _fail(FailureCode.invalidArgument, 'invalid task lookup');
    }
    final rows = await database.query(
      'SELECT * FROM durable_tasks WHERE business_id = ?',
      [businessId],
    );
    if (rows.isEmpty || rows.single['owner_account_id'] != ownerAccountId) {
      return _fail(FailureCode.notFound, 'task not found');
    }
    return Ok(_taskFromRow(rows.single));
  }

  Future<Result<List<DurableTask>>> listTasks(
    String ownerAccountId, {
    String? aiId,
  }) async {
    if (_blank(ownerAccountId)) {
      return _fail(FailureCode.invalidArgument, 'ownerAccountId required');
    }
    final rows = aiId == null
        ? await database.query(
            'SELECT * FROM durable_tasks WHERE owner_account_id = ? '
            'ORDER BY created_at, business_id',
            [ownerAccountId],
          )
        : await database.query(
            'SELECT * FROM durable_tasks WHERE owner_account_id = ? AND ai_id = ? '
            'ORDER BY created_at, business_id',
            [ownerAccountId, aiId],
          );
    return Ok([for (final row in rows) _taskFromRow(row)]);
  }

  /// Updates progress and moves a pending task to running. Terminal tasks and
  /// revoked/stale grants are refused without changing stored progress.
  Future<Result<DurableTask>> reportProgress({
    required String businessId,
    required String ownerAccountId,
    required String executorId,
    required int grantVersion,
    required Map<String, Object?> progress,
  }) async {
    final encodedProgress = _encode(progress);
    if (encodedProgress == null) {
      return _fail(FailureCode.invalidArgument, 'progress is not JSON');
    }
    final now = _now();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM durable_tasks WHERE business_id = ?',
        [businessId],
      );
      if (rows.isEmpty) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      final task = _taskFromRow(rows.single);
      if (task.ownerAccountId != ownerAccountId) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      if (task.executorId != executorId) {
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'executor does not own this task',
          const {'reason': 'not_executor'},
        );
      }
      if (task.status == DurableTaskStatus.awaitingReview) {
        return _fail<DurableTask>(
          FailureCode.conflict,
          'task needs review before delivery',
          const {'reason': 'needs_review'},
        );
      }
      if (task.terminal) {
        return _fail<DurableTask>(FailureCode.conflict, 'task is terminal', {
          'reason': 'task_terminal',
          'status': task.status.name,
        });
      }
      final grantRows = await tx.query(
        'SELECT * FROM execution_grants WHERE scope_key = ?',
        [task.grantScope],
      );
      final reason = _grantReason(
        grantRows.isEmpty ? null : _grantFromRow(grantRows.single),
        ownerAccountId: task.ownerAccountId,
        aiId: task.aiId,
        taskGrantVersion: task.grantVersion,
        attemptGrantVersion: grantVersion,
      );
      if (reason != null) {
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'task is not authorized',
          {'reason': reason},
        );
      }
      await tx.execute(
        'UPDATE durable_tasks SET status = ?, progress_json = ?, updated_at = ? '
        'WHERE business_id = ?',
        [
          task.status == DurableTaskStatus.pending
              ? 'running'
              : task.status.name,
          encodedProgress,
          now,
          businessId,
        ],
      );
      await _appendEvent(
        tx,
        businessId: businessId,
        ownerAccountId: ownerAccountId,
        event: 'progress',
        actorId: executorId,
        detail: {'progress': progress},
        at: now,
      );
      return Ok(await _loadTask(tx, businessId));
    });
  }

  /// Parks a task whose external result is unknown and cannot be queried. It
  /// records the reason for later reconciliation and blocks automatic delivery
  /// until a future unit explicitly resolves the review.
  Future<Result<DurableTask>> markNeedsReview({
    required String businessId,
    required String ownerAccountId,
    required String executorId,
    required String reason,
    Map<String, Object?> detail = const {},
  }) async {
    if (_blank(businessId) ||
        _blank(ownerAccountId) ||
        _blank(executorId) ||
        _blank(reason) ||
        _encode(detail) == null) {
      return _fail(FailureCode.invalidArgument, 'invalid review marker');
    }
    final now = _now();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM durable_tasks WHERE business_id = ?',
        [businessId],
      );
      if (rows.isEmpty) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      final task = _taskFromRow(rows.single);
      if (task.ownerAccountId != ownerAccountId) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      if (task.executorId != executorId) {
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'executor does not own this task',
          const {'reason': 'not_executor'},
        );
      }
      if (task.status == DurableTaskStatus.awaitingReview) return Ok(task);
      if (task.terminal) {
        return _fail<DurableTask>(FailureCode.conflict, 'task is terminal', {
          'reason': 'task_terminal',
          'status': task.status.name,
        });
      }
      await tx.execute(
        'UPDATE durable_tasks SET status = ?, last_error_code = ?, updated_at = ? '
        'WHERE business_id = ?',
        ['awaiting_review', 'needs_review', now, businessId],
      );
      await _appendEvent(
        tx,
        businessId: businessId,
        ownerAccountId: ownerAccountId,
        event: 'needs_review',
        actorId: executorId,
        detail: {'reason': reason, ...detail},
        at: now,
      );
      return Ok(await _loadTask(tx, businessId));
    });
  }

  /// Commits the external result. Validation order follows the retry contract:
  /// check the existing receipt, confirm task state, then decide whether a
  /// retry is allowed. A result arriving after revocation or from a stale
  /// grant is recorded as `late_rejected` and never becomes a receipt.
  Future<Result<DurableTask>> completeTask({
    required String businessId,
    required String ownerAccountId,
    required String executorId,
    required int grantVersion,
    required String resultDigest,
    required String receiptId,
    required Map<String, Object?> receipt,
  }) async {
    final encodedReceipt = _encode(receipt);
    if (_blank(businessId) ||
        _blank(ownerAccountId) ||
        _blank(executorId) ||
        _blank(resultDigest) ||
        _blank(receiptId) ||
        grantVersion < 1 ||
        encodedReceipt == null) {
      return _fail(FailureCode.invalidArgument, 'invalid completion');
    }
    final now = _now();
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM durable_tasks WHERE business_id = ?',
        [businessId],
      );
      if (rows.isEmpty) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      final task = _taskFromRow(rows.single);
      if (task.ownerAccountId != ownerAccountId) {
        return _fail<DurableTask>(FailureCode.notFound, 'task not found');
      }
      if (task.executorId != executorId) {
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'executor does not own this task',
          const {'reason': 'not_executor'},
        );
      }
      if (task.status == DurableTaskStatus.completed) {
        if (task.resultDigest == resultDigest &&
            task.receiptId == receiptId &&
            _encode(task.receipt ?? const {}) == encodedReceipt) {
          return Ok(task);
        }
        return _fail<DurableTask>(
          FailureCode.conflict,
          'task already has a different receipt',
          const {'reason': 'receipt_conflict'},
        );
      }
      if (task.status == DurableTaskStatus.awaitingReview) {
        return _fail<DurableTask>(
          FailureCode.conflict,
          'task needs review before delivery',
          const {'reason': 'needs_review'},
        );
      }
      if (task.terminal) {
        return _fail<DurableTask>(FailureCode.conflict, 'task is terminal', {
          'reason': 'task_terminal',
          'status': task.status.name,
        });
      }
      final grantRows = await tx.query(
        'SELECT * FROM execution_grants WHERE scope_key = ?',
        [task.grantScope],
      );
      final grant = grantRows.isEmpty ? null : _grantFromRow(grantRows.single);
      final reason = _grantReason(
        grant,
        ownerAccountId: task.ownerAccountId,
        aiId: task.aiId,
        taskGrantVersion: task.grantVersion,
        attemptGrantVersion: grantVersion,
      );
      if (reason != null) {
        final taskIsStale =
            reason == 'stale_grant_version' &&
            grant != null &&
            grant.version != task.grantVersion;
        final revokeTask =
            reason == 'revoked' ||
            reason == 'grant_missing' ||
            reason == 'grant_owner_mismatch' ||
            taskIsStale;
        if (revokeTask) {
          await tx.execute(
            'UPDATE durable_tasks SET status = ?, last_error_code = ?, '
            'updated_at = ? WHERE business_id = ?',
            ['rejected', reason, now, businessId],
          );
        }
        await _appendEvent(
          tx,
          businessId: businessId,
          ownerAccountId: ownerAccountId,
          event: 'late_rejected',
          actorId: executorId,
          detail: {
            'reason': reason,
            'grantVersion': grantVersion,
            'currentGrantVersion': grant?.version,
            'resultDigest': resultDigest,
            'receiptId': receiptId,
            'taskRejected': revokeTask,
          },
          at: now,
        );
        return _fail<DurableTask>(
          FailureCode.forbidden,
          'task is not authorized',
          {'reason': reason, 'lateRejected': true, 'taskRejected': revokeTask},
        );
      }
      await tx.execute(
        'UPDATE durable_tasks SET status = ?, receipt_id = ?, receipt_json = ?, '
        'result_digest = ?, last_error_code = NULL, completed_at = ?, '
        'updated_at = ? WHERE business_id = ?',
        [
          'completed',
          receiptId,
          encodedReceipt,
          resultDigest,
          now,
          now,
          businessId,
        ],
      );
      await _appendEvent(
        tx,
        businessId: businessId,
        ownerAccountId: ownerAccountId,
        event: 'completed',
        actorId: executorId,
        detail: {
          'receiptId': receiptId,
          'resultDigest': resultDigest,
          'grantVersion': grantVersion,
        },
        at: now,
      );
      return Ok(await _loadTask(tx, businessId));
    });
  }

  Future<Result<List<DurableTaskEvent>>> events(
    String businessId, {
    required String ownerAccountId,
  }) async {
    if (_blank(businessId) || _blank(ownerAccountId)) {
      return _fail(FailureCode.invalidArgument, 'invalid event lookup');
    }
    final taskRows = await database.query(
      'SELECT owner_account_id FROM durable_tasks WHERE business_id = ?',
      [businessId],
    );
    if (taskRows.isEmpty ||
        taskRows.single['owner_account_id'] != ownerAccountId) {
      return _fail(FailureCode.notFound, 'task not found');
    }
    final rows = await database.query(
      'SELECT * FROM durable_task_events WHERE business_id = ? ORDER BY id',
      [businessId],
    );
    return Ok([
      for (final row in rows)
        DurableTaskEvent(
          id: row['id']! as int,
          businessId: row['business_id']! as String,
          ownerAccountId: row['owner_account_id']! as String,
          event: row['event']! as String,
          actorId: row['actor_id']! as String,
          detail: (jsonDecode(row['detail_json']! as String) as Map)
              .cast<String, Object?>(),
          at: DateTime.parse(row['at']! as String),
        ),
    ]);
  }

  static String? _encode(Map<String, Object?> value) {
    try {
      return jsonEncode(_canonicalize(value));
    } catch (_) {
      return null;
    }
  }

  static Object? _canonicalize(Object? value) {
    if (value is Map) {
      final entries = [
        for (final entry in value.entries)
          MapEntry(entry.key.toString(), _canonicalize(entry.value)),
      ]..sort((a, b) => a.key.compareTo(b.key));
      return <String, Object?>{
        for (final entry in entries) entry.key: entry.value,
      };
    }
    if (value is List) return [for (final item in value) _canonicalize(item)];
    return value;
  }

  static String? _grantReason(
    ExecutionGrant? grant, {
    required String ownerAccountId,
    required String? aiId,
    required int taskGrantVersion,
    required int attemptGrantVersion,
  }) {
    if (grant == null) return 'grant_missing';
    if (grant.ownerAccountId != ownerAccountId ||
        (grant.aiId != null && grant.aiId != aiId)) {
      return 'grant_owner_mismatch';
    }
    if (!grant.active) return 'revoked';
    if (grant.version != taskGrantVersion ||
        attemptGrantVersion != taskGrantVersion) {
      return 'stale_grant_version';
    }
    return null;
  }

  Future<DurableTask> _loadTask(Tx tx, String businessId) async {
    final rows = await tx.query(
      'SELECT * FROM durable_tasks WHERE business_id = ?',
      [businessId],
    );
    return _taskFromRow(rows.single);
  }

  Future<void> _appendEvent(
    Tx tx, {
    required String businessId,
    required String ownerAccountId,
    required String event,
    required String actorId,
    required Map<String, Object?> detail,
    required String at,
  }) => tx.execute(
    'INSERT INTO durable_task_events(business_id, owner_account_id, event, '
    'actor_id, detail_json, at) VALUES (?, ?, ?, ?, ?, ?)',
    [businessId, ownerAccountId, event, actorId, jsonEncode(detail), at],
  );

  static ExecutionGrant _grantFromRow(Map<String, Object?> row) =>
      ExecutionGrant(
        scopeKey: row['scope_key']! as String,
        ownerAccountId: row['owner_account_id']! as String,
        aiId: row['ai_id'] as String?,
        version: row['grant_version']! as int,
        revokedAt: row['revoked_at'] == null
            ? null
            : DateTime.parse(row['revoked_at']! as String),
        updatedAt: DateTime.parse(row['updated_at']! as String),
      );

  static DurableTaskStatus _taskStatusFromDb(String value) => switch (value) {
    'awaiting_review' => DurableTaskStatus.awaitingReview,
    _ => DurableTaskStatus.values.byName(value),
  };

  static DurableTask _taskFromRow(Map<String, Object?> row) => DurableTask(
    businessId: row['business_id']! as String,
    ownerAccountId: row['owner_account_id']! as String,
    aiId: row['ai_id'] as String?,
    targetKind: row['target_kind']! as String,
    targetId: row['target_id']! as String,
    executorId: row['executor_id']! as String,
    inputDigest: row['input_digest']! as String,
    grantScope: row['grant_scope']! as String,
    grantVersion: row['grant_version']! as int,
    status: _taskStatusFromDb(row['status']! as String),
    progress: (jsonDecode(row['progress_json']! as String) as Map)
        .cast<String, Object?>(),
    receiptId: row['receipt_id'] as String?,
    receipt: row['receipt_json'] == null
        ? null
        : (jsonDecode(row['receipt_json']! as String) as Map)
              .cast<String, Object?>(),
    resultDigest: row['result_digest'] as String?,
    lastErrorCode: row['last_error_code'] as String?,
    createdAt: DateTime.parse(row['created_at']! as String),
    updatedAt: DateTime.parse(row['updated_at']! as String),
    completedAt: row['completed_at'] == null
        ? null
        : DateTime.parse(row['completed_at']! as String),
  );
}
