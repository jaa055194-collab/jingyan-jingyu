/// SQLite persistence for the R3/T4 capability usage ledger (migration 1320).
///
/// This file contains only storage operations: value objects that mirror the
/// four tables, parameterized reads and writes, and the legacy `usage_ledger`
/// projection SQL. Admission policy, bucket arithmetic, state transitions and
/// replay/conflict decisions live in `models/usage_accounting.dart`.
library;

import 'database.dart';

/// One row of `usage_attempts` (attempt identity plus mutable accounting
/// state). All timestamps are canonical UTC ISO 8601 strings and all counters
/// are canonical decimal strings; `null` always means unknown.
final class UsageAttemptRecord {
  const UsageAttemptRecord({
    this.attemptPk,
    required this.ownerId,
    required this.aiId,
    required this.requestId,
    this.taskId,
    this.rootTaskId,
    this.stepId,
    this.attemptNo,
    required this.requestDigest,
    required this.digestVersion,
    required this.capability,
    required this.budgetLayer,
    this.origin,
    required this.executor,
    required this.backend,
    this.providerRef,
    this.modelRef,
    this.providerRequestRef,
    this.policyRev,
    required this.startedAtUtc,
    required this.budgetDay,
    this.zoneId,
    this.offsetMinutes,
    this.zoneRevision,
    required this.dispatchState,
    required this.state,
    this.reason,
    required this.revision,
  });

  final int? attemptPk;
  final String ownerId;
  final String aiId;
  final String requestId;
  final String? taskId;
  final String? rootTaskId;
  final String? stepId;
  final int? attemptNo;
  final String requestDigest;
  final String digestVersion;
  final String capability;
  final String budgetLayer;
  final String? origin;
  final String executor;
  final String backend;
  final String? providerRef;
  final String? modelRef;
  final String? providerRequestRef;
  final String? policyRev;
  final String startedAtUtc;
  final String budgetDay;
  final String? zoneId;
  final int? offsetMinutes;
  final String? zoneRevision;
  final String dispatchState;
  final String state;
  final String? reason;
  final int revision;

  static UsageAttemptRecord fromRow(Map<String, Object?> row) =>
      UsageAttemptRecord(
        attemptPk: row['attempt_pk'] as int,
        ownerId: row['owner_id']! as String,
        aiId: row['ai_id']! as String,
        requestId: row['request_id']! as String,
        taskId: row['task_id'] as String?,
        rootTaskId: row['root_task_id'] as String?,
        stepId: row['step_id'] as String?,
        attemptNo: row['attempt_no'] as int?,
        requestDigest: row['request_digest']! as String,
        digestVersion: row['digest_version']! as String,
        capability: row['capability']! as String,
        budgetLayer: row['budget_layer']! as String,
        origin: row['origin'] as String?,
        executor: row['executor']! as String,
        backend: row['backend']! as String,
        providerRef: row['provider_ref'] as String?,
        modelRef: row['model_ref'] as String?,
        providerRequestRef: row['provider_request_ref'] as String?,
        policyRev: row['policy_rev'] as String?,
        startedAtUtc: row['started_at_utc']! as String,
        budgetDay: row['budget_day']! as String,
        zoneId: row['zone_id'] as String?,
        offsetMinutes: row['offset_minutes'] as int?,
        zoneRevision: row['zone_revision'] as String?,
        dispatchState: row['dispatch_state']! as String,
        state: row['state']! as String,
        reason: row['reason'] as String?,
        revision: row['revision']! as int,
      );
}

/// One row of `usage_items`.
final class UsageItemRecord {
  const UsageItemRecord({
    this.attemptPk,
    required this.itemKey,
    required this.metric,
    required this.unit,
    this.actual,
    this.source,
    this.confidence,
    this.currency,
    this.tariffVersion,
    this.conversionVersion,
    this.roundingRule,
    this.status,
  });

  final int? attemptPk;
  final String itemKey;
  final String metric;
  final String unit;
  final String? actual;
  final String? source;
  final String? confidence;
  final String? currency;
  final String? tariffVersion;
  final String? conversionVersion;
  final String? roundingRule;
  final String? status;

  static UsageItemRecord fromRow(Map<String, Object?> row) => UsageItemRecord(
    attemptPk: row['attempt_pk'] as int,
    itemKey: row['item_key']! as String,
    metric: row['metric']! as String,
    unit: row['unit']! as String,
    actual: row['actual'] as String?,
    source: row['source'] as String?,
    confidence: row['confidence'] as String?,
    currency: row['currency'] as String?,
    tariffVersion: row['tariff_version'] as String?,
    conversionVersion: row['conversion_version'] as String?,
    roundingRule: row['rounding_rule'] as String?,
    status: row['status'] as String?,
  );
}

