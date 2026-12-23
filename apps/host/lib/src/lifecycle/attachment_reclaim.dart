/// R3/A4-2 对象生命周期：90 天到期、7 天提醒、导出/下载/生成持有、
/// 引用回收权、真实文件删除、中断恢复与注销衔接。
///
/// 状态机：`active` →（到期）`expired` → `pending_reclaim` →（领取回收权）`deleting`
/// →（文件删除核实）`deleted`；最后有效引用消失且无在途持有的孤立对象进入
/// `pending_reclaim`。新引用绑定与领取回收权互斥：领取在同一 SQLite 写事务内
/// 复查引用与持有，领取后对象不可再绑定。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../references/content_download.dart';
import '../references/content_references.dart';
import '../storage/database.dart';
import 'quota.dart';

String _iso(DateTime value) {
  final u = value.toUtc();
  String p(int v, int w) => v.toString().padLeft(w, '0');
  final micros = u.millisecond * 1000 + u.microsecond;
  return '${p(u.year, 4)}-${p(u.month, 2)}-${p(u.day, 2)}'
      'T${p(u.hour, 2)}:${p(u.minute, 2)}:${p(u.second, 2)}'
      '.${p(micros, 6)}Z';
}

DateTime _parse(String value) => DateTime.parse(value).toUtc();

/// 一次回收运行的可观察结果。
class ReclaimRunReport {
  const ReclaimRunReport({
    this.reminded = 0,
    this.expired = 0,
    this.pending = 0,
    this.claimed = 0,
    this.reclaimed = 0,
    this.reverted = 0,
    this.held = 0,
    this.failed = 0,
  });

  final int reminded;
  final int expired;
  final int pending;
  final int claimed;
  final int reclaimed;
  final int reverted;
  final int held;
  final int failed;

  Map<String, Object?> toJson() => {
    'reminded': reminded,
    'expired': expired,
    'pending': pending,
    'claimed': claimed,
    'reclaimed': reclaimed,
    'reverted': reverted,
    'held': held,
    'failed': failed,
  };
}

/// 一个即将到期或已到期的媒体对象（只含安全元数据）。
class ExpiringMediaItem {
  const ExpiringMediaItem({
    required this.attachmentId,
    required this.kind,
    required this.sizeBytes,
    required this.createdAt,
    required this.expiresAt,
    required this.daysLeft,
    required this.state,
    required this.reminded,
  });

  final String attachmentId;
  final String kind;
  final int sizeBytes;
  final String createdAt;
  final String expiresAt;
  final int daysLeft;

  /// `remind`（进入 7 天提醒窗口）或 `expired`（已到期，读取已停止）。
  final String state;
  final bool reminded;

  Map<String, Object?> toJson() => {
    'attachmentId': attachmentId,
    'kind': kind,
    'sizeBytes': sizeBytes,
    'createdAt': createdAt,
    'expiresAt': expiresAt,
    'daysLeft': daysLeft,
    'state': state,
    'reminded': reminded,
  };
}

/// owner 视角的到期预览。
class ReclaimPreview {
  const ReclaimPreview({
    required this.remindSoon,
    required this.expiring,
    required this.totalHeld,
    required this.items,
  });

  final Map<String, int> remindSoon;
  final Map<String, int> expiring;
  final Map<String, int> totalHeld;
  final List<ExpiringMediaItem> items;
}

class _ObjectState {
  const _ObjectState({
    required this.state,
    required this.owner,
    required this.kind,
    required this.size,
    required this.createdAt,
    required this.expired,
    this.reason,
  });

  final String state;
  final String owner;
  final String kind;
  final int size;
  final DateTime? createdAt;
  final bool expired;
  final String? reason;
}

class _ClaimOutcome {
  const _ClaimOutcome({
    required this.claimed,
    this.reverted = false,
    this.held = false,
    this.owner = '',
    this.kind = '',
    this.size = 0,
    this.reason = '',
    this.token = '',
  });

  final bool claimed;
  final bool reverted;
  final bool held;
  final String owner;
  final String kind;
  final int size;
  final String reason;
  final String token;
}

