/// R3/G7 PR2 — execution-right lease, atomic handover and the stable
/// operation-key ledger.
///
/// 口径（GPT大人 00:32/04:43 批准）：
/// * 执行权按逻辑任务唯一；交接 `freeze → reconcile → transfer → invalidate`，
///   新租约生效与旧租约失效在**同一事务**完成；
/// * 领取、外部执行前和结果提交时均复验执行权（holder + generation）；
/// * 旧端迟到回执仅参与对账（evidence-only），永不恢复执行权；
/// * 外部结果未知 → 操作 `unknown`，禁止自动重发、重复扣费或重复写回；
///   租约到期/换机**永远不证明**旧操作没有执行过；
/// * E2 恢复屏障：租约撤销与最新代次进入独立证据，恢复旧快照后已撤销的
///   执行权不得复活。
///
/// **选择加入**：`(owner, ai)` 没有租约行 = 执行权交接未配置（迁移零回填），
/// 所有断言放行，行为与 PR2 之前完全一致。一旦建行（claim / handover），
/// 断言严格：state='active' 且 holder 与 generation 匹配才放行。
library;

import 'dart:convert';

import '../storage/database.dart';

/// Who may hold the execution right for one logical (owner, ai) pair.
enum AgentExecutionHolderKind {
  device('device'),
  remoteHost('remote_host'),
  none('none');

  const AgentExecutionHolderKind(this.wire);

  final String wire;

