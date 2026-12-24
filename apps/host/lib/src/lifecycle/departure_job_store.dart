/// R3/E2：离开作业与回执的 SQLite 持久化（migration 1333）。
///
/// 表/列名与 `backup_migrations.dart` 的 1333 完全一致：
/// * `departure_jobs(account_id PK, ai_disposition, state, cleaned_json,
///   pending_json, failed_json, retention_state, receipt_json, failure_reason,
///   created_at, updated_at)`，state ∈ frozen | cleaning | done | failed；
/// * `deletion_receipts` 增量列 `pending_cleanup_json` / `failed_json` /
///   `retention_state`；
/// * `departure_ledger` 增量列 `departed_at` / `rotation_due_at` / `state` /
///   `progress_json`。
///
/// 证据边界：`deletion_receipts` 插入与 `departure_ledger` 的
/// `departed_at/state` 更新在同一事务内完成，1333 的触发器据此把
/// `account_departed` 写入 `evidence_outbox`（本文件不直接写 outbox）。
///
/// 对没有 1333 的旧库/缩减迁移集，所有方法都先探测 schema：写入类方法由调用方
/// 依据 [hasSchema] 决定是否走持久化路径；读取类方法返回空列表（不抛错），
/// 供恢复/回放侧在旧快照上安全读取。
library;

import 'dart:convert';

import '../storage/database.dart';
import 'departure.dart';

/// `departure_jobs` / `departure_ledger` 表名常量（回放/演练侧复用）。
const String departureJobsTable = 'departure_jobs';
const String deletionReceiptsTable = 'deletion_receipts';
const String departureLedgerTable = 'departure_ledger';

/// `departure_jobs.state` 取值（与 1333 CHECK 约束一致）。
abstract final class DepartureJobStates {
  /// 新任务认领已冻结、授权已撤销；清理尚未提交。
  static const String frozen = 'frozen';

  /// 清理（purge）进行中/已提交但回执尚未落盘。
  static const String cleaning = 'cleaning';

  /// 清理 + 回执均已完成；`receipt_json` 为可核对结果。
  static const String done = 'done';

  /// 作业失败（`failure_reason` 记录安全原因），可 resume 重试。
  static const String failed = 'failed';
}

/// 解码 JSON 对象（容错：非 JSON/非对象返回空 map）。
Map<String, Object?> decodeDepartureJsonObject(Object? raw) {
  if (raw is Map) return raw.cast<String, Object?>();
  if (raw is! String || raw.trim().isEmpty) return <String, Object?>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {
    // 损坏的进度 JSON 视为空；调用方会按未完成步骤重跑（幂等）。
  }
  return <String, Object?>{};
}

/// 解码 JSON 列表（容错：`{items: [...]}` 也接受；其它返回空列表）。
List<Map<String, Object?>> decodeDepartureJsonList(Object? raw) {
  Object? decoded = raw;
  if (raw is String) {
    if (raw.trim().isEmpty) return <Map<String, Object?>>[];
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return <Map<String, Object?>>[];
    }
  }
  if (decoded is Map && decoded['items'] is List) decoded = decoded['items'];
  if (decoded is! List) return <Map<String, Object?>>[];
  return <Map<String, Object?>>[
    for (final item in decoded)
      if (item is Map) item.cast<String, Object?>(),
  ];
}

/// `departure_jobs` 的一行（只含标识/计数/原因/回执 JSON，不含正文）。
class DepartureJobRecord {
  const DepartureJobRecord({
    required this.accountId,
    required this.aiDisposition,
    required this.state,
    required this.cleanedJson,
    required this.pendingJson,
    required this.failedJson,
    required this.retentionState,
    required this.receiptJson,
    required this.failureReason,
    required this.createdAt,
    required this.updatedAt,
  });

  final String accountId;
  final String aiDisposition;

  /// frozen | cleaning | done | failed。
  final String state;
  final String cleanedJson;
  final String pendingJson;
  final String failedJson;
  final String retentionState;
  final String? receiptJson;
  final String? failureReason;
  final String createdAt;
  final String updatedAt;

  bool get isDone => state == DepartureJobStates.done;