/// 到期、持有与物理回收服务。
class AttachmentReclaimService
    implements AttachmentLifecycleGate, AttachmentHoldRegistry {
  AttachmentReclaimService({
    required Database database,
    required String mediaDir,
    Clock clock = const SystemClock(),
    this.expiryTtl = const Duration(days: 90),
    this.reminderLead = const Duration(days: 7),
    this.orphanGrace = const Duration(minutes: 15),
    this.claimLease = const Duration(minutes: 5),
    this.exportHoldTtl = const Duration(hours: 1),
    AuditLog? audit,
    UploadQuotaLedger? quota,
    Future<bool> Function(String relPath)? fileDeleter,
  }) : _database = database,
       _mediaDir = mediaDir,
       _clock = clock,
       _audit = audit,
       _quota = quota,
       _fileDeleter = fileDeleter;

  static const String placeholderReason = '媒体已过期清理（可重新上传）';
  static const Set<String> expirableKinds = {'video', 'voice'};

  final Database _database;
  final String _mediaDir;
  final Clock _clock;
  final AuditLog? _audit;
  final UploadQuotaLedger? _quota;
  final Future<bool> Function(String relPath)? _fileDeleter;

  final Duration expiryTtl;
  final Duration reminderLead;

  /// 最后有效引用消失后至少等待此时长再回收（避免刚上传尚未引用就被删）。
  final Duration orphanGrace;
  final Duration claimLease;
  final Duration exportHoldTtl;

  String _newToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(12, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  // --- A1 gate ----------------------------------------------------------------

  @override
  Future<String?> denyReasonInTransaction(
    Tx tx, {
    required String attachmentId,
    required String purpose,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final object = await _objectInTransaction(tx, attachmentId, now);
    if (object.expired) {
      if (purpose == 'export' &&
          await _hasActiveHoldInTransaction(
            tx,
            attachmentId,
            now,
            kind: 'export',
          )) {
        return null;
      }
      return 'expired';
    }
    switch (object.state) {
      case 'active':
      case 'pending_reclaim':
        return null;
      case 'deleting':
        return 'deleting';
      default:
        return 'content_missing';
    }
  }

  @override
  Future<void> assertBindableInTransaction(
    Tx tx, {
    required String attachmentId,
    DateTime? at,
  }) async {
    final now = (at ?? _clock.now()).toUtc();
    final object = await _objectInTransaction(tx, attachmentId, now);
    if (object.state == 'active' || object.state == 'pending_reclaim') return;
    throw AttachmentNotBindable(object.state);
  }

  // --- holds ------------------------------------------------------------------

  @override
  Future<void> acquireHold({
    required String attachmentId,
    required String holderKind,
    required String holderId,
    required Duration ttl,
  }) => _database.transaction(
    (tx) => _upsertHold(
      tx,
      attachmentId: attachmentId,
      holderKind: holderKind,
      holderId: holderId,
      ttl: ttl,
      now: _clock.now().toUtc(),
    ),
  );

  @override
  Future<void> releaseHold({
    required String attachmentId,
    required String holderKind,
    required String holderId,
  }) async {
    await _database.execute(
      'DELETE FROM reclaim_holds '
      'WHERE attachment_id = ? AND holder_kind = ? AND holder_id = ?',
      [attachmentId, holderKind, holderId],
    );
  }

  @override
  Future<void> releaseHoldsForHolder(String holderId) async {
    await _database.execute(
      'DELETE FROM reclaim_holds WHERE holder_id = ?',
      [holderId],
    );
  }

  /// 导出冻结范围：为该账号当前未到期的对象登记导出持有（有界 TTL）。
  /// 到期对象不再获得新持有，因此到期后关闭新导出申请。
  Future<String> beginExportHolds(String ownerAccountId, {DateTime? at}) async {
    final now = (at ?? _clock.now()).toUtc();
    final holderId = 'export:$ownerAccountId:${_newToken()}';
    await _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT id, kind, created_at FROM attachments WHERE owner_account_id = ?',
        [ownerAccountId],
      );
      for (final row in rows) {
        final kind = row['kind']! as String;
        if (expirableKinds.contains(kind)) {
          final createdAt = _parse(row['created_at']! as String);
          if (!createdAt.add(expiryTtl).isAfter(now)) continue;
        }
        await _upsertHold(
          tx,
          attachmentId: row['id']! as String,
          holderKind: 'export',
          holderId: holderId,
          ttl: exportHoldTtl,
          now: now,
        );
      }
    });
    return holderId;
  }

  Future<void> endExportHolds(String holderId) =>
      releaseHoldsForHolder(holderId);

  Future<void> _upsertHold(
    Tx tx, {
    required String attachmentId,
    required String holderKind,
    required String holderId,
    required Duration ttl,
    required DateTime now,
  }) async {
    await tx.execute(
      'INSERT INTO reclaim_holds(hold_id, attachment_id, holder_kind, '
      'holder_id, expires_at, created_at) VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(attachment_id, holder_kind, holder_id) DO UPDATE SET '
      'expires_at = excluded.expires_at, created_at = excluded.created_at',
      [
        '$holderKind:$holderId:$attachmentId',
        attachmentId,
        holderKind,
        holderId,
        _iso(now.add(ttl)),
        _iso(now),
      ],
    );
  }

  Future<bool> _hasActiveHoldInTransaction(
    Tx tx,
    String attachmentId,
    DateTime now, {
    String? kind,
  }) async {
    final rows = kind == null
        ? await tx.query(
            'SELECT 1 AS x FROM reclaim_holds WHERE attachment_id = ? '
            'AND expires_at > ? LIMIT 1',
            [attachmentId, _iso(now)],
          )
        : await tx.query(
            'SELECT 1 AS x FROM reclaim_holds WHERE attachment_id = ? '
            'AND holder_kind = ? AND expires_at > ? LIMIT 1',
            [attachmentId, kind, _iso(now)],
          );
    return rows.isNotEmpty;
  }

  // --- preview ----------------------------------------------------------------

  Future<ReclaimPreview> previewFor(String ownerAccountId, {DateTime? at}) async {
    final now = (at ?? _clock.now()).toUtc();
    final rows = await _database.query(
      "SELECT id, kind, size, created_at FROM attachments "
      "WHERE owner_account_id = ? AND kind IN ('video','voice') "
      'ORDER BY created_at, id',
      [ownerAccountId],
    );
    final lifeRows = await _database.query(
      'SELECT attachment_id, reminded_at FROM attachment_lifecycle '
      'WHERE owner_account_id = ?',
      [ownerAccountId],
    );
    final reminded = <String, bool>{
      for (final row in lifeRows)
        row['attachment_id']! as String: row['reminded_at'] != null,
    };
    final remindSoon = <String, int>{};
    final expiring = <String, int>{};
    final totalHeld = <String, int>{};
    final items = <ExpiringMediaItem>[];
    for (final row in rows) {
      final kind = row['kind']! as String;
      final id = row['id']! as String;
      final createdAt = _parse(row['created_at']! as String);
      final expiresAt = createdAt.add(expiryTtl);
      totalHeld[kind] = (totalHeld[kind] ?? 0) + 1;
      final isReminded = reminded[id] ?? false;
      if (!expiresAt.isAfter(now)) {
        expiring[kind] = (expiring[kind] ?? 0) + 1;
        items.add(
          ExpiringMediaItem(
            attachmentId: id,
            kind: kind,
            sizeBytes: (row['size']! as num).toInt(),
            createdAt: _iso(createdAt),
            expiresAt: _iso(expiresAt),
            daysLeft: expiresAt.difference(now).inDays,
            state: 'expired',
            reminded: isReminded,
          ),
        );
      } else if (!expiresAt.isAfter(now.add(reminderLead))) {
        if (!isReminded) remindSoon[kind] = (remindSoon[kind] ?? 0) + 1;
        items.add(
          ExpiringMediaItem(
            attachmentId: id,
            kind: kind,
            sizeBytes: (row['size']! as num).toInt(),
            createdAt: _iso(createdAt),
            expiresAt: _iso(expiresAt),
            daysLeft: expiresAt.difference(now).inDays,
            state: 'remind',
            reminded: isReminded,
          ),
        );
      }
    }
    return ReclaimPreview(
      remindSoon: remindSoon,
      expiring: expiring,
      totalHeld: totalHeld,
      items: items,
    );
  }

  // --- run --------------------------------------------------------------------

  Future<ReclaimRunReport> run({DateTime? at}) async {
    final now = (at ?? _clock.now()).toUtc();
    var reminded = 0;
    var expired = 0;
    var pending = 0;
    await _database.transaction((tx) async {
      await _ensureRowsInTransaction(tx, now);
      reminded = await _remindInTransaction(tx, now);
      expired = await _expireInTransaction(tx, now);
      pending = await _markPendingInTransaction(tx, now);
      await tx.execute('DELETE FROM reclaim_holds WHERE expires_at <= ?', [
        _iso(now),
      ]);
    });

    var claimed = 0;
    var reclaimed = 0;
    var reverted = 0;
    var held = 0;
    var failed = 0;
    final candidates = await _database.query(
      "SELECT attachment_id FROM attachment_lifecycle "
      "WHERE state IN ('pending_reclaim','deleting') "
      'ORDER BY updated_at, attachment_id LIMIT 50',
    );
    for (final row in candidates) {
      final attachmentId = row['attachment_id']! as String;
      final outcome = await _claim(attachmentId, now);
      if (outcome.reverted) reverted++;
      if (outcome.held) held++;
      if (!outcome.claimed) continue;
      claimed++;
      var deleted = false;
      try {
        deleted = await _deleteFile('${outcome.owner}/$attachmentId');
      } catch (_) {
        deleted = false;
      }
      if (await _finalize(attachmentId, outcome, deleted, now)) {
        reclaimed++;
      } else {
        failed++;
      }
    }
    return ReclaimRunReport(
      reminded: reminded,
      expired: expired,
      pending: pending,
      claimed: claimed,
      reclaimed: reclaimed,
      reverted: reverted,
      held: held,
      failed: failed,
    );
  }

  /// 为每个视频/语音对象补齐生命周期行与到期时间（按对象创建时间计算）。
  Future<void> _ensureRowsInTransaction(Tx tx, DateTime now) async {
    final rows = await tx.query(
      "SELECT id, owner_account_id, kind, created_at FROM attachments "
      "WHERE kind IN ('video','voice')",
    );
    for (final row in rows) {
      final createdAt = _parse(row['created_at']! as String);
      await tx.execute(
        'INSERT INTO attachment_lifecycle(attachment_id, owner_account_id, '
        "kind, state, expires_at, created_at, updated_at) "
        "VALUES (?, ?, ?, 'active', ?, ?, ?) "
        'ON CONFLICT(attachment_id) DO UPDATE SET '
        'owner_account_id = excluded.owner_account_id, '
        'expires_at = excluded.expires_at '
        'WHERE attachment_lifecycle.expires_at IS NULL',
        [
          row['id']! as String,
          row['owner_account_id']! as String,
          row['kind']! as String,
          _iso(createdAt.add(expiryTtl)),
          _iso(now),
          _iso(now),
        ],
      );
    }
  }

  Future<int> _remindInTransaction(Tx tx, DateTime now) async {
    final rows = await tx.query(
      "SELECT attachment_id, kind FROM attachment_lifecycle "
      "WHERE state = 'active' AND reminded_at IS NULL "
      'AND expires_at IS NOT NULL AND expires_at <= ? AND expires_at > ?',
      [_iso(now.add(reminderLead)), _iso(now)],
    );
    for (final row in rows) {
      final id = row['attachment_id']! as String;
      await tx.execute(
        'UPDATE attachment_lifecycle SET reminded_at = ?, updated_at = ? '
        'WHERE attachment_id = ?',
        [_iso(now), _iso(now), id],
      );
      await _audit?.record(
        AuditEntry(
          at: now,
          actorId: 'system',
          action: 'media.cleanup.remind',
          targetKind: 'media',
          targetId: id,
          meta: {'kind': row['kind']},
        ),
      );
    }
    return rows.length;
  }

  Future<int> _expireInTransaction(Tx tx, DateTime now) async {
    final rows = await tx.query(
      "SELECT attachment_id, owner_account_id, kind FROM attachment_lifecycle "
      "WHERE state = 'active' AND expires_at IS NOT NULL AND expires_at <= ?",
      [_iso(now)],
    );
    for (final row in rows) {
      final id = row['attachment_id']! as String;
      final owner = row['owner_account_id']! as String;
      await tx.execute(
        "UPDATE attachment_lifecycle SET state = 'expired', updated_at = ? "
        'WHERE attachment_id = ?',
        [_iso(now), id],
      );
      // 仍可见的消息保留占位；A1 读取闸门同时停止普通读取。
      await tx.execute(
        'INSERT INTO media_placeholders(asset_id, owner_account_id, '
        'message_id, reason) '
        "SELECT ?, ?, source_id, ? FROM content_refs "
        "WHERE attachment_id = ? AND source_kind = 'message' AND state = 'active' "
        'ON CONFLICT(asset_id, owner_account_id, message_id) DO UPDATE SET '
        'reason = excluded.reason',
        [id, owner, placeholderReason, id],
      );
      await _audit?.record(
        AuditEntry(
          at: now,
          actorId: 'system',
          action: 'media.cleanup.expire',
          targetKind: 'media',
          targetId: id,
          meta: {'kind': row['kind']},
        ),
      );
    }
    return rows.length;
  }

  Future<int> _markPendingInTransaction(Tx tx, DateTime now) async {
    var pending = await tx.execute(
      "UPDATE attachment_lifecycle SET state = 'pending_reclaim', "
      "reason = COALESCE(reason, 'expired'), updated_at = ? "
      "WHERE state = 'expired'",
      [_iso(now)],
    );
    // 最后有效引用消失（曾经被引用、现在没有 active 引用）的孤立对象。
    final rows = await tx.query(
      'SELECT a.id, a.owner_account_id, a.kind, a.created_at FROM attachments a '
      'WHERE EXISTS (SELECT 1 FROM content_refs r WHERE r.attachment_id = a.id) '
      'AND NOT EXISTS (SELECT 1 FROM content_refs r '
      "WHERE r.attachment_id = a.id AND r.state = 'active')",
    );
    for (final row in rows) {
      final id = row['id']! as String;
      final createdAt = _parse(row['created_at']! as String);
      if (createdAt.add(orphanGrace).isAfter(now)) continue;
      final life = await tx.query(
        'SELECT state FROM attachment_lifecycle WHERE attachment_id = ?',
        [id],
      );
      if (life.isEmpty) {
        await tx.execute(
          'INSERT INTO attachment_lifecycle(attachment_id, owner_account_id, '
          "kind, state, reason, created_at, updated_at) "
          "VALUES (?, ?, ?, 'pending_reclaim', 'orphan', ?, ?)",
          [
            id,
            row['owner_account_id']! as String,
            row['kind']! as String,
            _iso(now),
            _iso(now),
          ],
        );
        pending++;
      } else if (life.single['state'] == 'active') {
        await tx.execute(
          "UPDATE attachment_lifecycle SET state = 'pending_reclaim', "
          "reason = 'orphan', updated_at = ? WHERE attachment_id = ?",
          [_iso(now), id],
        );
        pending++;
      }
    }
    return pending;
  }

  Future<_ClaimOutcome> _claim(String attachmentId, DateTime now) =>
      _database.transaction((tx) async {
        final object = await _objectInTransaction(tx, attachmentId, now);
        if (object.state == 'deleted' ||
            object.state == 'active' ||
            object.state == 'expired') {
          return const _ClaimOutcome(claimed: false);
        }
        final activeRefs = await tx.query(
          "SELECT COUNT(*) AS c FROM content_refs "
          "WHERE attachment_id = ? AND state = 'active'",
          [attachmentId],
        );
        final hasActiveRefs = (activeRefs.single['c']! as int) > 0;
        if (hasActiveRefs && !object.expired) {
          // 最后引用撤回后又出现新引用：对象恢复可用，不回收。
          if (object.state == 'pending_reclaim') {
            await tx.execute(
              "UPDATE attachment_lifecycle SET state = 'active', reason = NULL, "
              'updated_at = ? WHERE attachment_id = ?',
              [_iso(now), attachmentId],
            );
            return const _ClaimOutcome(claimed: false, reverted: true);
          }
          return const _ClaimOutcome(claimed: false);
        }
        if (await _hasActiveHoldInTransaction(tx, attachmentId, now)) {
          return const _ClaimOutcome(claimed: false, held: true);
        }
        final claimRows = await tx.query(
          'SELECT status, generation, lease_expires_at FROM reclaim_claims '
          'WHERE attachment_id = ?',
          [attachmentId],
        );
        var generation = 1;
        if (claimRows.isNotEmpty) {
          final status = claimRows.single['status']! as String;
          if (status == 'deleted') return const _ClaimOutcome(claimed: false);
          final lease = _parse(claimRows.single['lease_expires_at']! as String);
          if (lease.isAfter(now)) return const _ClaimOutcome(claimed: false);
          generation = (claimRows.single['generation']! as int) + 1;
        }
        final token = _newToken();
        await tx.execute(
          'INSERT INTO reclaim_claims(attachment_id, claim_token, generation, '
          'status, claimed_at, lease_expires_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?) '
          'ON CONFLICT(attachment_id) DO UPDATE SET '
          'claim_token = excluded.claim_token, generation = excluded.generation, '
          'status = excluded.status, claimed_at = excluded.claimed_at, '
          'lease_expires_at = excluded.lease_expires_at, '
          'updated_at = excluded.updated_at',
          [
            attachmentId,
            token,
            generation,
            'deleting',
            _iso(now),
            _iso(now.add(claimLease)),
            _iso(now),
          ],
        );
        await tx.execute(
          "UPDATE attachment_lifecycle SET state = 'deleting', updated_at = ? "
          'WHERE attachment_id = ?',
          [_iso(now), attachmentId],
        );
        return _ClaimOutcome(
          claimed: true,
          owner: object.owner,
          kind: object.kind,
          size: object.size,
          reason: object.reason ?? (object.expired ? 'expired' : 'orphan'),
          token: token,
        );
      });

  Future<bool> _deleteFile(String relPath) async {
    final deleter = _fileDeleter;
    if (deleter != null) return deleter(relPath);
    final file = File('$_mediaDir/$relPath');
    if (!await file.exists()) return true;
    await file.delete();
    return true;
  }

  Future<bool> _finalize(
    String attachmentId,
    _ClaimOutcome claim,
    bool deleted,
    DateTime now,
  ) => _database.transaction((tx) async {
    if (!deleted) return false;
    await tx.execute(
      "UPDATE content_refs SET state = 'deleted', revision = revision + 1, "
      "updated_at = ? WHERE attachment_id = ? AND state IN ('active','pending')",
      [_iso(now), attachmentId],
    );
    await tx.execute(
      'DELETE FROM attachments WHERE id = ? AND owner_account_id = ?',
      [attachmentId, claim.owner],
    );
    await tx.execute(
      "UPDATE attachment_lifecycle SET state = 'deleted', updated_at = ? "
      'WHERE attachment_id = ?',
      [_iso(now), attachmentId],
    );
    await tx.execute(
      "UPDATE reclaim_claims SET status = 'deleted', updated_at = ? "
      'WHERE attachment_id = ?',
      [_iso(now), attachmentId],
    );
    await tx.execute(
      'INSERT INTO reclaim_receipts(attachment_id, owner_account_id, kind, '
      'bytes, reason, claim_token, file_deleted, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, 1, ?) '
      'ON CONFLICT(attachment_id) DO NOTHING',
      [
        attachmentId,
        claim.owner,
        claim.kind,
        claim.size,
        claim.reason,
        claim.token,
        _iso(now),
      ],
    );
    await tx.execute('DELETE FROM reclaim_holds WHERE attachment_id = ?', [
      attachmentId,
    ]);
    await _quota?.onAttachmentDeletedInTransaction(
      tx,
      ownerAccountId: claim.owner,
      at: now,
    );
    await _audit?.record(
      AuditEntry(
        at: now,
        actorId: 'system',
        action: 'media.reclaim.delete',
        targetKind: 'media',
        targetId: attachmentId,
        meta: {
          'kind': claim.kind,
          'bytes': claim.size,
          'reason': claim.reason,
        },
      ),
    );
    return true;
  });

  Future<_ObjectState> _objectInTransaction(
    Tx tx,
    String attachmentId,
    DateTime now,
  ) async {
    final rows = await tx.query(
      'SELECT owner_account_id, kind, size, created_at FROM attachments '
      'WHERE id = ?',
      [attachmentId],
    );
    if (rows.isEmpty) {
      return const _ObjectState(
        state: 'deleted',
        owner: '',
        kind: '',
        size: 0,
        createdAt: null,
        expired: false,
      );
    }
    final kind = rows.single['kind']! as String;
    final createdAt = _parse(rows.single['created_at']! as String);
    final expired =
        expirableKinds.contains(kind) && !createdAt.add(expiryTtl).isAfter(now);
    final life = await tx.query(
      'SELECT state, reason FROM attachment_lifecycle WHERE attachment_id = ?',
      [attachmentId],
    );
    var state = life.isEmpty ? 'active' : life.single['state']! as String;
    if (state == 'active' && expired) state = 'expired';
    return _ObjectState(
      state: state,
      owner: rows.single['owner_account_id']! as String,
      kind: kind,
      size: (rows.single['size']! as num).toInt(),
      createdAt: createdAt,
      expired: expired,
      reason: life.isEmpty ? null : life.single['reason'] as String?,
    );
  }

  /// 某个账号的回收回执（审计/测试/后续 E2 复用）。
  Future<List<Map<String, Object?>>> receiptsFor(String ownerAccountId) =>
      _database.query(
        'SELECT attachment_id, kind, bytes, reason, file_deleted, created_at '
        'FROM reclaim_receipts WHERE owner_account_id = ? ORDER BY id',
        [ownerAccountId],
      );
}
