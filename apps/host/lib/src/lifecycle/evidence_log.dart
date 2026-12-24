/// R3/E2 独立证据日志（FR-64，关键需求）。
///
/// 存于 `<evidenceDir>/evidence.sqlite`（默认 `<backupRoot>/evidence/`，第二块
/// 物理盘），**不在 dataDir 内、不在任何快照 tar 内**。它保存删除水位/墓碑、
/// 离开记录、设备/令牌撤销与成功投递回执的只追加副本，因此"先快照、后删除、
/// 再恢复旧快照"时，删除与投递事实不会随旧快照一起复活。
///
/// 形状：
/// * `evidence_meta(id=1, schema_version, head_seq, base_seq, updated_at)`；
/// * `evidence_entries(seq PK, kind, payload_json, occurred_at)`，seq 连续。
///
/// `head_seq` 是已追加的最大序号；`base_seq` 是仍保留的最小序号（裁剪只从
/// 头部整段进行，永不产生中间空洞）。恢复一个 `evidence_seq = E` 的快照要求：
/// 日志存在、结构有效、`[base_seq..head_seq]` 连续、`head_seq >= E`，且
/// `base_seq <= E + 1`（否则 E 之后的证据已被裁剪，无法证明没有漏删/漏发）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'backup_models.dart';
import 'evidence_outbox.dart';

const String evidenceFileName = 'evidence.sqlite';
const int evidenceSchemaVersion = 1;

/// 恢复门禁/同步对独立证据日志的校验结论。
final class EvidenceVerification {
  const EvidenceVerification({
    required this.present,
    required this.schemaOk,
    required this.contiguous,
    required this.baseSeq,
    required this.headSeq,
    required this.entryCount,
    required this.requiredSeq,
    this.reason,
    this.detail,
  });

  const EvidenceVerification.missing(int requiredSeq, {String? detail})
    : present = false,
      schemaOk = false,
      contiguous = false,
      baseSeq = 0,
      headSeq = 0,
      entryCount = 0,
      requiredSeq = requiredSeq,
      reason = 'evidence_missing',
      detail = detail ?? 'evidence.sqlite not found';

  final bool present;
  final bool schemaOk;
  final bool contiguous;
  final int baseSeq;
  final int headSeq;
  final int entryCount;

  /// 快照声明的 `evidence_seq`（恢复要求覆盖它）。
  final int requiredSeq;

  /// 安全类别码：evidence_missing / evidence_unreadable / evidence_invalid /
  /// evidence_gap / evidence_behind / evidence_pruned；通过时为 null。
  final String? reason;
  final String? detail;

  bool get ok => reason == null;

  /// 恢复该快照时需要的、日志中必须存在的后续证据区间（空表示无需后续证据）。
  int get replayFromSeq => requiredSeq;

  @override
  String toString() =>
      'EvidenceVerification(ok: $ok, base: $baseSeq, head: $headSeq, '
      'required: $requiredSeq, reason: $reason${detail == null ? '' : ', $detail'})';
}

/// 独立证据日志存储（同步写入用读写连接；恢复门禁用只读连接）。
final class EvidenceStore {
  EvidenceStore._(this._db, this.evidenceDir);

  final sqlite3.Database _db;
  final String evidenceDir;

  static const int _busyTimeoutMs = 5000;

  static String filePath(String evidenceDir) =>
      '$evidenceDir${Platform.pathSeparator}$evidenceFileName';