  Map<String, Object?> get cleaned => decodeDepartureJsonObject(cleanedJson);
  List<Map<String, Object?>> get pending => decodeDepartureJsonList(pendingJson);
  List<Map<String, Object?>> get failed => decodeDepartureJsonList(failedJson);

  /// 清理是否已提交（`cleaned_json.purgedAt` 存在）。
  bool get purgeCommitted => cleaned['purgedAt'] != null;

  Map<String, Object?> toJson() => <String, Object?>{
    'accountId': accountId,
    'aiDisposition': aiDisposition,
    'state': state,
    'cleaned': cleaned,
    'pending': pending,
    'failed': failed,
    'retentionState': retentionState,
    'receipt': receiptJson == null
        ? null
        : decodeDepartureJsonObject(receiptJson),
    'failureReason': failureReason,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };

  static DepartureJobRecord? fromRow(Map<String, Object?> row) {
    final accountId = row['account_id'] as String?;
    if (accountId == null) return null;
    return DepartureJobRecord(
      accountId: accountId,
      aiDisposition: (row['ai_disposition'] as String?) ?? 'delete',
      state: (row['state'] as String?) ?? DepartureJobStates.cleaning,
      cleanedJson: (row['cleaned_json'] as String?) ?? '{}',
      pendingJson: (row['pending_json'] as String?) ?? '[]',
      failedJson: (row['failed_json'] as String?) ?? '[]',
      retentionState:
          (row['retention_state'] as String?) ??
          BackupRetentionState.pendingRotation.name,
      receiptJson: row['receipt_json'] as String?,
      failureReason: row['failure_reason'] as String?,
      createdAt: (row['created_at'] as String?) ?? '',
      updatedAt: (row['updated_at'] as String?) ?? '',
    );
  }
}

/// 离开作业/回执/离开台账的 SQLite 持久化与读取（含回放/演练读取器）。
class SqliteDepartureJobStore {
  SqliteDepartureJobStore({required Database database}) : _database = database;

  final Database _database;
  bool? _schemaReady;

  /// 1333 的离开相关表/列是否齐备（首次调用探测后缓存）。
  Future<bool> hasSchema() async {
    final cached = _schemaReady;
    if (cached != null) return cached;
    final ready = await _probeSchema();
    _schemaReady = ready;
    return ready;
  }

  Future<bool> _probeSchema() async {
    final tables = await _tables();
    if (!tables.containsAll(const <String>[
      departureJobsTable,
      deletionReceiptsTable,
      departureLedgerTable,
    ])) {
      return false;
    }
    final jobColumns = await _columns(departureJobsTable);
    final receiptColumns = await _columns(deletionReceiptsTable);
    final ledgerColumns = await _columns(departureLedgerTable);
    return jobColumns.containsAll(const <String>[
          'account_id',
          'ai_disposition',
          'state',
          'cleaned_json',
          'pending_json',
          'failed_json',
          'retention_state',
          'receipt_json',
          'failure_reason',
          'created_at',
          'updated_at',
        ]) &&
        receiptColumns.containsAll(const <String>[
          'pending_cleanup_json',
          'failed_json',
          'retention_state',
        ]) &&
        ledgerColumns.containsAll(const <String>[
          'departed_at',
          'rotation_due_at',
          'state',
          'progress_json',
        ]);
  }

  // --- 作业行读写 -------------------------------------------------------------

  /// 读取单个账号的离开作业；无作业或表不存在时返回 null。
  Future<DepartureJobRecord?> read(String accountId) async {
    if (!await _tableExists(departureJobsTable)) return null;
    final rows = await _database.query(
      'SELECT * FROM $departureJobsTable WHERE account_id = ?',
      [accountId],
    );
    if (rows.isEmpty) return null;
    return DepartureJobRecord.fromRow(rows.single);
  }

  /// 读取全部离开作业（管理端/证据核对）。
  Future<List<DepartureJobRecord>> readAll() async {
    if (!await _tableExists(departureJobsTable)) return const [];
    final rows = await _database.query(
      'SELECT * FROM $departureJobsTable ORDER BY created_at, account_id',
    );
    return <DepartureJobRecord>[
      for (final row in rows) ?DepartureJobRecord.fromRow(row),
    ];
  }