  static AgentExecutionHolderKind? tryParse(Object? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// Lease state machine: `active` → `frozen` → (`handover_pending` reserved for
/// staged state transfer) → back to `active` after a switch; `read_only` is the
/// revoked / restored terminal state (no holder, no claims).
enum AgentExecutionLeaseState {
  active('active'),
  frozen('frozen'),
  handoverPending('handover_pending'),
  readOnly('read_only');

  const AgentExecutionLeaseState(this.wire);

  final String wire;

  static AgentExecutionLeaseState? tryParse(Object? value) {
    for (final state in values) {
      if (state.wire == value) return state;
    }
    return null;
  }
}

/// Why an assertion refused. The wire codes are stable for clients and tests.
enum AgentExecutionLeaseDeniedCode {
  /// A lease row exists but is frozen / read-only / handover_pending.
  frozen('execution_lease_frozen'),

  /// A lease row exists and the caller's generation is stale.
  stale('execution_lease_stale'),

  /// A lease row exists and is held by another side.
  holderMismatch('execution_lease_holder_mismatch'),

  /// switch without a completed reconcile over in-flight side-effecting ops.
  reconcileRequired('execution_lease_reconcile_required'),

  /// The caller did not name a holder for a lease that has one.
  holderRequired('execution_lease_holder_required');

  const AgentExecutionLeaseDeniedCode(this.wire);

  final String wire;
}

/// Thrown (and translated to failures at the route/service boundary) when an
/// execution-right assertion refuses. Carries the stable wire code.
final class AgentExecutionLeaseDenied implements Exception {
  const AgentExecutionLeaseDenied(this.code, {this.detail});

  final AgentExecutionLeaseDeniedCode code;
  final String? detail;

  @override
  String toString() =>
      'AgentExecutionLeaseDenied(${code.wire}${detail == null ? '' : ': $detail'})';
}

/// One row of `agent_execution_leases`.
final class AgentExecutionLeaseRow {
  const AgentExecutionLeaseRow({
    required this.ownerId,
    required this.aiId,
    required this.holderKind,
    required this.holderId,
    required this.generation,
    required this.state,
    required this.updatedAtMs,
  });

  final String ownerId;
  final String aiId;
  final AgentExecutionHolderKind holderKind;
  final String? holderId;
  final int generation;
  final AgentExecutionLeaseState state;
  final int updatedAtMs;

  Map<String, Object?> toJson() => {
    'ownerId': ownerId,
    'aiId': aiId,
    'holderKind': holderKind.wire,
    'holderId': holderId,
    'generation': generation,
    'state': state.wire,
    'updatedAtMs': updatedAtMs,
  };
}

/// One row of `agent_execution_operations`.
final class AgentExecutionOperation {
  const AgentExecutionOperation({
    required this.operationKey,
    required this.ownerId,
    required this.aiId,
    required this.kind,
    required this.state,
    required this.holderGeneration,
    required this.sideEffect,
    required this.evidence,
    required this.firstClaimedAtMs,
    required this.updatedAtMs,
  });

  final String operationKey;
  final String ownerId;
  final String aiId;
  final String kind;
  final String state;
  final int holderGeneration;
  final bool sideEffect;
  final List<Map<String, Object?>> evidence;
  final int firstClaimedAtMs;
  final int updatedAtMs;

  Map<String, Object?> toJson() => {
    'operationKey': operationKey,
    'ownerId': ownerId,
    'aiId': aiId,
    'kind': kind,
    'state': state,
    'holderGeneration': holderGeneration,
    'sideEffect': sideEffect,
    'evidence': evidence,
    'firstClaimedAtMs': firstClaimedAtMs,
    'updatedAtMs': updatedAtMs,
  };
}

/// What one reconcile pass decided for in-flight operations.
final class AgentExecutionReconcileReport {
  const AgentExecutionReconcileReport({
    required this.succeeded,
    required this.failed,
    required this.unknown,
  });

  final int succeeded;
  final int failed;
  final int unknown;

  Map<String, Object?> toJson() => {
    'succeeded': succeeded,
    'failed': failed,
    'unknown': unknown,
  };
}

/// Handover step names (event log + evidence payloads).
abstract final class AgentHandoverStep {
  static const String freeze = 'freeze';
  static const String reconcile = 'reconcile';
  static const String stage = 'stage';
  static const String switch_ = 'switch';
  static const String claim = 'claim';
  static const String release = 'release';
  static const String revoke = 'revoke';
  static const String evidence = 'evidence';
}

/// Event-log step for operation-ledger writes that are not handover steps
/// (kept inside the CHECK constraint set by reusing `stage`).
abstract final class AgentHandoverStageStep {
  static const String begin = AgentHandoverStep.stage;
}

/// The execution-right lease service.
///
/// Every mutation runs in its own transaction (or the caller's [Tx] for the
/// in-tx assertion variants) and appends one `agent_execution_handover_events`
/// row. Generation advances are monotonically increasing and are mirrored into
/// the E2 independent evidence log when `evidence_outbox` exists.
final class AgentExecutionLease {
  AgentExecutionLease({required this.database, this.clock, this.auditNowMs});

  final Database database;

  /// Milliseconds provider for rows; tests pin it for frozen-clock runs.
  final int Function()? clock;

  /// Optional clock override used for event rows (defaults to [clock]).
  final int Function()? auditNowMs;

  int _nowMs() =>
      (auditNowMs ?? clock)?.call() ?? DateTime.now().millisecondsSinceEpoch;

  // ---------------------------------------------------------------------------
  // Reads
  // ---------------------------------------------------------------------------

  /// Reads the lease row, or null when execution handover is not provisioned.
  Future<AgentExecutionLeaseRow?> read(String ownerId, String aiId) {
    return database.transaction((tx) => readInTx(tx, ownerId, aiId));
  }

  Future<AgentExecutionLeaseRow?> readInTx(
    Tx tx,
    String ownerId,
    String aiId,
  ) async {
    final rows = await tx.query(
      'SELECT owner_id, ai_id, holder_kind, holder_id, generation, state, '
      'updated_at_ms FROM agent_execution_leases WHERE owner_id=? AND ai_id=?',
      [ownerId, aiId],
    );
    if (rows.isEmpty) return null;
    return _leaseFromRow(rows.single);
  }

  /// Lists all operations for one (owner, ai), newest update first.
  Future<List<AgentExecutionOperation>> operations(
    String ownerId,
    String aiId,
  ) {
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT operation_key, owner_id, ai_id, kind, state, holder_generation, '
        'side_effect, evidence_json, first_claimed_at_ms, updated_at_ms '
        'FROM agent_execution_operations WHERE owner_id=? AND ai_id=? '
        'ORDER BY updated_at_ms DESC, operation_key ASC',
        [ownerId, aiId],
      );
      return [for (final row in rows) _operationFromRow(row)];
    });
  }

  Future<AgentExecutionOperation?> operation(String operationKey) {
    return database.transaction((tx) => _operationByKey(tx, operationKey));
  }

  /// Handover events for one (owner, ai), oldest first.
  Future<List<Map<String, Object?>>> events(String ownerId, String aiId) {
    return database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT seq, owner_id, ai_id, from_generation, to_generation, step, '
        'detail_json, at_ms FROM agent_execution_handover_events '
        'WHERE owner_id=? AND ai_id=? ORDER BY seq ASC',
        [ownerId, aiId],
      );
      return [
        for (final row in rows)
          {
            'seq': row['seq'],
            'ownerId': row['owner_id'],
            'aiId': row['ai_id'],
            'fromGeneration': row['from_generation'],
            'toGeneration': row['to_generation'],
            'step': row['step'],
            'detail': jsonDecode(row['detail_json']! as String) as Object?,
            'atMs': row['at_ms'],
          },
      ];
    });
  }

  // ---------------------------------------------------------------------------
  // Assertions (the fences wired into claims / external actions / writebacks)
  // ---------------------------------------------------------------------------

  /// Asserts the given holder may start new work now. Unprovisioned → allowed.
  Future<void> assertExecutable(
    String ownerId,
    String aiId,
    String? holderId,
  ) async {
    await database.transaction(
      (tx) => assertExecutableInTx(tx, ownerId, aiId, holderId),
    );
  }

  Future<void> assertExecutableInTx(
    Tx tx,
    String ownerId,
    String aiId,
    String? holderId,
  ) async {
    final lease = await readInTx(tx, ownerId, aiId);
    if (lease == null) return; // not provisioned: previous behaviour stands.
    _assertLeaseAllows(lease, holderId);
  }

  /// Asserts a writeback / receipt commit may happen now for this holder.
  ///
  /// Same rule as [assertExecutableInTx]; the separate name keeps call sites
  /// self-documenting (receipt paths must re-check the execution right).
  Future<void> assertWritebackAllowedInTx(
    Tx tx,
    String ownerId,
    String aiId,
    String? holderId,
  ) => assertExecutableInTx(tx, ownerId, aiId, holderId);

  void _assertLeaseAllows(AgentExecutionLeaseRow lease, String? holderId) {
    if (lease.state != AgentExecutionLeaseState.active) {
      throw AgentExecutionLeaseDenied(
        AgentExecutionLeaseDeniedCode.frozen,
        detail: 'state=${lease.state.wire}',
      );
    }
    final holder = lease.holderId;
    if (holder != null && holder.isNotEmpty) {
      if (holderId == null || holderId.isEmpty) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.holderRequired,
          detail: 'held by $holder',
        );
      }
      if (holderId != holder) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.holderMismatch,
          detail: 'held by $holder',
        );
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Claim / renew
  // ---------------------------------------------------------------------------

  /// Claims the execution right for [holderId] (or re-claims idempotently when
  /// the same holder already holds [expectedGeneration]).
  ///
  /// CAS: the row must be `active`, at [expectedGeneration], and either free
  /// (`holder_kind='none'`) or already held by this holder. Frozen / read-only
  /// leases refuse. Creating the first row is only allowed at generation 1.
  Future<AgentExecutionLeaseRow> claimExecution({
    required String ownerId,
    required String aiId,
    required AgentExecutionHolderKind holderKind,
    required String holderId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final now = _nowMs();
      final existing = await readInTx(tx, ownerId, aiId);
      if (existing == null) {
        if (expectedGeneration != 1) {
          throw AgentExecutionLeaseDenied(
            AgentExecutionLeaseDeniedCode.stale,
            detail: 'unprovisioned lease requires generation 1',
          );
        }
        await tx.execute(
          'INSERT INTO agent_execution_leases(owner_id, ai_id, holder_kind, '
          'holder_id, generation, state, updated_at_ms) '
          "VALUES(?,?,?,?,1,'active',?)",
          [ownerId, aiId, holderKind.wire, holderId, now],
        );
        await _appendEvent(
          tx,
          ownerId,
          aiId,
          fromGeneration: 0,
          toGeneration: 1,
          step: AgentHandoverStep.claim,
          detail: {'holderKind': holderKind.wire, 'holderId': holderId},
          atMs: now,
        );
        await _mirrorEvidence(
          tx,
          ownerId,
          aiId,
          generation: 1,
          state: AgentExecutionLeaseState.active.wire,
        );
        return (await readInTx(tx, ownerId, aiId))!;
      }
      if (existing.state != AgentExecutionLeaseState.active) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.frozen,
          detail: 'state=${existing.state.wire}',
        );
      }
      if (existing.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${existing.generation}',
        );
      }
      final heldByOther =
          existing.holderId != null &&
          existing.holderId!.isNotEmpty &&
          existing.holderId != holderId;
      if (heldByOther) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.holderMismatch,
          detail: 'held by ${existing.holderId}',
        );
      }
      await tx.execute(
        'UPDATE agent_execution_leases SET holder_kind=?, holder_id=?, '
        'updated_at_ms=? WHERE owner_id=? AND ai_id=? AND generation=? '
        "AND state='active'",
        [holderKind.wire, holderId, now, ownerId, aiId, expectedGeneration],
      );
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: existing.generation,
        toGeneration: existing.generation,
        step: AgentHandoverStep.claim,
        detail: {'holderKind': holderKind.wire, 'holderId': holderId},
        atMs: now,
      );
      return (await readInTx(tx, ownerId, aiId))!;
    });
  }

  /// Extends the lease: CAS on holder + generation, no state change.
  Future<AgentExecutionLeaseRow> renewExecution({
    required String ownerId,
    required String aiId,
    required String holderId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final lease = await readInTx(tx, ownerId, aiId);
      if (lease == null) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'unprovisioned',
        );
      }
      _assertLeaseAllows(lease, holderId);
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      await tx.execute(
        'UPDATE agent_execution_leases SET updated_at_ms=? '
        'WHERE owner_id=? AND ai_id=? AND generation=? AND holder_id=? '
        "AND state='active'",
        [_nowMs(), ownerId, aiId, expectedGeneration, holderId],
      );
      return lease;
    });
  }

  // ---------------------------------------------------------------------------
  // Handover: freeze → reconcile → switch (+ release / revoke)
  // ---------------------------------------------------------------------------

  /// Step 1 — freeze new claims. In-flight operations keep their state.
  Future<AgentExecutionLeaseRow> beginHandover({
    required String ownerId,
    required String aiId,
    required String holderId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final lease = await _requireLease(tx, ownerId, aiId);
      _assertLeaseAllows(lease, holderId);
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      final now = _nowMs();
      final changed = await tx.execute(
        "UPDATE agent_execution_leases SET state='frozen', updated_at_ms=? "
        'WHERE owner_id=? AND ai_id=? AND generation=? AND holder_id=? '
        "AND state='active'",
        [now, ownerId, aiId, expectedGeneration, holderId],
      );
      if (changed != 1) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'freeze raced with another writer',
        );
      }
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: expectedGeneration,
        toGeneration: expectedGeneration,
        step: AgentHandoverStep.freeze,
        detail: {'holderId': holderId},
        atMs: now,
      );
      await _mirrorEvidence(
        tx,
        ownerId,
        aiId,
        generation: expectedGeneration,
        state: AgentExecutionLeaseState.frozen.wire,
      );
      return (await readInTx(tx, ownerId, aiId))!;
    });
  }

  /// Step 2 — reconcile in-flight operations. Receipt-backed operations resolve
  /// to `succeeded` (idempotent with the receipt table); everything else
  /// becomes `unknown` — a lost receipt is not a failure, and a side-effecting
  /// `unknown` operation blocks the switch until evidence or an explicit user
  /// decision resolves it.
  Future<AgentExecutionReconcileReport> reconcileHandover({
    required String ownerId,
    required String aiId,
    required String holderId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final lease = await _requireLease(tx, ownerId, aiId);
      // Reconcile is step 2 of the handover: it runs while the lease is
      // frozen, by the holder that froze it. A still-active lease has nothing
      // to reconcile for a switch (the caller must freeze first).
      if (lease.state != AgentExecutionLeaseState.frozen) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.frozen,
          detail: 'reconcile requires a frozen lease (state=${lease.state.wire})',
        );
      }
      if (lease.holderId != holderId) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.holderMismatch,
          detail: 'held by ${lease.holderId}',
        );
      }
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      final now = _nowMs();
      final rows = await tx.query(
        'SELECT operation_key, side_effect FROM agent_execution_operations '
        "WHERE owner_id=? AND ai_id=? AND state IN "
        "('planned','claimed','executing')",
        [ownerId, aiId],
      );
      var succeeded = 0;
      var failed = 0;
      var unknown = 0;
      for (final row in rows) {
        final key = row['operation_key']! as String;
        final sideEffect = (row['side_effect'] as int? ?? 0) == 1;
        final receipt = await tx.query(
          'SELECT 1 FROM agent_writeback_receipts WHERE operation_key=?',
          [key],
        );
        if (receipt.isNotEmpty) {
          await tx.execute(
            "UPDATE agent_execution_operations SET state='succeeded', "
            'updated_at_ms=? WHERE operation_key=?',
            [now, key],
          );
          succeeded++;
          continue;
        }
        // No receipt: the operation's fate is not provable from durable
        // evidence. A side-effecting operation must stay `unknown` — a lost
        // receipt is NOT a failure and lease expiry never proves non-execution.
        if (sideEffect) {
          await tx.execute(
            "UPDATE agent_execution_operations SET state='unknown', "
            'updated_at_ms=? WHERE operation_key=?',
            [now, key],
          );
          unknown++;
        } else {
          await tx.execute(
            "UPDATE agent_execution_operations SET state='cancelled', "
            'updated_at_ms=? WHERE operation_key=?',
            [now, key],
          );
        }
      }
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: expectedGeneration,
        toGeneration: expectedGeneration,
        step: AgentHandoverStep.reconcile,
        detail: {'succeeded': succeeded, 'failed': failed, 'unknown': unknown},
        atMs: now,
      );
      return AgentExecutionReconcileReport(
        succeeded: succeeded,
        failed: failed,
        unknown: unknown,
      );
    });
  }

  /// Step 4 — the atomic execution-right switch. One transaction validates the
  /// current holder + generation, refuses when side-effecting operations are
  /// still unresolved, invalidates the old lease, increments the generation,
  /// registers the new holder and appends the switch event.
  Future<AgentExecutionLeaseRow> switchExecution({
    required String ownerId,
    required String aiId,
    required String fromHolderId,
    required int expectedGeneration,
    required AgentExecutionHolderKind toHolderKind,
    required String toHolderId,
  }) {
    return database.transaction((tx) async {
      final lease = await _requireLease(tx, ownerId, aiId);
      if (lease.state != AgentExecutionLeaseState.frozen) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.frozen,
          detail: 'switch requires a frozen lease (state=${lease.state.wire})',
        );
      }
      if (lease.holderId != fromHolderId) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.holderMismatch,
          detail: 'held by ${lease.holderId}',
        );
      }
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      final unresolved = await tx.query(
        'SELECT COUNT(*) AS n FROM agent_execution_operations '
        "WHERE owner_id=? AND ai_id=? AND side_effect=1 AND state IN "
        "('planned','claimed','executing','unknown')",
        [ownerId, aiId],
      );
      if ((unresolved.single['n'] as int? ?? 0) > 0) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.reconcileRequired,
          detail: 'unresolved side-effecting operations remain',
        );
      }
      final now = _nowMs();
      final nextGeneration = lease.generation + 1;
      final changed = await tx.execute(
        'UPDATE agent_execution_leases SET holder_kind=?, holder_id=?, '
        'generation=?, state=?, updated_at_ms=? '
        'WHERE owner_id=? AND ai_id=? AND generation=? AND holder_id=? '
        "AND state='frozen'",
        [
          toHolderKind.wire,
          toHolderId,
          nextGeneration,
          AgentExecutionLeaseState.active.wire,
          now,
          ownerId,
          aiId,
          expectedGeneration,
          fromHolderId,
        ],
      );
      if (changed != 1) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'switch raced with another writer',
        );
      }
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: expectedGeneration,
        toGeneration: nextGeneration,
        step: AgentHandoverStep.switch_,
        detail: {
          'fromHolderId': fromHolderId,
          'toHolderKind': toHolderKind.wire,
          'toHolderId': toHolderId,
        },
        atMs: now,
      );
      await _mirrorEvidence(
        tx,
        ownerId,
        aiId,
        generation: nextGeneration,
        state: AgentExecutionLeaseState.active.wire,
      );
      return (await readInTx(tx, ownerId, aiId))!;
    });
  }

  /// The old side exits execution without a named successor: the lease is
  /// released (holder none) and the generation advances so the old side's
  /// recorded generation is stale everywhere.
  Future<AgentExecutionLeaseRow> releaseExecution({
    required String ownerId,
    required String aiId,
    required String holderId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final lease = await _requireLease(tx, ownerId, aiId);
      _assertLeaseAllows(lease, holderId);
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      final now = _nowMs();
      final changed = await tx.execute(
        "UPDATE agent_execution_leases SET holder_kind='none', holder_id=NULL, "
        'generation=generation+1, updated_at_ms=? '
        'WHERE owner_id=? AND ai_id=? AND generation=? AND holder_id=? '
        "AND state='active'",
        [now, ownerId, aiId, expectedGeneration, holderId],
      );
      if (changed != 1) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'release raced with another writer',
        );
      }
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: expectedGeneration,
        toGeneration: expectedGeneration + 1,
        step: AgentHandoverStep.release,
        detail: {'holderId': holderId},
        atMs: now,
      );
      await _mirrorEvidence(
        tx,
        ownerId,
        aiId,
        generation: expectedGeneration + 1,
        state: AgentExecutionLeaseState.active.wire,
      );
      return (await readInTx(tx, ownerId, aiId))!;
    });
  }

  /// Revokes the execution right (logout / account revoke / restore barrier):
  /// the lease becomes read-only, no holder, generation advances. A restored
  /// snapshot can never resurrect a revoked lease: replay re-applies the
  /// evidence and the generation only ever moves forward.
  Future<AgentExecutionLeaseRow> revokeExecution({
    required String ownerId,
    required String aiId,
    required int expectedGeneration,
  }) {
    return database.transaction((tx) async {
      final lease = await _requireLease(tx, ownerId, aiId);
      if (lease.generation != expectedGeneration) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'generation=${lease.generation}',
        );
      }
      final now = _nowMs();
      final changed = await tx.execute(
        "UPDATE agent_execution_leases SET holder_kind='none', holder_id=NULL, "
        "generation=generation+1, state='read_only', updated_at_ms=? "
        'WHERE owner_id=? AND ai_id=? AND generation=?',
        [now, ownerId, aiId, expectedGeneration],
      );
      if (changed != 1) {
        throw AgentExecutionLeaseDenied(
          AgentExecutionLeaseDeniedCode.stale,
          detail: 'revoke raced with another writer',
        );
      }
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: expectedGeneration,
        toGeneration: expectedGeneration + 1,
        step: AgentHandoverStep.revoke,
        detail: const {},
        atMs: now,
      );
      await _mirrorEvidence(
        tx,
        ownerId,
        aiId,
        generation: expectedGeneration + 1,
        state: AgentExecutionLeaseState.readOnly.wire,
      );
      return (await readInTx(tx, ownerId, aiId))!;
    });
  }

  // ---------------------------------------------------------------------------
  // Operation ledger (stable operationKey across sides and generations)
  // ---------------------------------------------------------------------------

  /// Persists the operation *before* any external effect (pre-registration:
  /// 外调前持久化稳定的 operationKey 和尝试记录). Idempotent on key: a retry
  /// with the same key never creates a second ledger row.
  Future<AgentExecutionOperation> beginOperation({
    required String ownerId,
    required String aiId,
    required String operationKey,
    required String kind,
    required int holderGeneration,
    required bool sideEffect,
    String state = 'claimed',
    Map<String, Object?>? evidence,
  }) {
    return database.transaction((tx) async {
      final now = _nowMs();
      final rows = await tx.query(
        'SELECT operation_key FROM agent_execution_operations '
        'WHERE operation_key=?',
        [operationKey],
      );
      if (rows.isNotEmpty) {
        return (await _operationByKey(tx, operationKey))!;
      }
      await tx.execute(
        'INSERT INTO agent_execution_operations(operation_key, owner_id, ai_id, '
        'kind, state, holder_generation, side_effect, evidence_json, '
        'first_claimed_at_ms, updated_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?)',
        [
          operationKey,
          ownerId,
          aiId,
          kind,
          state,
          holderGeneration,
          sideEffect ? 1 : 0,
          jsonEncode(evidence ?? const <Map<String, Object?>>[]),
          now,
          now,
        ],
      );
      await _appendEvent(
        tx,
        ownerId,
        aiId,
        fromGeneration: holderGeneration,
        toGeneration: holderGeneration,
        step: AgentHandoverStageStep.begin,
        detail: {'operationKey': operationKey, 'state': state},
        atMs: now,
      );
      return (await _operationByKey(tx, operationKey))!;
    });
  }

  /// Marks an operation executing (external request sent). Evidence-only.
  Future<AgentExecutionOperation> markExecuting(
    String operationKey, {
    Map<String, Object?>? evidence,
  }) {
    return database.transaction((tx) async {
      final now = _nowMs();
      final prior = await _evidenceOf(tx, operationKey);
      await tx.execute(
        "UPDATE agent_execution_operations SET state='executing', "
        'evidence_json=?, updated_at_ms=? WHERE operation_key=?',
        [
          jsonEncode([...prior, if (evidence != null) evidence]),
          now,
          operationKey,
        ],
      );
      return (await _operationByKey(tx, operationKey))!;
    });
  }

  /// Resolves an operation with evidence (success / failure / user decision).
  /// Never re-opens execution rights; never transitions out of a terminal state.
  Future<AgentExecutionOperation> resolveOperation(
    String operationKey, {
    required String state,
    Map<String, Object?>? evidence,
  }) {
    return database.transaction((tx) async {
      final existing = await _operationByKey(tx, operationKey);
      if (existing == null) {
        throw ArgumentError('unknown operationKey: $operationKey');
      }
      const terminal = {'succeeded', 'failed', 'cancelled'};
      if (terminal.contains(existing.state)) {
        return existing; // terminal states are never overwritten.
      }
      if (!terminal.contains(state) && state != 'unknown') {
        throw ArgumentError('resolveOperation requires a terminal state');
      }
      final now = _nowMs();
      await tx.execute(
        'UPDATE agent_execution_operations SET state=?, evidence_json=?, '
        'updated_at_ms=? WHERE operation_key=?',
        [
          state,
          jsonEncode([...existing.evidence, if (evidence != null) evidence]),
          now,
          operationKey,
        ],
      );
      return (await _operationByKey(tx, operationKey))!;
    });
  }

  /// A late receipt from the old side: recorded as **evidence only**. It never
  /// restores execution rights and never re-opens claims; when it carries a
  /// matching terminal result it may resolve an `unknown` operation through
  /// [resolveOperation], never automatically here.
  Future<AgentExecutionOperation> recordLateReceipt(
    String operationKey, {
    required int holderGeneration,
    required Map<String, Object?> evidence,
  }) {
    return database.transaction((tx) async {
      final existing = await _operationByKey(tx, operationKey);
      if (existing == null) {
        throw ArgumentError('unknown operationKey: $operationKey');
      }
      final now = _nowMs();
      await tx.execute(
        'UPDATE agent_execution_operations SET evidence_json=?, updated_at_ms=? '
        'WHERE operation_key=?',
        [
          jsonEncode([
            ...existing.evidence,
            {
              ...evidence,
              'kind': 'late_receipt',
              'holderGeneration': holderGeneration,
              'at': now,
            },
          ]),
          now,
          operationKey,
        ],
      );
      await _appendEvent(
        tx,
        existing.ownerId,
        existing.aiId,
        fromGeneration: holderGeneration,
        toGeneration: existing.holderGeneration,
        step: AgentHandoverStep.evidence,
        detail: {'operationKey': operationKey, 'late': true},
        atMs: now,
      );
      return (await _operationByKey(tx, operationKey))!;
    });
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  Future<AgentExecutionLeaseRow> _requireLease(
    Tx tx,
    String ownerId,
    String aiId,
  ) async {
    final lease = await readInTx(tx, ownerId, aiId);
    if (lease == null) {
      throw AgentExecutionLeaseDenied(
        AgentExecutionLeaseDeniedCode.stale,
        detail: 'unprovisioned',
      );
    }
    return lease;
  }

  Future<void> _appendEvent(
    Tx tx,
    String ownerId,
    String aiId, {
    required int fromGeneration,
    required int toGeneration,
    required String step,
    required Map<String, Object?> detail,
    required int atMs,
  }) async {
    await tx.execute(
      'INSERT INTO agent_execution_handover_events(owner_id, ai_id, '
      'from_generation, to_generation, step, detail_json, at_ms) '
      'VALUES(?,?,?,?,?,?,?)',
      [ownerId, aiId, fromGeneration, toGeneration, step, jsonEncode(detail), atMs],
    );
  }

  /// Mirrors a generation-advancing lease change into the E2 independent
  /// evidence log (same transaction). The E2 restore replay consumes these
  /// events so a pre-handover snapshot can never resurrect a revoked lease.
  /// `evidence_outbox` is absent on reduced migration sets — skip silently.
  Future<void> _mirrorEvidence(
    Tx tx,
    String ownerId,
    String aiId, {
    required int generation,
    required String state,
  }) async {
    final tables = await tx.query(
      "SELECT name FROM sqlite_master WHERE type='table' "
      "AND name='evidence_outbox'",
    );
    if (tables.isEmpty) return;
    await tx.execute(
      'INSERT INTO evidence_outbox(kind, payload_json, created_at) VALUES(?,?,?)',
      [
        'agent_execution_lease',
        jsonEncode({
          'owner_id': ownerId,
          'ai_id': aiId,
          'generation': generation,
          'state': state,
          'at': _nowMs(),
        }),
        _nowMs(),
      ],
    );
  }

  Future<AgentExecutionOperation?> _operationByKey(
    Tx tx,
    String operationKey,
  ) async {
    final rows = await tx.query(
      'SELECT operation_key, owner_id, ai_id, kind, state, holder_generation, '
      'side_effect, evidence_json, first_claimed_at_ms, updated_at_ms '
      'FROM agent_execution_operations WHERE operation_key=?',
      [operationKey],
    );
    if (rows.isEmpty) return null;
    return _operationFromRow(rows.single);
  }

  Future<List<Map<String, Object?>>> _evidenceOf(
    Tx tx,
    String operationKey,
  ) async {
    final operation = await _operationByKey(tx, operationKey);
    return operation?.evidence ?? const <Map<String, Object?>>[];
  }

  AgentExecutionLeaseRow _leaseFromRow(Map<String, Object?> row) =>
      AgentExecutionLeaseRow(
        ownerId: row['owner_id']! as String,
        aiId: row['ai_id']! as String,
        holderKind: AgentExecutionHolderKind.tryParse(row['holder_kind'])!,
        holderId: row['holder_id'] as String?,
        generation: row['generation']! as int,
        state: AgentExecutionLeaseState.tryParse(row['state'])!,
        updatedAtMs: row['updated_at_ms']! as int,
      );

  AgentExecutionOperation _operationFromRow(Map<String, Object?> row) {
    final rawEvidence = jsonDecode(row['evidence_json']! as String);
    return AgentExecutionOperation(
      operationKey: row['operation_key']! as String,
      ownerId: row['owner_id']! as String,
      aiId: row['ai_id']! as String,
      kind: row['kind']! as String,
      state: row['state']! as String,
      holderGeneration: row['holder_generation']! as int,
      sideEffect: (row['side_effect'] as int? ?? 0) == 1,
      evidence: [
        for (final entry in (rawEvidence as List? ?? const []))
          (entry as Map).cast<String, Object?>(),
      ],
      firstClaimedAtMs: row['first_claimed_at_ms']! as int,
      updatedAtMs: row['updated_at_ms']! as int,
    );
  }
}