  /// 打开（必要时创建）证据日志并补齐 schema。用于同步器。
  static EvidenceStore open(String evidenceDir, {bool create = true}) {
    final path = filePath(evidenceDir);
    if (!File(path).existsSync()) {
      if (!create) {
        throw StateError('evidence store missing');
      }
      Directory(evidenceDir).createSync(recursive: true);
    }
    final db = sqlite3.sqlite3.open(path);
    try {
      db.execute('PRAGMA busy_timeout=$_busyTimeoutMs');
      // 证据库保持单文件（回滚日志模式），便于只读打开校验与磁盘拷贝。
      db.execute('PRAGMA journal_mode=DELETE');
      db.execute('PRAGMA synchronous=FULL');
      db.execute('''
CREATE TABLE IF NOT EXISTS evidence_meta (
  id INTEGER PRIMARY KEY CHECK(id = 1),
  schema_version INTEGER NOT NULL,
  head_seq INTEGER NOT NULL CHECK(head_seq >= 0),
  base_seq INTEGER NOT NULL CHECK(base_seq >= 1),
  updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS evidence_entries (
  seq INTEGER PRIMARY KEY NOT NULL,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  occurred_at INTEGER NOT NULL
);
''');
      db.execute(
        'INSERT OR IGNORE INTO evidence_meta '
        '(id, schema_version, head_seq, base_seq, updated_at) '
        'VALUES (1, ?, 0, 1, 0)',
        [evidenceSchemaVersion],
      );
      return EvidenceStore._(db, evidenceDir);
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  /// 只读打开已存在的证据日志；不存在返回 null。不创建任何文件。
  static EvidenceStore? tryOpen(String evidenceDir) {
    final path = filePath(evidenceDir);
    if (!File(path).existsSync()) return null;
    final db = sqlite3.sqlite3.open(
      path,
      mode: sqlite3.OpenMode.readOnly,
    );
    try {
      db.execute('PRAGMA busy_timeout=$_busyTimeoutMs');
      return EvidenceStore._(db, evidenceDir);
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  void close() => _db.close();

  /// 当前 head_seq（meta 缺失/非法时抛 [FormatException]）。
  int headSeq() {
    final rows = _db.select(
      'SELECT head_seq FROM evidence_meta WHERE id = 1',
    );
    if (rows.isEmpty) throw const FormatException('evidence_meta missing');
    return (rows.single['head_seq']! as num).toInt();
  }

  int baseSeq() {
    final rows = _db.select(
      'SELECT base_seq FROM evidence_meta WHERE id = 1',
    );
    if (rows.isEmpty) throw const FormatException('evidence_meta missing');
    return (rows.single['base_seq']! as num).toInt();
  }

  /// 校验日志结构/连续性/载荷，并检查是否覆盖 [requiredSeq]。
  ///
  /// 只读；对损坏内容返回失败结论而不是抛出，供恢复门禁转成
  /// `pending_verification`。
  EvidenceVerification verify({required int requiredSeq}) {
    try {
      final integrity = _db.select('PRAGMA integrity_check');
      if (integrity.length != 1 ||
          integrity.single.values.single != 'ok') {
        return EvidenceVerification(
          present: true,
          schemaOk: false,
          contiguous: false,
          baseSeq: 0,
          headSeq: 0,
          entryCount: 0,
          requiredSeq: requiredSeq,
          reason: 'evidence_invalid',
          detail: 'integrity_check failed',
        );
      }
      final metaTables = _db.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN "
        "('evidence_meta','evidence_entries')",
      );
      final names = {for (final row in metaTables) row['name']! as String};
      if (names.length != 2) {
        return EvidenceVerification(
          present: true,
          schemaOk: false,
          contiguous: false,
          baseSeq: 0,
          headSeq: 0,
          entryCount: 0,
          requiredSeq: requiredSeq,
          reason: 'evidence_invalid',
          detail: 'schema tables missing',
        );
      }
      final meta = _db.select(
        'SELECT schema_version, head_seq, base_seq FROM evidence_meta '
        'WHERE id = 1',
      );
      if (meta.isEmpty) {
        return EvidenceVerification(
          present: true,
          schemaOk: false,
          contiguous: false,
          baseSeq: 0,
          headSeq: 0,
          entryCount: 0,
          requiredSeq: requiredSeq,
          reason: 'evidence_invalid',
          detail: 'meta row missing',
        );
      }
      final version = (meta.single['schema_version']! as num).toInt();
      final head = (meta.single['head_seq']! as num).toInt();
      final base = (meta.single['base_seq']! as num).toInt();
      if (version != evidenceSchemaVersion || base < 1 || head < 0) {
        return EvidenceVerification(
          present: true,
          schemaOk: false,
          contiguous: false,
          baseSeq: base,
          headSeq: head,
          entryCount: 0,
          requiredSeq: requiredSeq,
          reason: 'evidence_invalid',
          detail: 'schema_version=$version base=$base head=$head',
        );
      }
      final countRows = _db.select(
        'SELECT COUNT(*) AS c, COALESCE(MIN(seq), 0) AS lo, '
        'COALESCE(MAX(seq), 0) AS hi FROM evidence_entries',
      );
      final count = (countRows.single['c']! as num).toInt();
      final lo = (countRows.single['lo']! as num).toInt();
      final hi = (countRows.single['hi']! as num).toInt();
      final expected = head >= base ? head - base + 1 : 0;
      final contiguous = count == expected && (count == 0 || (lo == base && hi == head));
      if (!contiguous) {
        final String detail;
        if (count == 0 && head >= base) {
          detail = 'entries missing: expected $base..$head';
        } else if (count < expected) {
          detail = 'entries $count of expected $expected (base=$base head=$head)';
        } else if (lo != base || hi != head) {
          detail = 'range $lo..$hi outside meta $base..$head';
        } else {
          detail = 'entries not contiguous (count=$count base=$base head=$head)';
        }
        return EvidenceVerification(
          present: true,
          schemaOk: true,
          contiguous: false,
          baseSeq: base,
          headSeq: head,
          entryCount: count,
          requiredSeq: requiredSeq,
          reason: 'evidence_gap',
          detail: detail,
        );
      }
      // 载荷校验：逐条确认 kind 已知且必需字段齐全。
      final rows = _db.select(
        'SELECT seq, kind, payload_json FROM evidence_entries ORDER BY seq',
      );
      for (final row in rows) {
        final seq = (row['seq']! as num).toInt();
        final problem = validateEvidenceEvent(
          row['kind']! as String,
          row['payload_json']! as String,
        );
        if (problem != null) {
          return EvidenceVerification(
            present: true,
            schemaOk: false,
            contiguous: true,
            baseSeq: base,
            headSeq: head,
            entryCount: count,
            requiredSeq: requiredSeq,
            reason: 'evidence_invalid',
            detail: 'seq=$seq ${problem.reason}',
          );
        }
      }
      if (head < requiredSeq) {
        return EvidenceVerification(
          present: true,
          schemaOk: true,
          contiguous: true,
          baseSeq: base,
          headSeq: head,
          entryCount: count,
          requiredSeq: requiredSeq,
          reason: 'evidence_behind',
          detail: 'head_seq=$head required=$requiredSeq behind=${requiredSeq - head}',
        );
      }
      if (base > requiredSeq + 1) {
        return EvidenceVerification(
          present: true,
          schemaOk: true,
          contiguous: true,
          baseSeq: base,
          headSeq: head,
          entryCount: count,
          requiredSeq: requiredSeq,
          reason: 'evidence_pruned',
          detail:
              'base_seq=$base required=$requiredSeq '
              'missing=${base - requiredSeq - 1}',
        );
      }
      return EvidenceVerification(
        present: true,
        schemaOk: true,
        contiguous: true,
        baseSeq: base,
        headSeq: head,
        entryCount: count,
        requiredSeq: requiredSeq,
      );
    } catch (error) {
      return EvidenceVerification(
        present: true,
        schemaOk: false,
        contiguous: false,
        baseSeq: 0,
        headSeq: 0,
        entryCount: 0,
        requiredSeq: requiredSeq,
        reason: 'evidence_unreadable',
        detail: error.runtimeType.toString(),
      );
    }
  }

  /// 读取 `seq > afterSeq` 的证据事件（升序）。
  List<EvidenceEvent> readEvents({int afterSeq = 0}) {
    final rows = _db.select(
      'SELECT seq, kind, payload_json, occurred_at FROM evidence_entries '
      'WHERE seq > ? ORDER BY seq',
      [afterSeq],
    );
    return [
      for (final row in rows)
        EvidenceEvent(
          seq: (row['seq']! as num).toInt(),
          kind: row['kind']! as String,
          payloadJson: row['payload_json']! as String,
          occurredAt: (row['occurred_at']! as num).toInt(),
        ),
    ];
  }

  /// 读取 [fromSeq, toSeq] 闭区间内的证据事件（升序）。
  List<EvidenceEvent> readRange(int fromSeq, int toSeq) {
    if (toSeq < fromSeq) return const [];
    final rows = _db.select(
      'SELECT seq, kind, payload_json, occurred_at FROM evidence_entries '
      'WHERE seq >= ? AND seq <= ? ORDER BY seq',
      [fromSeq, toSeq],
    );
    return [
      for (final row in rows)
        EvidenceEvent(
          seq: (row['seq']! as num).toInt(),
          kind: row['kind']! as String,
          payloadJson: row['payload_json']! as String,
          occurredAt: (row['occurred_at']! as num).toInt(),
        ),
    ];
  }

  /// 追加已校验的 outbox 行；返回追加数量。
  ///
  /// 要求从当前 `head_seq + 1` 开始连续；已有同 seq 且内容一致视为幂等跳过，
  /// 内容不一致则抛 [EvidenceConflictException]（绝不覆盖）。
  int append(List<EvidenceEvent> events) {
    if (events.isEmpty) return 0;
    final head = headSeq();
    final base = baseSeq();
    var expected = head + 1;
    final toAppend = <EvidenceEvent>[];
    for (final event in events) {
      if (event.seq <= head) {
        if (event.seq < base) continue; // 已裁剪；同一日志不可能再出现
        final existing = _db.select(
          'SELECT kind, payload_json FROM evidence_entries WHERE seq = ?',
          [event.seq],
        );
        if (existing.isEmpty) {
          throw EvidenceConflictException(
            'seq=${event.seq} exists in meta history but not in entries',
          );
        }
        final row = existing.single;
        if (row['kind'] != event.kind || row['payload_json'] != event.payloadJson) {
          throw EvidenceConflictException('seq=${event.seq} differs from log');
        }
        continue;
      }
      if (event.seq != expected) {
        throw EvidenceConflictException(
          'non-contiguous append: expected $expected got ${event.seq}',
        );
      }
      toAppend.add(event);
      expected++;
    }
    if (toAppend.isEmpty) return 0;
    _db.execute('BEGIN IMMEDIATE');
    try {
      for (final event in toAppend) {
        _db.execute(
          'INSERT INTO evidence_entries(seq, kind, payload_json, occurred_at) '
          'VALUES (?, ?, ?, ?)',
          [event.seq, event.kind, event.payloadJson, event.occurredAt],
        );
      }
      final newHead = toAppend.last.seq;
      _db.execute(
        'UPDATE evidence_meta SET head_seq = ?, updated_at = ? WHERE id = 1',
        [newHead, DateTime.now().toUtc().millisecondsSinceEpoch],
      );
      _db.execute('COMMIT');
      return toAppend.length;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 裁剪证据条目（与 `BackupEvidencePrunePort.pruneBefore` 语义一致）：
  /// * `seq >= 0`：`seq` 是仍存活快照的最小 `evidence_seq` → 只移除
  ///   `entry.seq <= seq`（`seq` 之后的条目仍可能被某个存活快照重放所需）；
  /// * `seq < 0`：没有任何存活快照 → 移除全部条目。
  ///
  /// 只从头部整段裁剪（`base_seq` 记录仍保留的最小 seq），永不制造中间空洞。
  /// 返回移除的条目数。幂等；`base_seq` 只前进不回退。
  int pruneBefore(int seq) {
    final head = headSeq();
    final base = baseSeq();
    final int upper;
    if (seq < 0) {
      upper = head + 1;
    } else {
      final raw = seq + 1;
      upper = raw > head + 1 ? head + 1 : raw;
    }
    if (upper <= base) return 0;
    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute(
        'DELETE FROM evidence_entries WHERE seq >= ? AND seq < ?',
        [base, upper],
      );
      final removed = _db.updatedRows;
      _db.execute(
        'UPDATE evidence_meta SET base_seq = ?, updated_at = ? WHERE id = 1',
        [upper, DateTime.now().toUtc().millisecondsSinceEpoch],
      );
      _db.execute('COMMIT');
      return removed;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }
}

/// 追加时发现同 seq 不同内容（活库被回退/分叉）——fail-closed，绝不覆盖。
class EvidenceConflictException implements Exception {
  const EvidenceConflictException(this.reason);
  final String reason;

  @override
  String toString() => 'EvidenceConflictException($reason)';
}

/// 一次同步的结果。
final class EvidenceSyncResult {
  const EvidenceSyncResult({
    required this.ok,
    required this.syncedSeq,
    required this.maxSeq,
    required this.appended,
    this.reason,
  });

  final bool ok;
  final int syncedSeq;
  final int maxSeq;

  /// 本次追加到独立日志的条目数。
  final int appended;
  final String? reason;

  BackupEvidenceSyncStatus toStatus() => BackupEvidenceSyncStatus(
    ok: ok,
    syncedSeq: syncedSeq,
    maxSeq: maxSeq,
    reason: reason,
  );

  @override
  String toString() =>
      'EvidenceSyncResult(ok: $ok, synced: $syncedSeq, max: $maxSeq, '
      'appended: $appended${reason == null ? '' : ', reason: $reason'})';
}

/// 把活库 outbox 搬到独立证据日志，并推进活库检查点。
final class EvidenceSyncer {
  EvidenceSyncer({
    required this.liveDatabasePath,
    required this.evidenceDir,
    this.pageSize = 500,
  });

  final String liveDatabasePath;
  final String evidenceDir;
  final int pageSize;

  /// 同步一次；幂等：已同步的行不会重复追加，崩溃后重跑安全。
  Future<EvidenceSyncResult> sync() async {
    final outbox = EvidenceOutbox.open(liveDatabasePath);
    if (outbox == null) {
      return const EvidenceSyncResult(
        ok: false,
        syncedSeq: 0,
        maxSeq: 0,
        appended: 0,
        reason: 'live_outbox_unavailable',
      );
    }
    EvidenceStore? store;
    try {
      outbox.ensureCheckpointRow();
      final maxSeq = outbox.maxSeq();
      final checkpoint = outbox.syncedSeq() ?? 0;
      if (checkpoint > maxSeq) {
        return EvidenceSyncResult(
          ok: false,
          syncedSeq: checkpoint,
          maxSeq: maxSeq,
          appended: 0,
          reason: 'checkpoint_ahead_of_outbox',
        );
      }
      store = EvidenceStore.open(evidenceDir);
      final before = store.verify(requiredSeq: 0);
      if (!before.ok) {
        return EvidenceSyncResult(
          ok: false,
          syncedSeq: checkpoint,
          maxSeq: maxSeq,
          appended: 0,
          reason: before.reason ?? 'evidence_invalid',
        );
      }
      var appended = 0;
      var cursor = checkpoint;
      while (cursor < maxSeq) {
        final page = outbox.readAfter(cursor, limit: pageSize);
        if (page.isEmpty) break;
        appended += store.append(page);
        cursor = page.last.seq;
      }
      final head = store.headSeq();
      // 活库 outbox 的全部行都已被日志覆盖后，检查点才能对齐 maxSeq。
      final synced = head >= maxSeq ? maxSeq : head;
      if (synced > checkpoint) outbox.writeCheckpoint(synced);
      return EvidenceSyncResult(
        ok: synced == maxSeq,
        syncedSeq: synced,
        maxSeq: maxSeq,
        appended: appended,
        reason: synced == maxSeq ? null : 'evidence_not_synced',
      );
    } on EvidenceConflictException {
      return EvidenceSyncResult(
        ok: false,
        syncedSeq: outbox.syncedSeq() ?? 0,
        maxSeq: outbox.maxSeq(),
        appended: 0,
        reason: 'evidence_conflict',
      );
    } finally {
      store?.close();
      outbox.close();
    }
  }

  /// 带超时的同步（快照步骤 0 的网关使用）。
  Future<EvidenceSyncResult> syncWithin(Duration timeout) async {
    try {
      return await sync().timeout(timeout);
    } on TimeoutException {
      final outbox = EvidenceOutbox.open(liveDatabasePath);
      var synced = 0;
      var maxSeq = 0;
      if (outbox != null) {
        try {
          synced = outbox.syncedSeq() ?? 0;
          maxSeq = outbox.maxSeq();
        } finally {
          outbox.close();
        }
      }
      return EvidenceSyncResult(
        ok: false,
        syncedSeq: synced,
        maxSeq: maxSeq,
        appended: 0,
        reason: 'evidence_sync_timeout',
      );
    }
  }
}

/// `BackupEvidenceSyncPort` 实现：快照步骤 0 的同步网关。
final class EvidenceSyncService implements BackupEvidenceSyncPort {
  EvidenceSyncService({
    required String liveDatabasePath,
    required String evidenceDir,
  }) : _syncer = EvidenceSyncer(
         liveDatabasePath: liveDatabasePath,
         evidenceDir: evidenceDir,
       );

  final EvidenceSyncer _syncer;

  @override
  Future<BackupEvidenceSyncStatus> sync({Duration timeout = const Duration(seconds: 5)}) async {
    final result = await _syncer.syncWithin(timeout);
    return result.toStatus();
  }
}

/// `BackupEvidencePrunePort` 实现：轮转后的证据裁剪。
///
/// `pruneBefore(minSurvivingEvidenceSeq)` 只移除 `seq <= minSurviving` 的条目
/// （仍存活快照所需的后继证据保留）；`pruneBefore(-1)` 表示无存活快照、全部
/// 移除。返回移除条目数。
final class EvidencePruneService implements BackupEvidencePrunePort {
  EvidencePruneService({required this.evidenceDir});

  final String evidenceDir;

  @override
  Future<int> pruneBefore(int seq) async {
    final store = EvidenceStore.tryOpen(evidenceDir);
    if (store == null) return 0;
    try {
      return store.pruneBefore(seq);
    } finally {
      store.close();
    }
  }
}

/// 门禁辅助：只读检查 `<evidenceDir>` 是否覆盖 [requiredSeq]；不创建文件。
EvidenceVerification verifyEvidenceForRestore({
  required String evidenceDir,
  required int requiredSeq,
}) {
  if (!File(EvidenceStore.filePath(evidenceDir)).existsSync()) {
    return EvidenceVerification.missing(requiredSeq);
  }
  EvidenceStore? store;
  try {
    store = EvidenceStore.tryOpen(evidenceDir);
    if (store == null) return EvidenceVerification.missing(requiredSeq);
    return store.verify(requiredSeq: requiredSeq);
  } catch (error) {
    return EvidenceVerification(
      present: true,
      schemaOk: false,
      contiguous: false,
      baseSeq: 0,
      headSeq: 0,
      entryCount: 0,
      requiredSeq: requiredSeq,
      reason: 'evidence_unreadable',
      detail: error.runtimeType.toString(),
    );
  } finally {
    store?.close();
  }
}

/// 只读读取 `seq > afterSeq` 的证据事件；日志不可用时抛 [StateError]。
List<EvidenceEvent> readEvidenceEvents({
  required String evidenceDir,
  required int afterSeq,
}) {
  final store = EvidenceStore.tryOpen(evidenceDir);
  if (store == null) {
    throw StateError('evidence store missing');
  }
  try {
    return store.readEvents(afterSeq: afterSeq);
  } finally {
    store.close();
  }
}

/// 解析证据存根路径的调试摘要（不含 payload）。
Map<String, Object?> evidenceStoreSummary(String evidenceDir) {
  final verification = verifyEvidenceForRestore(
    evidenceDir: evidenceDir,
    requiredSeq: 0,
  );
  return {
    'present': verification.present,
    'ok': verification.ok,
    'reason': verification.reason,
    'baseSeq': verification.baseSeq,
    'headSeq': verification.headSeq,
    'entryCount': verification.entryCount,
  };
}

/// JSON 编码辅助（测试/诊断）。
String encodeEvidencePayload(Map<String, Object?> payload) => jsonEncode(payload);
