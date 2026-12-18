/// R3/M2：旧库缺号盘点与删除补标（legacy seq-gap inventory + backfill）。
///
/// 背景（P1-01）：1308 之前的离场清理会物理删除离开者在**被保留会话**里的
/// 消息但不重编号，留下真实 `seq` 空洞；当时还没有 `message_seq_deletions`，
/// 所以升级到 1308+ 的旧库里这些空洞没有任何删除记录。差集同步
/// （`messages_module._sync`）与账号导出（`ChatHistoryExportSource`）共用的
/// 缺口判定会把它们当成存储损坏，整段历史 fail-closed。
///
/// 旧库里**可证明**的证据（636 起与删除同事务写入，不依赖任何派生表）：
/// * `owner_delete_tombstones`：`kind='message'`、`scope_key=会话`，每个被删
///   消息 id 一行；行数就是该会话里该账号被删消息的数量。
/// * `owner_delete_watermarks`：同 scope/kind，`sequence` 是该账号在该会话被
///   删消息的最大 seq。
/// * `message_heads`：会话已分配的最大 seq（只增不减，序号不复用）。
///
/// 证明规则（conservation，守恒判定）：设某会话 head 为 H，缺失序号集合
/// M = [1..H] 减去现存 `messages.seq`，scoped 墓碑数为 T。每个被删消息的
/// seq 必定落在 M 里（行已删、序号不复用），且不同墓碑对应不同 seq，所以
/// 被删 seq 集合是 M 的子集且大小为 T。**当且仅当 T == |M| 时 M 恰好就是
/// 全部被删 seq 的集合**，每个空洞都能证明是离场删除，可以安全补标。
/// 此外还要求：没有任何墓碑 id 仍存在于 `messages`（否则证据自相矛盾）、
/// 每个墓碑属主都有对应水位、水位值落在 M 内且各属主不同、没有指向现存
/// 消息或越界序号的陈旧删除标记。任一条件不满足都**不补标**，会话记为
/// `unresolved`，同步/导出继续 fail-closed。
///
/// 已经有序号标记的空洞不需要守恒判定：标记本身就是删除证据（1308+ 的离场
/// 删除在同事务写入标记），因此混合新旧空洞的会话在 T == |M| 时也能整体
/// 补标。`T < |M|`（例如 636 之前的离场、或旧版本 AI 处置删除没有留下墓碑）
/// 无法证明的部分绝不补标，只记录盘点结果与样本序号。
///
/// 工程约定：沿用 B1 `StorageUpgrader` 的有界批次、游标、验证与回滚生命周期。
/// 批次来源是 `message_heads`（每会话一行，单主键），每批在一个事务里完成
/// 补标与盘点落库，游标与计数同事务推进，崩溃后从已提交游标继续；重复运行
/// 幂等（INSERT OR IGNORE + 盘点 upsert）。验证重算全量会话：所有"按证明应
/// 全部有标记"的会话必须真的全部有标记，且没有陈旧/矛盾标记、盘点行与重算
/// 一致，才允许 cutover。`unresolved` 会话**不阻止** cutover——它们本来就要
/// 保持 fail-closed，盘点行就是显式结论。读路径始终只信显式删除标记，不读
/// 升级状态；回滚只回退读版本/写者开关，保留已证明的删除标记与盘点数据，
/// 不会复活任何消息，也不会把未证明的空洞标成已删除。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../audit/audit_log.dart';
import '../storage/database.dart';
import '../storage/storage_upgrader.dart';

final class _GapInspection {
  const _GapInspection({
    required this.conversationId,
    required this.headSeq,
    required this.gapCount,
    required this.gaps,
    required this.unmarked,
    required this.evidenceTombstones,
    required this.evidenceOwners,
    required this.canBackfill,
    required this.deletedAtMillis,
    this.corrupt = false,
    this.unresolvedReason,
  });