  /// 新建作业行（state='cleaning'，等待冻结/撤销/清理）。已存在则不变。
  Future<void> begin({
    required String accountId,
    required String aiDisposition,
    required String nowIso,
  }) async {
    await _database.execute(
      'INSERT INTO $departureJobsTable '
      '(account_id, ai_disposition, state, cleaned_json, pending_json, '
      'failed_json, retention_state, created_at, updated_at) '
      "VALUES (?, ?, 'cleaning', '{}', '[]', '[]', 'pendingRotation', ?, ?) "
      'ON CONFLICT(account_id) DO NOTHING',
      [accountId, aiDisposition, nowIso, nowIso],
    );
  }

  /// 合并 `cleaned_json` 并可选推进 state；返回合并后的 cleaned 对象。
  Future<Map<String, Object?>> updateCleaned({
    required String accountId,
    required Map<String, Object?> fields,
    String? state,
    required String updatedAt,
    bool clearFailure = false,
  }) async {
    late Map<String, Object?> merged;
    await _database.transaction((tx) async {
      merged = await updateCleanedInTx(
        tx,
        accountId: accountId,
        fields: fields,
        state: state,
        updatedAt: updatedAt,
        clearFailure: clearFailure,
      );
    });
    return merged;
  }

  /// 在 **调用方事务内** 合并 `cleaned_json`（冻结/撤销与计数原子提交，
  /// 中断重入不会丢失已处理计数）。`departure_jobs` 不存在/无行时返回合并值
  /// 但不落盘（缩减迁移集/旧库兼容）。
  static Future<Map<String, Object?>> updateCleanedInTx(
    Tx tx, {
    required String accountId,
    required Map<String, Object?> fields,
    String? state,
    required String updatedAt,
    bool clearFailure = false,
  }) async {
    final merged = <String, Object?>{...fields};
    if (!await _tableExistsInTx(tx, departureJobsTable)) return merged;
    final rows = await tx.query(
      'SELECT cleaned_json FROM $departureJobsTable WHERE account_id = ?',
      [accountId],
    );
    if (rows.isEmpty) return merged;
    final current = decodeDepartureJsonObject(rows.single['cleaned_json']);
    current.addAll(fields);
    merged
      ..clear()
      ..addAll(current);
    final clear = clearFailure ? 'failure_reason = NULL, ' : '';
    if (state != null) {
      await tx.execute(
        'UPDATE $departureJobsTable SET cleaned_json = ?, state = ?, '
        '${clear}updated_at = ? WHERE account_id = ?',
        [jsonEncode(current), state, updatedAt, accountId],
      );
    } else {
      await tx.execute(
        'UPDATE $departureJobsTable SET cleaned_json = ?, '
        '${clear}updated_at = ? WHERE account_id = ?',
        [jsonEncode(current), updatedAt, accountId],
      );
    }
    return merged;
  }

  /// 推进作业状态（frozen/cleaning）。
  Future<void> setState({
    required String accountId,
    required String state,
    required String updatedAt,
  }) async {
    await _database.execute(
      'UPDATE $departureJobsTable SET state = ?, updated_at = ? '
      'WHERE account_id = ?',
      [state, updatedAt, accountId],
    );
  }

  /// 记录失败：state='failed' + 安全原因（不含正文）。
  Future<void> markFailed({
    required String accountId,
    required String reason,
    required String updatedAt,
  }) async {
    if (!await _tableExists(departureJobsTable)) return;
    await _database.execute(
      "UPDATE $departureJobsTable SET state = 'failed', failure_reason = ?, "
      'updated_at = ? WHERE account_id = ?',
      [reason, updatedAt, accountId],
    );
  }

