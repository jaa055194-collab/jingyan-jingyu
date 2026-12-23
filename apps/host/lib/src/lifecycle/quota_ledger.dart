/// R3/A4 SQLite 配额账本：对象计量、上传预占/结算/释放、阈值告警与对账。
///
/// 口径（GPT大人 2026-12-20 对齐）：
/// * 聊天配额按对象计量：`attachments` 中视频、语音、普通文件按 `(owner, id)`
///   去重计一次；图片/文字排除；VRM/Live2D 独立。多引用共享同一附件只计一次。
/// * 上传前在 SQLite 写事务内以 `effectiveUsed = used + reserved` 评估并写入
///   `quota_reservations(owner, uploadId)`；完成时同事务结算为 `(owner, attachmentId)`；
///   中止/超时/中断恢复释放预占。
/// * 结算后首次跨 80%/100% 阈值持久化一条告警事件；回落后重新允许触发。
/// * 存量附件无需回填对象表：用量直接由 `attachments` 聚合，已有超额账号保留原数据。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'quota.dart';

/// 兼容旧 `lifecycleUploadPreview/Commit` 路由的预占前缀；对账时不绑定附件上传表。
const String quotaCompatUploadPrefix = 'compat:';

String _iso(DateTime value) {
  final u = value.toUtc();
  String p(int v, int w) => v.toString().padLeft(w, '0');
  final micros = u.millisecond * 1000 + u.microsecond;
  return '${p(u.year, 4)}-${p(u.month, 2)}-${p(u.day, 2)}'
      'T${p(u.hour, 2)}:${p(u.minute, 2)}:${p(u.second, 2)}'
      '.${p(micros, 6)}Z';
}

/// 一条持久化的配额阈值告警事件（不含任何附件正文或路径）。
class QuotaAlert {
  const QuotaAlert({
    required this.id,
    required this.threshold,
    required this.usedBytes,
    required this.reservedBytes,
    required this.quotaBytes,
    required this.createdAt,
  });

  final int id;
  final String threshold;
  final int usedBytes;
  final int reservedBytes;
  final int quotaBytes;
  final String createdAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'threshold': threshold,
    'usedBytes': usedBytes,
    'reservedBytes': reservedBytes,
    'quotaBytes': quotaBytes,
    'createdAt': createdAt,
  };
}

/// 账号配额快照（读接口与测试共用）。
class QuotaUsage {
  const QuotaUsage({
    required this.usedBytes,
    required this.reservedBytes,
    required this.quotaBytes,
    required this.quotaWarning,
    required this.aboveFull,
    required this.alerts,
  });

  final int usedBytes;
  final int reservedBytes;
  final int quotaBytes;
  final bool quotaWarning;
  final bool aboveFull;
  final List<QuotaAlert> alerts;

  int get effectiveUsedBytes => usedBytes + reservedBytes;
}

/// 一次对账/恢复的结果。
class QuotaReconcileReport {
  const QuotaReconcileReport({
    required this.releasedReservations,
    required this.syncedOwners,
    required this.alertsCreated,
  });

  final int releasedReservations;
  final int syncedOwners;
  final int alertsCreated;
}

/// SQLite 配额账本。所有写操作都接收调用方事务 `Tx` 或自行开事务。
class QuotaLedger implements UploadQuotaLedger {
  QuotaLedger({
    required Database database,
    Clock clock = const SystemClock(),
    this.quotaBytes = QuotaPolicy.defaultQuotaBytes,
    this.reservationTtl = const Duration(hours: 2),
    QuotaDiskProbe? diskProbe,
  }) : _database = database,
       _clock = clock,
       _diskProbe = diskProbe;

  static const String defaultOwner = 'default';

  final Database _database;
  final Clock _clock;
  final int quotaBytes;

  /// 上传预占有效期；超时后按上传实例条件释放并中止对应 pending 上传。
  final Duration reservationTtl;

  final QuotaDiskProbe? _diskProbe;

  /// 兼容预览路由的预占有效期（短于真实上传）。
  static const Duration compatReservationTtl = Duration(minutes: 15);