  final String conversationId;
  final int headSeq;

  /// `head - 现存消息数`；损坏时也只是计数估计，不用于补标。
  final int gapCount;
  final List<int> gaps;
  final List<int> unmarked;
  final int evidenceTombstones;
  final int evidenceOwners;

  /// 守恒证明通过：可以安全补标 [unmarked]。
  final bool canBackfill;

  /// 证据里的删除时刻（墓碑最大 deleted_at），毫秒。
  final int deletedAtMillis;
  final bool corrupt;
  final String? unresolvedReason;
}

/// 旧缺号盘点/补标服务。所有写操作都在 B1 的批次事务内完成。
final class LegacySeqGapBackfill {
  LegacySeqGapBackfill({
    required Database database,
    StorageUpgrader? upgrader,
    Clock clock = const SystemClock(),
    this.batchSize = 64,
  }) : _database = database,
       _clock = clock,
       _upgrader = upgrader ?? StorageUpgrader(database, clock: clock) {
    if (batchSize < 1 || batchSize > 1000) {
      throw ArgumentError.value(batchSize, 'batchSize', 'Must be 1..1000');
    }
  }

  static const String upgradeName = 'message_seq_deletions.legacy_gaps';
  static const String inventoryTable = 'message_seq_gap_inventory';
  static const int _sampleLimit = 32;

  final Database _database;
  final StorageUpgrader _upgrader;
  final Clock _clock;
  final int batchSize;

  UpgradeDefinition get definition => UpgradeDefinition(
    name: upgradeName,
    sourceTable: 'message_heads',
    keyColumn: 'conversation_id',
    fromVersion: 1,
    toVersion: 2,
    batchSize: batchSize,
    apply: _applyBatch,
    verify: _verify,
  );

  Future<UpgradeState> register() => _upgrader.register(definition);

  Future<UpgradeState> run({int? maxBatches}) =>
      _upgrader.run(definition, maxBatches: maxBatches);

  Future<UpgradeState> verify() => _upgrader.verify(definition);

  Future<UpgradeState> cutover() => _upgrader.cutover(definition);

  Future<UpgradeState> rollback() => _upgrader.rollback(upgradeName);

  Future<UpgradeState?> state() async {
    try {
      return await _upgrader.state(upgradeName);
    } on UpgradeException {
      return null;
    }
  }

  /// 盘点汇总：只含计数与状态，不含正文。未注册时 `upgrade` 为 null。
  Future<Map<String, Object?>> reconcile() async {
    final rows = await _database.query(
      'SELECT status, COUNT(*) AS conversations, '
      'COALESCE(SUM(gap_count),0) AS gaps, '
      'COALESCE(SUM(marked_count),0) AS marked, '
      'COALESCE(SUM(unexplained_count),0) AS unexplained, '
      'COALESCE(SUM(backfilled_count),0) AS backfilled '
      'FROM $inventoryTable GROUP BY status ORDER BY status',
    );
    final unresolved = await _database.query(
      'SELECT conversation_id, reason, gap_count, unexplained_count '
      "FROM $inventoryTable WHERE status = 'unresolved' "
      'ORDER BY conversation_id LIMIT 100',
    );
    final current = await state();
    return {
      'inventory': {
        for (final row in rows)
          row['status']! as String: {
            'conversations': row['conversations'],
            'gaps': row['gaps'],
            'marked': row['marked'],
            'unexplained': row['unexplained'],
            'backfilled': row['backfilled'],
          },
      },
      'unresolved': [
        for (final row in unresolved)
          {
            'conversationId': row['conversation_id'],
            'reason': row['reason'],
            'gapCount': row['gap_count'],
            'unexplainedCount': row['unexplained_count'],
          },
      ],
      'upgrade': current == null
          ? null
          : {
              'status': current.status.name,
              'readVersion': current.readVersion,
              'writeVersion': current.writeVersion,
              'processed': current.processed,
              'batchCount': current.batchCount,
              'errorCount': current.errorCount,
              'lastErrorCode': current.lastErrorCode,
              'verificationDigest': current.verificationDigest,
            },
    };
  }