/// One row of `usage_allocations`. `bucket_id` encodes bucket kind, scope,
/// period and (for native units) metric/unit; see `UsageAccounting`.
final class UsageAllocationRecord {
  const UsageAllocationRecord({
    this.attemptPk,
    required this.bucketId,
    required this.bucketKind,
    required this.scope,
    required this.period,
    this.initialBound,
    this.remainingHold,
    this.charged,
    required this.proofKind,
    this.proofVersion,
    required this.state,
  });

  final int? attemptPk;
  final String bucketId;
  final String bucketKind;
  final String scope;
  final String period;
  final String? initialBound;
  final String? remainingHold;
  final String? charged;
  final String proofKind;
  final String? proofVersion;
  final String state;

  static UsageAllocationRecord fromRow(Map<String, Object?> row) =>
      UsageAllocationRecord(
        attemptPk: row['attempt_pk'] as int,
        bucketId: row['bucket_id']! as String,
        bucketKind: row['bucket_kind']! as String,
        scope: row['scope']! as String,
        period: row['period']! as String,
        initialBound: row['initial_bound'] as String?,
        remainingHold: row['remaining_hold'] as String?,
        charged: row['charged'] as String?,
        proofKind: row['proof_kind']! as String,
        proofVersion: row['proof_version'] as String?,
        state: row['state']! as String,
      );
}

/// One row of `usage_receipts`.
final class UsageReceiptRecord {
  const UsageReceiptRecord({
    this.attemptPk,
    required this.evidenceSource,
    required this.eventId,
    required this.revision,
    required this.payloadDigest,
    required this.kind,
    required this.receivedAt,
    this.reason,
    required this.actor,
    this.priorRevision,
  });

  final int? attemptPk;
  final String evidenceSource;
  final String eventId;
  final int revision;
  final String payloadDigest;
  final String kind;
  final String receivedAt;
  final String? reason;
  final String actor;
  final int? priorRevision;

  static UsageReceiptRecord fromRow(Map<String, Object?> row) =>
      UsageReceiptRecord(
        attemptPk: row['attempt_pk'] as int,
        evidenceSource: row['evidence_source']! as String,
        eventId: row['event_id']! as String,
        revision: row['revision']! as int,
        payloadDigest: row['payload_digest']! as String,
        kind: row['kind']! as String,
        receivedAt: row['received_at']! as String,
        reason: row['reason'] as String?,
        actor: row['actor']! as String,
        priorRevision: row['prior_revision'] as int?,
      );
}

/// A legacy `usage_ledger` row still owned by the old format (no matching
/// attempt exists for its `(owner, ai, request_id)` key).
final class LegacyLedgerRow {
  const LegacyLedgerRow({
    required this.requestId,
    required this.budgetDay,
    required this.offsetMinutes,
    required this.layer,
    required this.capability,
    required this.sourceUsageUnknown,
    this.inputTokens,
    this.outputTokens,
    this.totalTokens,
  });

  final String requestId;
  final String budgetDay;
  final int offsetMinutes;
  final String layer;
  final String capability;
  final int sourceUsageUnknown;
  final String? inputTokens;
  final String? outputTokens;
  final String? totalTokens;

  static LegacyLedgerRow fromRow(Map<String, Object?> row) => LegacyLedgerRow(
    requestId: row['request_id']! as String,
    budgetDay: row['budget_day']! as String,
    offsetMinutes: row['offset_minutes']! as int,
    layer: row['layer']! as String,
    capability: row['capability']! as String,
    sourceUsageUnknown: row['source_usage_unknown']! as int,
    inputTokens: row['input_tokens'] as String?,
    outputTokens: row['output_tokens'] as String?,
    totalTokens: row['total_tokens'] as String?,
  );
}

/// Parameterized SQLite operations for the accounting tables.
final class UsageAccountingStore {
  const UsageAccountingStore();

  static const String attemptsTable = 'usage_attempts';
  static const String itemsTable = 'usage_items';
  static const String allocationsTable = 'usage_allocations';
  static const String receiptsTable = 'usage_receipts';
  static const List<String> allTables = [
    receiptsTable,
    allocationsTable,
    itemsTable,
    attemptsTable,
  ];