  /// 当前磁盘剩余/总量。未注入真实探针时返回保守未知值（1/1，不触发磁盘告警）。
  @override
  Future<({int freeBytes, int totalBytes})> diskSpace() async {
    final probe = _diskProbe;
    if (probe == null) return (freeBytes: 1, totalBytes: 1);
    try {
      final value = await probe();
      if (value.freeBytes < 0 ||
          value.totalBytes <= 0 ||
          value.freeBytes > value.totalBytes) {
        return (freeBytes: 1, totalBytes: 1);
      }
      return value;
    } catch (_) {
      return (freeBytes: 1, totalBytes: 1);
    }
  }

  Future<QuotaUsage> usage(String ownerAccountId, {DateTime? at}) =>
      _database.transaction(
        (tx) => usageInTransaction(tx, ownerAccountId, at: at),
      );

  Future<QuotaUsage> usageInTransaction(
    Tx tx,
    String ownerAccountId, {
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final used = await _usedInTransaction(tx, ownerAccountId);
    final reserved = await _reservedInTransaction(tx, ownerAccountId, now);
    final alerts = await _alertsInTransaction(tx, ownerAccountId);
    final effective = used + reserved;
    return QuotaUsage(
      usedBytes: used,
      reservedBytes: reserved,
      quotaBytes: quotaBytes,
      quotaWarning: QuotaPolicy.isWarning(effective, quotaBytes),
      aboveFull: QuotaPolicy.isFull(effective, quotaBytes),
      alerts: alerts,
    );
  }

  Future<List<QuotaAlert>> alerts(String ownerAccountId, {int limit = 20}) async {
    final rows = await _database.query(
      'SELECT id, threshold, used_bytes, reserved_bytes, quota_bytes, created_at '
      'FROM quota_alerts WHERE owner_account_id = ? ORDER BY id DESC LIMIT ?',
      [ownerAccountId, limit],
    );
    return [for (final row in rows) _alertFromRow(row)];
  }

  /// 当前预占状态：`reserved` / `settled` / `released` / `expired` / null。
  ///
  /// `reserved` 但已超过 `expires_at` 时返回 `expired`，完成结算据此拒绝。
  @override
  Future<String?> reservationStatus(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    DateTime? at,
  }) async {
    final rows = await tx.query(
      'SELECT status, expires_at FROM quota_reservations '
      'WHERE owner_account_id = ? AND upload_id = ?',
      [ownerAccountId, uploadId],
    );
    if (rows.isEmpty) return null;
    final status = rows.single['status'] as String?;
    if (status == 'reserved') {
      final expiresAt = DateTime.parse(rows.single['expires_at']! as String);
      if (!expiresAt.isAfter((at ?? _clock.now()).toUtc())) return 'expired';
    }
    return status;
  }