  /// 有界盘点/补标 → 验证 → cutover。证据不足时只落盘点，不补标、不阻断
  /// 宿主启动；未通过验证时不 cutover。
  Future<Map<String, Object?>> runAndCutover({int? maxBatches}) async {
    await register();
    final ran = await run(maxBatches: maxBatches);
    if (ran.status != UpgradeStatus.backfilled &&
        ran.status != UpgradeStatus.verified) {
      return {
        'verified': false,
        'cutover': false,
        'status': ran.status.name,
        'reconciliation': await reconcile(),
      };
    }
    final verified = await verify();
    final passed =
        verified.status == UpgradeStatus.verified &&
        (verified.evidence?.passed ?? false);
    UpgradeState? cut;
    if (passed) cut = await cutover();
    final state = cut ?? verified;
    return {
      'verified': passed,
      'cutover': cut?.complete ?? state.complete,
      'status': state.status.name,
      'evidence': state.evidence?.toJson(),
      'reconciliation': await reconcile(),
    };
  }

  /// 显式修复/重盘点路径：把升级状态重置为 `pending`、清空盘点表，然后按
  /// 同一守恒规则全量重跑。用于恢复旧备份之后（盘点行可能滞后）、运维修复
  /// 证据之后，或需要重新核对全部会话时。仍然只补标可证明的空洞；不会复活
  /// 消息，也不会把未证明的空洞标成已删除。回滚后的升级状态只有经此显式
  /// 操作才会重新进入盘点，日常启动不会自动调用。
  Future<Map<String, Object?>> repair({int? maxBatches}) async {
    final now = _clock.now().toUtc().toIso8601String();
    await _database.transaction((tx) async {
      final registered = await tx.query(
        'SELECT 1 FROM storage_upgrades WHERE name = ?',
        [upgradeName],
      );
      if (registered.isEmpty) return;
      await tx.execute(
        'UPDATE storage_upgrades SET status = ?, cursor = NULL, processed = 0, '
        'batch_count = 0, error_count = 0, read_version = previous_read_version, '
        'writer_enabled = 0, last_error_code = NULL, evidence_json = NULL, '
        'verification_digest = NULL, revision = revision + 1, updated_at = ? '
        'WHERE name = ?',
        ['pending', now, upgradeName],
      );
      await tx.execute('DELETE FROM $inventoryTable');
    });
    return runAndCutover(maxBatches: maxBatches);
  }

  // ---------------------------------------------------------------------------
  // Batch apply
  // ---------------------------------------------------------------------------

  Future<void> _applyBatch(Tx tx, List<Map<String, Object?>> rows) async {
    for (final row in rows) {
      final conversationId = row['conversation_id']! as String;
      final headSeq = row['seq']! as int;
      final inspection = await _inspect(tx, conversationId, headSeq);
      await _applyInspection(tx, inspection);
    }
  }