  /// 在 **purge 事务内**把清理结果写入作业行（同事务：清理与进度不可分离）。
  ///
  /// * 已存在 `purgedAt`（并发/恢复重入）时不覆盖已有计数，保证重复清理
  ///   不会把真实计数覆盖成空计数。
  /// * `departure_jobs` 不存在（缩减迁移集）时静默跳过。
  static Future<void> markPurgedInTx(
    Tx tx, {
    required String accountId,
    required Map<String, Object?> purgeFields,
    required String updatedAt,
  }) async {
    if (!await _tableExistsInTx(tx, departureJobsTable)) return;
    final rows = await tx.query(
      'SELECT cleaned_json FROM $departureJobsTable WHERE account_id = ?',
      [accountId],
    );
    if (rows.isEmpty) return;
    final current = decodeDepartureJsonObject(rows.single['cleaned_json']);
    if (current['purgedAt'] != null) return;
    current.addAll(purgeFields);
    await tx.execute(
      'UPDATE $departureJobsTable SET cleaned_json = ?, state = ?, '
      'failure_reason = NULL, updated_at = ? WHERE account_id = ?',
      [
        jsonEncode(current),
        DepartureJobStates.cleaning,
        updatedAt,
        accountId,
      ],
    );
  }

  /// 在 **单个事务内**写入回执、离开台账与作业完成状态。
  ///
  /// * `deletion_receipts`：按确定性 id upsert（首次 INSERT 触发 1333 的
  ///   `account_departed` 证据触发器；重复 upsert 不重复触发）。
  /// * `departure_ledger`：先以 NULL `departed_at` 插入（或保留旧行），再
  ///   UPDATE 写入 `departed_at` / `rotation_due_at` / `state='done'`，使
  ///   `AFTER UPDATE OF departed_at, state` 触发器恰好触发一次；重复调用
  ///   写入相同值，触发器 WHEN 条件不成立，不重复记证据。
  /// * `departure_jobs`：state='done' + `receipt_json` + 清理后的 pending/failed。
  Future<void> persistReceipt({
    required DepartureReceipt receipt,
    required Map<String, Object?> cleaned,
    required List<Map<String, Object?>> pending,
    required List<Map<String, Object?>> failed,
    required String progressJson,
    required String updatedAt,
  }) async {
    final generatedIso = receipt.generatedAt.toUtc().toIso8601String();
    final departedIso = receipt.departedAt.toUtc().toIso8601String();
    final dueIso = receipt.backupRotationDueAt.toUtc().toIso8601String();
    final countsJson = jsonEncode(receipt.objectCounts);
    await _database.transaction((tx) async {
      await tx.execute(
        'INSERT INTO $deletionReceiptsTable '
        '(id, account_id, generated_at, object_counts, backup_rotation_due_at, '
        'ai_disposition, pending_cleanup_json, failed_json, retention_state) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(id) DO UPDATE SET '
        'account_id = excluded.account_id, '
        'generated_at = excluded.generated_at, '
        'object_counts = excluded.object_counts, '
        'backup_rotation_due_at = excluded.backup_rotation_due_at, '
        'ai_disposition = excluded.ai_disposition, '
        'pending_cleanup_json = excluded.pending_cleanup_json, '
        'failed_json = excluded.failed_json, '
        'retention_state = excluded.retention_state',
        [
          receipt.receiptId,
          receipt.accountId,
          generatedIso,
          countsJson,
          dueIso,
          receipt.aiDisposition.name,
          jsonEncode(pending),
          jsonEncode(failed),
          receipt.retentionState.name,
        ],
      );
      await tx.execute(
        'INSERT INTO $departureLedgerTable '
        '(account_id, object_counts, moments_to_anonymize, state) '
        "VALUES (?, ?, ?, 'done') ON CONFLICT(account_id) DO NOTHING",
        [receipt.accountId, countsJson, receipt.momentsAnonymized],
      );
      await tx.execute(
        'UPDATE $departureLedgerTable SET object_counts = ?, '
        'moments_to_anonymize = ?, departed_at = ?, rotation_due_at = ?, '
        'state = ?, progress_json = ? WHERE account_id = ?',
        [
          countsJson,
          receipt.momentsAnonymized,
          departedIso,
          dueIso,
          DepartureJobStates.done,
          progressJson,
          receipt.accountId,
        ],
      );
      await tx.execute(
        'UPDATE $departureJobsTable SET state = ?, cleaned_json = ?, '
        'pending_json = ?, failed_json = ?, retention_state = ?, '
        'receipt_json = ?, failure_reason = NULL, updated_at = ? '
        'WHERE account_id = ?',
        [
          DepartureJobStates.done,
          jsonEncode(cleaned),
          jsonEncode(pending),
          jsonEncode(failed),
          receipt.retentionState.name,
          jsonEncode(receipt.toJson()),
          updatedAt,
          receipt.accountId,
        ],
      );
    });
  }