  /// 在调用方事务内评估并预占一次上传。
  ///
  /// `effectiveUsed = 已结算对象字节 + 其他未过期预占字节`；超过 80% 时返回
  /// `quotaWarning`，达到 100% 时只拦截 > 50 MiB 的新视频/普通文件。
  @override
  Future<Result<QuotaDecision>> reserveInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    required UploadKind kind,
    required int declaredBytes,
    required ({int freeBytes, int totalBytes}) disk,
    DateTime? at,
    Duration? ttl,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final expired = await releaseExpiredInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      at: now,
    );
    if (expired.released > 0) {
      await _syncQuotaInTransaction(tx, ownerAccountId, now: now);
    }
    final used = await _usedInTransaction(tx, ownerAccountId);
    final reserved = await _reservedInTransaction(tx, ownerAccountId, now);
    final decision = QuotaPolicy.evaluate(
      usedBytes: used,
      reservedBytes: reserved,
      quotaBytes: quotaBytes,
      kind: kind,
      uploadBytes: declaredBytes,
      diskFreeBytes: disk.freeBytes,
      diskTotalBytes: disk.totalBytes,
    );
    if (decision.isErr) return Err(decision.failureOrNull!);
    final expiresAt = now.add(ttl ?? reservationTtl);
    await tx.execute(
      'INSERT INTO quota_reservations(owner_account_id, upload_id, kind, '
      'reserved_bytes, status, created_at, expires_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        ownerAccountId,
        uploadId,
        kind.name,
        QuotaPolicy.isMetered(kind) ? declaredBytes : 0,
        'reserved',
        _iso(now),
        _iso(expiresAt),
      ],
    );
    return Ok(decision.value);
  }

  /// 完成结算：把 `(owner, uploadId)` 预占转换为 `(owner, attachmentId)` 对象。
  ///
  /// 调用方必须已在同一事务内插入 `attachments` 行；实际字节以该行为准。
  @override
  Future<Result<void>> settleInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    required String attachmentId,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final rows = await tx.query(
      'SELECT status, expires_at FROM quota_reservations '
      'WHERE owner_account_id = ? AND upload_id = ?',
      [ownerAccountId, uploadId],
    );
    if (rows.isEmpty || rows.single['status'] != 'reserved') {
      return err(FailureCode.conflict, 'upload reservation is not active');
    }
    final expiresAt = DateTime.parse(rows.single['expires_at']! as String);
    if (!expiresAt.isAfter(now)) {
      return err(FailureCode.conflict, 'upload reservation expired');
    }
    final attachment = await tx.query(
      'SELECT owner_account_id FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (attachment.isEmpty ||
        attachment.single['owner_account_id'] != ownerAccountId) {
      return err(FailureCode.conflict, 'attachment missing for settlement');
    }
    await tx.execute(
      "UPDATE quota_reservations SET status = 'settled', "
      'settled_attachment_id = ?, settled_at = ? '
      "WHERE owner_account_id = ? AND upload_id = ? AND status = 'reserved'",
      [attachmentId, _iso(now), ownerAccountId, uploadId],
    );
    await _syncQuotaInTransaction(tx, ownerAccountId, now: now);
    return const Ok<void>(null);
  }

  /// 兼容旧上传预览/记用量路由的直接结算：把预占转为按对象计量的直接用量。
  Future<Result<void>> settleDirectInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    required String usageId,
    required UploadKind kind,
    required int actualBytes,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final rows = await tx.query(
      'SELECT status, expires_at FROM quota_reservations '
      'WHERE owner_account_id = ? AND upload_id = ?',
      [ownerAccountId, uploadId],
    );
    if (rows.isEmpty || rows.single['status'] != 'reserved') {
      return err(FailureCode.conflict, 'upload reservation is not active');
    }
    final expiresAt = DateTime.parse(rows.single['expires_at']! as String);
    if (!expiresAt.isAfter(now)) {
      return err(FailureCode.conflict, 'upload reservation expired');
    }
    final counted = QuotaPolicy.isMetered(kind) ? actualBytes : 0;
    if (counted > 0) {
      await tx.execute(
        'INSERT INTO quota_direct_usage(owner_account_id, usage_id, kind, bytes, created_at) '
        'VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(owner_account_id, usage_id) DO NOTHING',
        [ownerAccountId, usageId, kind.name, counted, _iso(now)],
      );
    }
    await tx.execute(
      "UPDATE quota_reservations SET status = 'settled', "
      'settled_attachment_id = ?, settled_at = ? '
      "WHERE owner_account_id = ? AND upload_id = ? AND status = 'reserved'",
      ['direct:$usageId', _iso(now), ownerAccountId, uploadId],
    );
    await _syncQuotaInTransaction(tx, ownerAccountId, now: now);
    return const Ok<void>(null);
  }

  /// 释放一次预占（中止/失败）；已结算或已释放时为空操作（幂等）。
  @override
  Future<void> releaseInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String uploadId,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final updated = await tx.execute(
      "UPDATE quota_reservations SET status = 'released' "
      "WHERE owner_account_id = ? AND upload_id = ? AND status = 'reserved'",
      [ownerAccountId, uploadId],
    );
    if (updated > 0) {
      await _syncQuotaInTransaction(tx, ownerAccountId, now: now);
    }
  }

  /// 对象被删除后同步缓存用量并复位阈值状态（下次跨线可再次触发）。
  @override
  Future<void> onAttachmentDeletedInTransaction(
    Tx tx, {
    required String ownerAccountId,
    DateTime? at,
  }) => _syncQuotaInTransaction(
    tx,
    ownerAccountId,
    now: (at ?? _clock.now()).toUtc(),
  );

  /// 释放所有已过期的 `reserved` 预占；真实上传同时标记为 `aborted` 并清理分片账本。
  Future<({int released, Set<String> owners})> releaseExpiredInTransaction(
    Tx tx, {
    String? ownerAccountId,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final nowIso = _iso(now);
    final rows = ownerAccountId == null
        ? await tx.query(
            "SELECT owner_account_id, upload_id FROM quota_reservations "
            "WHERE status = 'reserved' AND expires_at <= ?",
            [nowIso],
          )
        : await tx.query(
            "SELECT owner_account_id, upload_id FROM quota_reservations "
            "WHERE status = 'reserved' AND expires_at <= ? AND owner_account_id = ?",
            [nowIso, ownerAccountId],
          );
    final owners = <String>{};
    var released = 0;
    for (final row in rows) {
      final owner = row['owner_account_id']! as String;
      final uploadId = row['upload_id']! as String;
      final updated = await tx.execute(
        "UPDATE quota_reservations SET status = 'released' "
        "WHERE owner_account_id = ? AND upload_id = ? AND status = 'reserved'",
        [owner, uploadId],
      );
      if (updated == 0) continue;
      released++;
      owners.add(owner);
      if (!uploadId.startsWith(quotaCompatUploadPrefix)) {
        final aborted = await tx.execute(
          "UPDATE attachment_uploads SET status = 'aborted' "
          "WHERE id = ? AND owner_account_id = ? AND status = 'pending'",
          [uploadId, owner],
        );
        if (aborted > 0) {
          await tx.execute(
            'DELETE FROM attachment_upload_chunks WHERE upload_id = ?',
            [uploadId],
          );
        }
      }
    }
    return (released: released, owners: owners);
  }

  /// 启动/按需对账：释放过期预占、按对象重算缓存用量与阈值状态。
  Future<QuotaReconcileReport> reconcile({
    String? ownerAccountId,
    DateTime? at,
  }) => _database.transaction((tx) async {
    final now = (at ?? _clock.now()).toUtc();
    final expired = await releaseExpiredInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      at: now,
    );
    final Set<String> owners;
    if (ownerAccountId != null) {
      owners = {ownerAccountId};
    } else {
      final rows = await tx.query(
        'SELECT owner_account_id FROM attachments '
        'UNION SELECT owner_account_id FROM quota_reservations '
        'UNION SELECT owner_account_id FROM quota_alert_state '
        'UNION SELECT owner_account_id FROM quota_direct_usage',
      );
      owners = {
        for (final row in rows) row['owner_account_id']! as String,
      };
    }
    var alertsCreated = 0;
    for (final owner in owners) {
      alertsCreated += await _syncQuotaInTransaction(tx, owner, now: now);
    }
    return QuotaReconcileReport(
      releasedReservations: expired.released,
      syncedOwners: owners.length,
      alertsCreated: alertsCreated,
    );
  });

  /// 兼容旧 `lifecycleUploadPreview` 路由的预占（自行开事务，短 TTL）。
  Future<Result<QuotaDecision>> reserveCompat({
    required String ownerAccountId,
    required String permitId,
    required UploadKind kind,
    required int declaredBytes,
    DateTime? at,
  }) async {
    final disk = await diskSpace();
    return _database.transaction(
      (tx) => reserveInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        uploadId: '$quotaCompatUploadPrefix$permitId',
        kind: kind,
        declaredBytes: declaredBytes,
        disk: disk,
        at: at,
        ttl: compatReservationTtl,
      ),
    );
  }

  /// 兼容旧 `lifecycleUploadCommit` 路由的直接结算（自行开事务）。
  Future<Result<void>> settleCompat({
    required String ownerAccountId,
    required String permitId,
    required UploadKind kind,
    required int actualBytes,
    DateTime? at,
  }) => _database.transaction(
    (tx) => settleDirectInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      uploadId: '$quotaCompatUploadPrefix$permitId',
      usageId: 'compat-$permitId',
      kind: kind,
      actualBytes: actualBytes,
      at: at,
    ),
  );

  /// 释放兼容预占（自行开事务）。
  Future<void> releaseCompat({
    required String ownerAccountId,
    required String permitId,
    DateTime? at,
  }) => _database.transaction(
    (tx) => releaseInTransaction(
      tx,
      ownerAccountId: ownerAccountId,
      uploadId: '$quotaCompatUploadPrefix$permitId',
      at: at,
    ),
  );

  // --- internals -------------------------------------------------------------

  Future<int> _usedInTransaction(Tx tx, String ownerAccountId) async {
    final attachments = await tx.query(
      "SELECT COALESCE(SUM(size), 0) AS total FROM attachments "
      "WHERE owner_account_id = ? AND kind IN ('video','voice','file')",
      [ownerAccountId],
    );
    final direct = await tx.query(
      'SELECT COALESCE(SUM(bytes), 0) AS total FROM quota_direct_usage '
      'WHERE owner_account_id = ?',
      [ownerAccountId],
    );
    return (attachments.single['total']! as int) +
        (direct.single['total']! as int);
  }

  Future<int> _reservedInTransaction(
    Tx tx,
    String ownerAccountId,
    DateTime now,
  ) async {
    final rows = await tx.query(
      "SELECT COALESCE(SUM(reserved_bytes), 0) AS total FROM quota_reservations "
      "WHERE owner_account_id = ? AND status = 'reserved' AND expires_at > ?",
      [ownerAccountId, _iso(now)],
    );
    return rows.single['total']! as int;
  }

  Future<List<QuotaAlert>> _alertsInTransaction(
    Tx tx,
    String ownerAccountId,
  ) async {
    final rows = await tx.query(
      'SELECT id, threshold, used_bytes, reserved_bytes, quota_bytes, created_at '
      'FROM quota_alerts WHERE owner_account_id = ? ORDER BY id DESC LIMIT 20',
      [ownerAccountId],
    );
    return [for (final row in rows) _alertFromRow(row)];
  }

  QuotaAlert _alertFromRow(Map<String, Object?> row) => QuotaAlert(
    id: (row['id']! as num).toInt(),
    threshold: row['threshold']! as String,
    usedBytes: (row['used_bytes']! as num).toInt(),
    reservedBytes: (row['reserved_bytes']! as num).toInt(),
    quotaBytes: (row['quota_bytes']! as num).toInt(),
    createdAt: row['created_at']! as String,
  );

  /// 重算缓存用量、更新阈值状态；跨线时各写一条告警事件（回落后复位）。
  Future<int> _syncQuotaInTransaction(
    Tx tx,
    String ownerAccountId, {
    required DateTime now,
  }) async {
    final used = await _usedInTransaction(tx, ownerAccountId);
    final reserved = await _reservedInTransaction(tx, ownerAccountId, now);
    final effective = used + reserved;
    await tx.execute(
      'INSERT INTO quota(account_id, used_bytes, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(account_id) DO UPDATE SET '
      'used_bytes = excluded.used_bytes, updated_at = excluded.updated_at',
      [ownerAccountId, used, _iso(now)],
    );
    final aboveWarn = QuotaPolicy.isWarning(effective, quotaBytes);
    final aboveFull = QuotaPolicy.isFull(effective, quotaBytes);
    final stateRows = await tx.query(
      'SELECT above_warning, above_full FROM quota_alert_state '
      'WHERE owner_account_id = ?',
      [ownerAccountId],
    );
    final prevWarn =
        stateRows.isNotEmpty && (stateRows.single['above_warning'] as int) != 0;
    final prevFull =
        stateRows.isNotEmpty && (stateRows.single['above_full'] as int) != 0;
    var created = 0;
    final at = _iso(now);
    if (aboveWarn && !prevWarn) {
      await tx.execute(
        'INSERT INTO quota_alerts(owner_account_id, threshold, used_bytes, '
        'reserved_bytes, quota_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)',
        [ownerAccountId, 'warning_80', used, reserved, quotaBytes, at],
      );
      created++;
    }
    if (aboveFull && !prevFull) {
      await tx.execute(
        'INSERT INTO quota_alerts(owner_account_id, threshold, used_bytes, '
        'reserved_bytes, quota_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?)',
        [ownerAccountId, 'full_100', used, reserved, quotaBytes, at],
      );
      created++;
    }
    await tx.execute(
      'INSERT INTO quota_alert_state(owner_account_id, above_warning, '
      'above_full, updated_at) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(owner_account_id) DO UPDATE SET '
      'above_warning = excluded.above_warning, '
      'above_full = excluded.above_full, updated_at = excluded.updated_at',
      [ownerAccountId, aboveWarn ? 1 : 0, aboveFull ? 1 : 0, at],
    );
    return created;
  }
}