  Future<void> _applyInspection(Tx tx, _GapInspection inspection) async {
    final conversationId = inspection.conversationId;
    var backfilled = 0;
    var unmarkedAfter = inspection.unmarked;
    late final String status;
    late final String reason;
    if (inspection.corrupt) {
      status = 'unresolved';
      reason = inspection.unresolvedReason ?? 'head_mismatch';
    } else if (inspection.gaps.isEmpty) {
      status = 'clean';
      reason = 'clean';
    } else if (unmarkedAfter.isEmpty) {
      status = 'proven';
      reason = 'already_marked';
    } else if (inspection.canBackfill) {
      for (final seq in unmarkedAfter) {
        backfilled += await tx.execute(
          'INSERT OR IGNORE INTO message_seq_deletions'
          '(conversation_id, seq, deleted_at) VALUES (?, ?, ?)',
          [conversationId, seq, inspection.deletedAtMillis],
        );
      }
      unmarkedAfter = const <int>[];
      status = 'proven';
      reason = 'conservation';
    } else {
      status = 'unresolved';
      reason = inspection.unresolvedReason ?? 'count_mismatch';
    }
    final markedCount = inspection.gaps.length - unmarkedAfter.length;
    final unexplained = inspection.corrupt
        ? inspection.gapCount
        : unmarkedAfter.length;
    await tx.execute(
      '''INSERT INTO $inventoryTable
         (conversation_id, head_seq, gap_count, marked_count, unexplained_count,
          backfilled_count, evidence_tombstones, evidence_owners, status, reason,
          sample_gap_seqs, sample_unexplained_seqs, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(conversation_id) DO UPDATE SET
           head_seq = excluded.head_seq,
           gap_count = excluded.gap_count,
           marked_count = excluded.marked_count,
           unexplained_count = excluded.unexplained_count,
           backfilled_count = excluded.backfilled_count,
           evidence_tombstones = excluded.evidence_tombstones,
           evidence_owners = excluded.evidence_owners,
           status = excluded.status,
           reason = excluded.reason,
           sample_gap_seqs = excluded.sample_gap_seqs,
           sample_unexplained_seqs = excluded.sample_unexplained_seqs,
           updated_at = excluded.updated_at''',
      [
        conversationId,
        inspection.headSeq,
        inspection.gapCount,
        inspection.corrupt ? 0 : markedCount,
        unexplained,
        backfilled,
        inspection.evidenceTombstones,
        inspection.evidenceOwners,
        status,
        reason,
        inspection.gaps.isEmpty ? null : jsonEncode(inspection.gaps.take(_sampleLimit).toList()),
        unmarkedAfter.isEmpty
            ? null
            : jsonEncode(unmarkedAfter.take(_sampleLimit).toList()),
        _clock.now().toUtc().toIso8601String(),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Inspection / proof
  // ---------------------------------------------------------------------------

  Future<bool> _tableExists(Tx tx, String name) async {
    final rows = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [name],
    );
    return rows.isNotEmpty;
  }

  Future<_GapInspection> _inspect(
    Tx tx,
    String conversationId,
    int headSeq,
  ) async {
    final stats = await tx.query(
      'SELECT COUNT(*) AS c, COALESCE(MAX(seq), 0) AS hi '
      'FROM messages WHERE conversation_id = ?',
      [conversationId],
    );
    final presentCount = stats.single['c']! as int;
    final highest = stats.single['hi']! as int;
    if (headSeq < 0 || highest > headSeq || presentCount > headSeq) {
      // 序号头与现存行矛盾：按损坏处理，绝不据此补标。
      return _GapInspection(
        conversationId: conversationId,
        headSeq: headSeq < 0 ? 0 : headSeq,
        gapCount: headSeq > presentCount ? headSeq - presentCount : 0,
        gaps: const <int>[],
        unmarked: const <int>[],
        evidenceTombstones: 0,
        evidenceOwners: 0,
        canBackfill: false,
        deletedAtMillis: 0,
        corrupt: true,
        unresolvedReason: 'head_mismatch',
      );
    }
    final gapCount = headSeq - presentCount;
    if (gapCount == 0) {
      return _GapInspection(
        conversationId: conversationId,
        headSeq: headSeq,
        gapCount: 0,
        gaps: const <int>[],
        unmarked: const <int>[],
        evidenceTombstones: 0,
        evidenceOwners: 0,
        canBackfill: false,
        deletedAtMillis: 0,
      );
    }
    final presentRows = await tx.query(
      'SELECT seq FROM messages WHERE conversation_id = ? ORDER BY seq',
      [conversationId],
    );
    final present = <int>{for (final row in presentRows) row['seq']! as int};
    final gaps = <int>[];
    var next = 1;
    for (final seq in present) {
      for (; next < seq; next++) {
        gaps.add(next);
      }
      next = seq + 1;
    }
    for (; next <= headSeq; next++) {
      gaps.add(next);
    }
    if (gaps.length != gapCount) {
      return _GapInspection(
        conversationId: conversationId,
        headSeq: headSeq,
        gapCount: gapCount < 0 ? 0 : gapCount,
        gaps: const <int>[],
        unmarked: const <int>[],
        evidenceTombstones: 0,
        evidenceOwners: 0,
        canBackfill: false,
        deletedAtMillis: 0,
        corrupt: true,
        unresolvedReason: 'head_mismatch',
      );
    }
    final hasMarkers = await _tableExists(tx, 'message_seq_deletions');
    final markers = <int>{};
    if (hasMarkers) {
      final markerRows = await tx.query(
        'SELECT seq FROM message_seq_deletions WHERE conversation_id = ?',
        [conversationId],
      );
      markers.addAll([for (final row in markerRows) row['seq']! as int]);
    }
    final badMarkers = markers.where(
      (seq) => seq < 1 || seq > headSeq || present.contains(seq),
    );
    final unmarked = <int>[for (final seq in gaps) if (!markers.contains(seq)) seq];
    _GapInspection unresolved(String reason) => _GapInspection(
      conversationId: conversationId,
      headSeq: headSeq,
      gapCount: gapCount,
      gaps: gaps,
      unmarked: unmarked,
      evidenceTombstones: 0,
      evidenceOwners: 0,
      canBackfill: false,
      deletedAtMillis: 0,
      unresolvedReason: reason,
    );
    if (unmarked.isEmpty) {
      // 所有空洞都有显式删除标记：标记本身就是证据，无需守恒判定。
      return _GapInspection(
        conversationId: conversationId,
        headSeq: headSeq,
        gapCount: gapCount,
        gaps: gaps,
        unmarked: unmarked,
        evidenceTombstones: 0,
        evidenceOwners: 0,
        canBackfill: false,
        deletedAtMillis: 0,
      );
    }
    if (!hasMarkers) return unresolved('no_markers_table');
    if (badMarkers.isNotEmpty) return unresolved('stale_marker');
    if (!await _tableExists(tx, 'owner_delete_tombstones')) {
      return unresolved('no_evidence');
    }
    final tombstones = await tx.query(
      "SELECT owner_id, item_id, deleted_at FROM owner_delete_tombstones "
      "WHERE kind = 'message' AND scope_key = ?",
      [conversationId],
    );
    final owners = <String>{for (final row in tombstones) row['owner_id']! as String};
    _GapInspection withEvidence(String reason) => _GapInspection(
      conversationId: conversationId,
      headSeq: headSeq,
      gapCount: gapCount,
      gaps: gaps,
      unmarked: unmarked,
      evidenceTombstones: tombstones.length,
      evidenceOwners: owners.length,
      canBackfill: false,
      deletedAtMillis: 0,
      unresolvedReason: reason,
    );
    final surviving = await tx.query(
      'SELECT t.item_id FROM owner_delete_tombstones t '
      'JOIN messages m ON m.message_id = t.item_id '
      "WHERE t.kind = 'message' AND t.scope_key = ? LIMIT 1",
      [conversationId],
    );
    if (surviving.isNotEmpty) return withEvidence('surviving_tombstone');
    if (tombstones.length != gapCount) return withEvidence('count_mismatch');
    final watermarkRows = await _tableExists(tx, 'owner_delete_watermarks')
        ? await tx.query(
            "SELECT owner_id, sequence FROM owner_delete_watermarks "
            "WHERE kind = 'message' AND scope_key = ?",
            [conversationId],
          )
        : const <Map<String, Object?>>[];
    final watermarks = <String, int>{
      for (final row in watermarkRows)
        row['owner_id']! as String: row['sequence']! as int,
    };
    if (!owners.every(watermarks.containsKey)) {
      return withEvidence('watermark_missing');
    }
    if (watermarks.length != owners.length) {
      return withEvidence('watermark_mismatch');
    }
    for (final owner in owners) {
      final watermark = watermarks[owner]!;
      if (watermark < 1 || watermark > headSeq || !gaps.contains(watermark)) {
        return withEvidence('watermark_mismatch');
      }
    }
    if (watermarks.values.toSet().length != owners.length) {
      // 同一会话里两个不同账号被删消息的最大 seq 不可能相同（seq 唯一）。
      return withEvidence('watermark_mismatch');
    }
    var deletedAt = 0;
    for (final row in tombstones) {
      final at = row['deleted_at']! as int;
      if (at > deletedAt) deletedAt = at;
    }
    return _GapInspection(
      conversationId: conversationId,
      headSeq: headSeq,
      gapCount: gapCount,
      gaps: gaps,
      unmarked: unmarked,
      evidenceTombstones: tombstones.length,
      evidenceOwners: owners.length,
      canBackfill: true,
      deletedAtMillis: deletedAt,
    );
  }

  // ---------------------------------------------------------------------------
  // Verification (recompute everything; read-only)
  // ---------------------------------------------------------------------------

  Future<BackfillEvidence> _verify(Tx tx, UpgradeState state) async {
    final inventoryRows = await tx.query(
      'SELECT conversation_id, head_seq, gap_count, marked_count, '
      'unexplained_count, backfilled_count, status, reason '
      'FROM $inventoryTable ORDER BY conversation_id LIMIT 100000',
    );
    final inventoryById = {
      for (final row in inventoryRows) row['conversation_id']! as String: row,
    };
    var expectedFullyMarked = 0;
    var actualFullyMarked = 0;
    var missingMarkers = 0;
    var mismatches = 0;
    final heads = await tx.query(
      'SELECT conversation_id, seq FROM message_heads ORDER BY conversation_id',
    );
    for (final head in heads) {
      final conversationId = head['conversation_id']! as String;
      final inspection = await _inspect(tx, conversationId, head['seq']! as int);
      final row = inventoryById[conversationId];
      if (inspection.corrupt) {
        if (row == null ||
            row['status'] != 'unresolved' ||
            row['reason'] != inspection.unresolvedReason) {
          mismatches++;
        }
        continue;
      }
      if (inspection.gaps.isEmpty) {
        if (row != null && row['status'] != 'clean') mismatches++;
        continue;
      }
      final expected = inspection.unmarked.isEmpty || inspection.canBackfill;
      final actual = inspection.unmarked.isEmpty;
      if (expected) expectedFullyMarked++;
      if (actual) actualFullyMarked++;
      if (expected && !actual) missingMarkers++;
      final expectedStatus = actual ? 'proven' : 'unresolved';
      if (row == null) {
        // 盘点之后才新建的会话没有盘点行；只有它所有空洞都已被现行删除流程
        // 标记时才可接受（它不可能有旧库空洞）。
        if (!actual) mismatches++;
        continue;
      }
      if (row['status'] != expectedStatus ||
          row['gap_count'] != inspection.gapCount ||
          row['unexplained_count'] != inspection.unmarked.length) {
        mismatches++;
      }
    }
    // 陈旧/矛盾删除标记：指向现存消息，或超出该会话序号头。全局集合查询，
    // 干净会话也会被覆盖。
    final presentMarkers = await tx.query(
      'SELECT COUNT(*) AS c FROM message_seq_deletions d '
      'JOIN messages m ON m.conversation_id = d.conversation_id AND m.seq = d.seq',
    );
    final outOfRange = await tx.query(
      'SELECT COUNT(*) AS c FROM message_seq_deletions d '
      'JOIN message_heads h ON h.conversation_id = d.conversation_id '
      'WHERE d.seq > h.seq OR d.seq < 1',
    );
    final badMarkers =
        (presentMarkers.single['c']! as int) + (outOfRange.single['c']! as int);
    final plan = await tx.query(
      'EXPLAIN QUERY PLAN SELECT seq FROM message_seq_deletions '
      'WHERE conversation_id = ? AND seq >= ? AND seq <= ?',
      ['verification', 1, 1000],
    );
    final sample = [
      for (final row in inventoryRows.take(200))
        {
          'conversationId': row['conversation_id'],
          'status': row['status'],
          'reason': row['reason'],
          'gapCount': row['gap_count'],
          'markedCount': row['marked_count'],
          'unexplainedCount': row['unexplained_count'],
        },
    ];
    return BackfillEvidence(
      effectiveRows: actualFullyMarked,
      observedRows: expectedFullyMarked,
      orphanCount: missingMarkers + badMarkers + mismatches,
      referencesOk: mismatches == 0,
      queryPlan: [for (final row in plan) '${row['detail']}'],
      sampleDigest: sha256.convert(utf8.encode(jsonEncode(sample))).toString(),
    );
  }
}

/// 默认宿主启动模块：迁移完成后对旧库做一次有界缺号盘点/补标。
///
/// 与 A1 的 `ReferenceUpgradeModule` 同一约定：失败不阻断宿主启动；读路径
/// 始终只信显式删除标记，未证明的缺号继续 fail-closed。盘点结果落
/// `message_seq_gap_inventory`，有实际补标或验证失败时追加一条无正文审计。
final class MessageSeqGapUpgradeModule extends HostModule {
  MessageSeqGapUpgradeModule({
    required this.backfill,
    this.autoRun = true,
    this.clock = const SystemClock(),
  });

  final LegacySeqGapBackfill backfill;
  final bool autoRun;
  final Clock clock;

  AuditLog? _audit;

  @override
  String get name => 'message_seq_gap_upgrade';

  @override
  List<String> get dependsOn => const ['storage', 'messages', 'social'];

  @override
  Future<void> configure(HostServices services) async {
    _audit = services.maybeGet<AuditLog>();
  }

  @override
  Future<void> start() async {
    if (!autoRun) return;
    try {
      final before = await backfill.state();
      final report = await backfill.runAndCutover();
      final after = await backfill.state();
      final reconciliation = report['reconciliation']! as Map<String, Object?>;
      final inventory = reconciliation['inventory']! as Map<String, Object?>;
      var backfilled = 0;
      var unresolved = 0;
      for (final entry in inventory.values) {
        final row = entry! as Map<String, Object?>;
        backfilled += row['backfilled']! as int;
        unresolved += row['unexplained']! as int;
      }
      final cutover = report['cutover'] == true;
      // 只有本次启动真的推进了升级状态（首次登记/补标/验证/切换）才写审计：
      // 之后每次重启都是无操作，不重复记审计。
      final changed =
          before == null ||
          after == null ||
          before.status != after.status ||
          before.processed != after.processed ||
          before.batchCount != after.batchCount ||
          before.verificationDigest != after.verificationDigest;
      if (changed && (backfilled > 0 || unresolved > 0 || !cutover)) {
        await _audit?.record(
          AuditEntry(
            at: clock.now().toUtc(),
            actorId: 'host',
            action: 'message.seq_gap.backfill',
            targetKind: 'storage_upgrade',
            targetId: LegacySeqGapBackfill.upgradeName,
            meta: {
              'backfilled': backfilled,
              'unexplainedGaps': unresolved,
              'verified': report['verified'] == true,
              'cutover': cutover,
            },
          ),
        );
      }
    } catch (_) {
      // fail closed without blocking startup：未证明的缺号仍然显式失败，
      // 盘点表保留已提交批次，可在下次启动或运维对账时续跑。
    }
  }
}