  // --- 回放/演练读取器（只读；旧库缺列时返回空值，不抛错） -------------------

  /// `departure_ledger` 全部行（account_id, object_counts, moments_to_anonymize,
  /// departed_at, rotation_due_at, state, progress_json）。
  Future<List<Map<String, Object?>>> readDepartureLedger() async {
    if (!await _tableExists(departureLedgerTable)) return const [];
    final columns = await _columns(departureLedgerTable);
    String optional(String name, String fallback) =>
        columns.contains(name) ? name : '$fallback AS $name';
    return _database.query(
      'SELECT account_id, object_counts, moments_to_anonymize, '
      "${optional('departed_at', 'NULL')}, "
      "${optional('rotation_due_at', 'NULL')}, "
      "${optional('state', "'done'")}, "
      "${optional('progress_json', "'{}'")} "
      'FROM $departureLedgerTable ORDER BY account_id',
    );
  }

  /// `deletion_receipts` 全部行（含 1333 的 pending/failed/retention 列）。
  Future<List<Map<String, Object?>>> readDeletionReceipts() async {
    if (!await _tableExists(deletionReceiptsTable)) return const [];
    final columns = await _columns(deletionReceiptsTable);
    String optional(String name, String fallback) =>
        columns.contains(name) ? name : '$fallback AS $name';
    return _database.query(
      'SELECT id, account_id, generated_at, object_counts, '
      'backup_rotation_due_at, ai_disposition, '
      "${optional('pending_cleanup_json', "'{}'")}, "
      "${optional('failed_json', "'{}'")}, "
      "${optional('retention_state', "'pendingRotation'")} "
      'FROM $deletionReceiptsTable ORDER BY generated_at, account_id',
    );
  }

  /// `departure_jobs` 全部行（原始列；无 1333 时为空列表）。
  Future<List<Map<String, Object?>>> readDepartureJobs() async {
    if (!await _tableExists(departureJobsTable)) return const [];
    return _database.query(
      'SELECT account_id, ai_disposition, state, cleaned_json, pending_json, '
      'failed_json, retention_state, receipt_json, failure_reason, '
      'created_at, updated_at FROM $departureJobsTable '
      'ORDER BY created_at, account_id',
    );
  }

  /// 回放/核对所需的离开侧状态快照：离开台账 + 删除回执 + 离开作业。
  Future<Map<String, Object?>> readDepartureEvidence() async => <String, Object?>{
    'departureLedger': await readDepartureLedger(),
    'deletionReceipts': await readDeletionReceipts(),
    'departureJobs': await readDepartureJobs(),
  };

  /// 某账号已存回执的 JSON（来自 `departure_jobs.receipt_json`）；无则 null。
  Future<Map<String, Object?>?> readStoredReceipt(String accountId) async {
    final record = await read(accountId);
    final raw = record?.receiptJson;
    if (raw == null) return null;
    final decoded = decodeDepartureJsonObject(raw);
    return decoded.isEmpty ? null : decoded;
  }

  // --- 探测辅助 ---------------------------------------------------------------

  Future<Set<String>> _tables() async {
    final rows = await _database.query(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    return <String>{for (final row in rows) row['name']! as String};
  }

  Future<bool> _tableExists(String table) async =>
      (await _tables()).contains(table);

  Future<Set<String>> _columns(String table) async {
    final rows = await _database.query('PRAGMA table_info("$table")');
    return <String>{for (final row in rows) row['name']! as String};
  }

  static Future<bool> _tableExistsInTx(Tx tx, String table) async {
    final rows = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    return rows.isNotEmpty;
  }
}