  Future<UsageAttemptRecord?> findAttempt(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM usage_attempts WHERE owner_id=? AND ai_id=? AND request_id=?',
      [ownerId, aiId, requestId],
    );
    return rows.isEmpty ? null : UsageAttemptRecord.fromRow(rows.single);
  }

  Future<UsageAttemptRecord?> findAttemptByPk(Tx tx, int attemptPk) async {
    final rows = await tx.query(
      'SELECT * FROM usage_attempts WHERE attempt_pk=?',
      [attemptPk],
    );
    return rows.isEmpty ? null : UsageAttemptRecord.fromRow(rows.single);
  }

  Future<int> insertAttempt(Tx tx, UsageAttemptRecord attempt) async {
    await tx.execute(
      '''
INSERT INTO usage_attempts(
  owner_id,ai_id,request_id,task_id,root_task_id,step_id,attempt_no,
  request_digest,digest_version,capability,budget_layer,origin,executor,
  backend,provider_ref,model_ref,provider_request_ref,policy_rev,
  started_at_utc,budget_day,zone_id,offset_minutes,zone_revision,
  dispatch_state,state,reason,revision
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
    [
      attempt.ownerId,
      attempt.aiId,
      attempt.requestId,
      attempt.taskId,
      attempt.rootTaskId,
      attempt.stepId,
      attempt.attemptNo,
      attempt.requestDigest,
      attempt.digestVersion,
      attempt.capability,
      attempt.budgetLayer,
      attempt.origin,
      attempt.executor,
      attempt.backend,
      attempt.providerRef,
      attempt.modelRef,
      attempt.providerRequestRef,
      attempt.policyRev,
      attempt.startedAtUtc,
      attempt.budgetDay,
      attempt.zoneId,
      attempt.offsetMinutes,
      attempt.zoneRevision,
      attempt.dispatchState,
      attempt.state,
      attempt.reason,
      attempt.revision,
    ],
  );
    final rows = await tx.query('SELECT last_insert_rowid() AS id');
    return rows.single['id']! as int;
  }

  Future<void> updateAttemptState(
    Tx tx, {
    required int attemptPk,
    required String dispatchState,
    required String state,
    required String? reason,
    required int revision,
    String? providerRequestRef,
  }) => tx.execute(
    '''
UPDATE usage_attempts SET dispatch_state=?,state=?,reason=?,revision=?,
  provider_request_ref=COALESCE(?,provider_request_ref)
WHERE attempt_pk=?''',
    [
      dispatchState,
      state,
      reason,
      revision,
      providerRequestRef,
      attemptPk,
    ],
  );

  Future<void> updateProviderRequestRef(
    Tx tx, {
    required int attemptPk,
    required String providerRequestRef,
  }) => tx.execute(
    'UPDATE usage_attempts SET provider_request_ref=? WHERE attempt_pk=?',
    [providerRequestRef, attemptPk],
  );

  Future<List<UsageItemRecord>> itemsForAttempt(Tx tx, int attemptPk) async {
    final rows = await tx.query(
      'SELECT * FROM usage_items WHERE attempt_pk=? ORDER BY item_key',
      [attemptPk],
    );
    return [for (final row in rows) UsageItemRecord.fromRow(row)];
  }

  Future<void> upsertItem(Tx tx, int attemptPk, UsageItemRecord item) =>
      tx.execute(
        '''
INSERT INTO usage_items(
  attempt_pk,item_key,metric,unit,actual,source,confidence,currency,
  tariff_version,conversion_version,rounding_rule,status
) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(attempt_pk,item_key) DO UPDATE SET
  metric=excluded.metric,unit=excluded.unit,actual=excluded.actual,
  source=excluded.source,confidence=excluded.confidence,
  currency=excluded.currency,tariff_version=excluded.tariff_version,
  conversion_version=excluded.conversion_version,
  rounding_rule=excluded.rounding_rule,status=excluded.status''',
        [
          attemptPk,
          item.itemKey,
          item.metric,
          item.unit,
          item.actual,
          item.source,
          item.confidence,
          item.currency,
          item.tariffVersion,
          item.conversionVersion,
          item.roundingRule,
          item.status,
        ],
      );

  Future<List<UsageAllocationRecord>> allocationsForAttempt(
    Tx tx,
    int attemptPk,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM usage_allocations WHERE attempt_pk=? ORDER BY bucket_id',
      [attemptPk],
    );
    return [for (final row in rows) UsageAllocationRecord.fromRow(row)];
  }

  /// Allocations of attempts owned by [ownerId]/[aiId] that belong to one
  /// bucket scope and period (any bucket kind when [bucketKind] is null).
  Future<List<Map<String, Object?>>> allocationsInScope(
    Tx tx, {
    required String ownerId,
    required String aiId,
    String? bucketKind,
    String? scope,
    required String period,
  }) => tx.query(
    '''
SELECT al.* FROM usage_allocations al
JOIN usage_attempts a ON a.attempt_pk = al.attempt_pk
WHERE a.owner_id=? AND a.ai_id=? AND al.period=?
  ${bucketKind == null ? '' : 'AND al.bucket_kind=?'}
  ${scope == null ? '' : 'AND al.scope=?'}
ORDER BY al.attempt_pk, al.bucket_id''',
    [
      ownerId,
      aiId,
      period,
      ?bucketKind,
      ?scope,
    ],
  );

  Future<void> upsertAllocation(
    Tx tx,
    int attemptPk,
    UsageAllocationRecord allocation,
  ) => tx.execute(
    '''
INSERT INTO usage_allocations(
  attempt_pk,bucket_id,bucket_kind,scope,period,initial_bound,
  remaining_hold,charged,proof_kind,proof_version,state
) VALUES(?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(attempt_pk,bucket_id) DO UPDATE SET
  initial_bound=excluded.initial_bound,
  remaining_hold=excluded.remaining_hold,charged=excluded.charged,
  proof_kind=excluded.proof_kind,proof_version=excluded.proof_version,
  state=excluded.state''',
    [
      attemptPk,
      allocation.bucketId,
      allocation.bucketKind,
      allocation.scope,
      allocation.period,
      allocation.initialBound,
      allocation.remainingHold,
      allocation.charged,
      allocation.proofKind,
      allocation.proofVersion,
      allocation.state,
    ],
  );

  Future<List<UsageReceiptRecord>> receiptsForAttempt(
    Tx tx,
    int attemptPk,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM usage_receipts WHERE attempt_pk=? '
      'ORDER BY received_at, evidence_source, event_id, revision',
      [attemptPk],
    );
    return [for (final row in rows) UsageReceiptRecord.fromRow(row)];
  }

  Future<UsageReceiptRecord?> findReceipt(
    Tx tx, {
    required int attemptPk,
    required String evidenceSource,
    required String eventId,
    required int revision,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM usage_receipts WHERE attempt_pk=? AND evidence_source=? '
      'AND event_id=? AND revision=?',
      [attemptPk, evidenceSource, eventId, revision],
    );
    return rows.isEmpty ? null : UsageReceiptRecord.fromRow(rows.single);
  }

  Future<void> insertReceipt(Tx tx, int attemptPk, UsageReceiptRecord receipt) =>
      tx.execute(
        '''
INSERT INTO usage_receipts(
  attempt_pk,evidence_source,event_id,revision,payload_digest,kind,
  received_at,reason,actor,prior_revision
) VALUES(?,?,?,?,?,?,?,?,?,?)''',
        [
          attemptPk,
          receipt.evidenceSource,
          receipt.eventId,
          receipt.revision,
          receipt.payloadDigest,
          receipt.kind,
          receipt.receivedAt,
          receipt.reason,
          receipt.actor,
          receipt.priorRevision,
        ],
      );

  // --- Legacy usage_ledger projection ---------------------------------------

  Future<Map<String, Object?>?> findLegacyRow(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM usage_ledger WHERE owner_id=? AND ai_id=? AND request_id=?',
      [ownerId, aiId, requestId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<void> insertLegacyPending(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
    required String budgetDay,
    required int offsetMinutes,
    required String layer,
    required String capability,
  }) => tx.execute(
    '''
INSERT INTO usage_ledger(
  owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,
  source_usage_unknown
) VALUES(?,?,?,?,?,?,?,1)''',
    [ownerId, aiId, requestId, budgetDay, offsetMinutes, layer, capability],
  );

  Future<void> insertLegacySettled(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
    required String budgetDay,
    required int offsetMinutes,
    required String layer,
    required String capability,
    required String input,
    required String output,
    required String total,
  }) => tx.execute(
    '''
INSERT INTO usage_ledger(
  owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,
  input_tokens,output_tokens,total_tokens,source_usage_unknown
) VALUES(?,?,?,?,?,?,?,?,?,?,0)''',
    [
      ownerId,
      aiId,
      requestId,
      budgetDay,
      offsetMinutes,
      layer,
      capability,
      input,
      output,
      total,
    ],
  );

  Future<int> settleLegacyPending(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
    required String input,
    required String output,
    required String total,
  }) => tx.execute(
    '''
UPDATE usage_ledger SET input_tokens=?,output_tokens=?,total_tokens=?,
  source_usage_unknown=0
WHERE owner_id=? AND ai_id=? AND request_id=? AND source_usage_unknown=1''',
    [input, output, total, ownerId, aiId, requestId],
  );

  Future<int> updateLegacySettled(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
    required String input,
    required String output,
    required String total,
  }) => tx.execute(
    '''
UPDATE usage_ledger SET input_tokens=?,output_tokens=?,total_tokens=?
WHERE owner_id=? AND ai_id=? AND request_id=? AND source_usage_unknown=0''',
    [input, output, total, ownerId, aiId, requestId],
  );

  Future<int> deleteLegacyPending(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String requestId,
  }) => tx.execute(
    'DELETE FROM usage_ledger WHERE owner_id=? AND ai_id=? AND request_id=? '
    'AND source_usage_unknown=1',
    [ownerId, aiId, requestId],
  );

  /// Legacy `usage_ledger` rows for one owner/AI on [budgetDay] that have no
  /// matching new attempt (new attempts own the key; their projection is not
  /// counted twice).
  Future<List<LegacyLedgerRow>> legacyHistoryForDay(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required String budgetDay,
  }) async {
    final rows = await tx.query(
      '''
SELECT l.request_id,l.budget_day,l.offset_minutes,l.layer,l.capability,
  l.input_tokens,l.output_tokens,l.total_tokens,l.source_usage_unknown
FROM usage_ledger l
WHERE l.owner_id=? AND l.ai_id=? AND l.budget_day=?
  AND NOT EXISTS (
    SELECT 1 FROM usage_attempts a
    WHERE a.owner_id=l.owner_id AND a.ai_id=l.ai_id
      AND a.request_id=l.request_id
  )''',
      [ownerId, aiId, budgetDay],
    );
    return [for (final row in rows) LegacyLedgerRow.fromRow(row)];
  }

  /// Legacy unresolved rows (not owned by a new attempt). When [capability] is
  /// given only rows with that capability are returned; when [layer] is given
  /// only rows with that layer are returned.
  Future<List<LegacyLedgerRow>> legacyUnknownRows(
    Tx tx, {
    required String ownerId,
    required String aiId,
    String? capability,
    String? layer,
  }) async {
    final rows = await tx.query(
      '''
SELECT l.request_id,l.budget_day,l.offset_minutes,l.layer,l.capability,
  l.input_tokens,l.output_tokens,l.total_tokens,l.source_usage_unknown
FROM usage_ledger l
WHERE l.owner_id=? AND l.ai_id=? AND l.source_usage_unknown=1
  ${capability == null ? '' : 'AND l.capability=?'}
  ${layer == null ? '' : 'AND l.layer=?'}
  AND NOT EXISTS (
    SELECT 1 FROM usage_attempts a
    WHERE a.owner_id=l.owner_id AND a.ai_id=l.ai_id
      AND a.request_id=l.request_id
  )''',
      [
        ownerId,
        aiId,
        ?capability,
        ?layer,
      ],
    );
    return [for (final row in rows) LegacyLedgerRow.fromRow(row)];
  }

  /// New attempts in an open state that may fail-close a capability/layer:
  /// only unbounded attempts (their `capabilityTokens` allocation has a NULL
  /// initial bound). When [agentOnly] is true only `origin='agent'` rows match.
  Future<List<Map<String, Object?>>> unboundedOpenAttempts(
    Tx tx, {
    required String ownerId,
    required String aiId,
    required bool agentOnly,
  }) => tx.query(
    '''
SELECT a.attempt_pk,a.request_id,a.capability,a.origin,a.budget_day,
  a.offset_minutes,a.state,a.dispatch_state
FROM usage_attempts a
WHERE a.owner_id=? AND a.ai_id=?
  AND a.state IN ('reserved','pendingReview')
  ${agentOnly ? "AND a.origin='agent'" : ''}
  AND EXISTS (
    SELECT 1 FROM usage_allocations al
    WHERE al.attempt_pk=a.attempt_pk AND al.bucket_kind='capabilityTokens'
      AND al.initial_bound IS NULL
  )
ORDER BY a.attempt_pk''',
    [ownerId, aiId],
  );
}
