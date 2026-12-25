/// Independent owner delete watermarks (migration 636).
///
/// A deletion records two things in the **same transaction** as the row removal:
/// a monotonic watermark for its (owner, scope, kind) and a tombstone with the
/// exact item id. Neither depends on any derived table still existing, so a
/// restore/rebuild/import can always be checked against them before it becomes
/// readable again.
///
/// The read helpers are read-only; the write helpers require an open [Tx] so a
/// caller cannot accidentally advance a watermark outside the deletion.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

import 'database.dart';

enum DeleteWatermarkKind { message, memory, owner }

final class DeleteWatermarkReplayReport {
  const DeleteWatermarkReplayReport({
    required this.watermarks,
    required this.tombstones,
    required this.removedRows,
  });

  final int watermarks;
  final int tombstones;
  final int removedRows;

  @override
  String toString() =>
      'DeleteWatermarkReplayReport(watermarks: $watermarks, '
      'tombstones: $tombstones, removedRows: $removedRows)';
}

final class DeleteWatermarkStore {
  DeleteWatermarkStore({required Database database, Clock? clock})
    : _database = database,
      _clock = clock ?? const SystemClock();

  final Database _database;
  final Clock _clock;

  /// Reduced migration sets (used by several domain tests and reduced hosts)
  /// may not carry the watermark tables; callers degrade to the old behaviour
  /// instead of failing every deletion. The default full plan has them.
  static Future<bool> _tableExistsTx(Tx tx, String name) async {
    final rows = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [name],
    );
    return rows.isNotEmpty;
  }

  Future<bool> _tableExists(String name) async {
    final rows = await _database.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [name],
    );
    return rows.isNotEmpty;
  }

  /// Reads the monotonic watermark for one scope; 0 when nothing was deleted.
  Future<int> watermark({
    required String ownerId,
    required String scopeKey,
    required DeleteWatermarkKind kind,
  }) async {
    if (!await _tableExists('owner_delete_watermarks')) return 0;
    final rows = await _database.query(
      'SELECT sequence FROM owner_delete_watermarks '
      'WHERE owner_id=? AND scope_key=? AND kind=?',
      [ownerId, scopeKey, kind.name],
    );
    if (rows.isEmpty) return 0;
    return rows.single['sequence']! as int;
  }

  /// Convenience wrapper for a standalone deletion transaction.
  Future<void> recordDeletion({
    required String ownerId,
    required String scopeKey,
    required DeleteWatermarkKind kind,
    required String itemId,
    required int sequence,
  }) => _database.transaction(
    (tx) => recordDeletionInTx(
      tx,
      ownerId: ownerId,
      scopeKey: scopeKey,
      kind: kind,
      itemId: itemId,
      sequence: sequence,
    ),
  );

  /// Advances a watermark without recording a tombstone (e.g. an owner-level
  /// "whole account purged" marker). MAX-merged, so it can never move back.
  Future<void> advanceInTx(
    Tx tx, {
    required String ownerId,
    required String scopeKey,
    required DeleteWatermarkKind kind,
    required int sequence,
  }) async {
    if (!await _tableExistsTx(tx, 'owner_delete_watermarks')) return;
    final now = _clock.now().toUtc().millisecondsSinceEpoch;
    await tx.execute(
      '''INSERT INTO owner_delete_watermarks
           (owner_id, scope_key, kind, sequence, updated_at)
         VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
           sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
           updated_at = excluded.updated_at''',
      [ownerId, scopeKey, kind.name, sequence, now],
    );
  }

  /// Records one deletion inside the caller's transaction.
  Future<void> recordDeletionInTx(
    Tx tx, {
    required String ownerId,
    required String scopeKey,
    required DeleteWatermarkKind kind,
    required String itemId,
    required int sequence,
  }) => recordDeletionsInTx(
    tx,
    ownerId: ownerId,
    scopeKey: scopeKey,
    kind: kind,
    items: {itemId: sequence},
  );

  /// Records a whole batch (e.g. departure purge) in one transaction.
  Future<void> recordDeletionsInTx(
    Tx tx, {
    required String ownerId,
    required String scopeKey,
    required DeleteWatermarkKind kind,
    required Map<String, int> items,
  }) async {
    if (items.isEmpty) return;
    if (!await _tableExistsTx(tx, 'owner_delete_watermarks')) return;
    final highest = items.values.reduce(math.max);
    final now = _clock.now().toUtc().millisecondsSinceEpoch;
    // MAX merge: a lower sequence never lowers the stored watermark; the
    // migration triggers are the second line of defence.
    await tx.execute(
      '''INSERT INTO owner_delete_watermarks
           (owner_id, scope_key, kind, sequence, updated_at)
         VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
           sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
           updated_at = excluded.updated_at''',
      [ownerId, scopeKey, kind.name, highest, now],
    );
    for (final entry in items.entries) {
      await tx.execute(
        '''INSERT OR IGNORE INTO owner_delete_tombstones
             (owner_id, kind, item_id, scope_key, deleted_at)
           VALUES (?, ?, ?, ?, ?)''',
        [ownerId, kind.name, entry.key, scopeKey, now],
      );
    }
  }

  Future<Set<String>> tombstonedIds({
    required String ownerId,
    required DeleteWatermarkKind kind,
    Iterable<String>? itemIds,
  }) async {
    if (!await _tableExists('owner_delete_tombstones')) {
      return const <String>{};
    }
    final ids = itemIds?.toSet();
    if (ids != null && ids.isEmpty) return const <String>{};
    final rows = await _database.query(
      'SELECT item_id FROM owner_delete_tombstones '
      'WHERE owner_id=? AND kind=?',
      [ownerId, kind.name],
    );
    final deleted = {for (final row in rows) row['item_id']! as String};
    if (ids == null) return deleted;
    return deleted.intersection(ids);
  }

  Future<bool> isTombstoned({
    required String ownerId,
    required DeleteWatermarkKind kind,
    required String itemId,
  }) async {
    if (!await _tableExists('owner_delete_tombstones')) return false;
    final rows = await _database.query(
      'SELECT 1 FROM owner_delete_tombstones '
      'WHERE owner_id=? AND kind=? AND item_id=? LIMIT 1',
      [ownerId, kind.name, itemId],
    );
    return rows.isNotEmpty;
  }
}

/// Applies the live [live] database's watermarks/tombstones to a [restored]
/// snapshot **before** it is published.
///
/// 1. watermark rows are merged with `MAX(sequence)` (never lowered);
/// 2. tombstone rows are copied;
/// 3. tombstoned source rows and their derived rows are removed from [restored],
///    together with any message row at or below a conversation watermark.
///
/// Returns what was applied so the caller can fail closed if the live side had
/// no watermark tables at all (older hosts) — see `replayAbsent`.
Future<DeleteWatermarkReplayReport> replayDeleteWatermarks({
  required Database live,
  required Database restored,
}) async {
  final tables = await live.query(
    "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
    "('owner_delete_watermarks','owner_delete_tombstones',"
    "'message_seq_deletions')",
  );
  final names = {for (final row in tables) row['name']! as String};
  if (!names.contains('owner_delete_watermarks')) {
    return const DeleteWatermarkReplayReport(
      watermarks: 0,
      tombstones: 0,
      removedRows: 0,
    );
  }
  final watermarkRows = await live.query(
    'SELECT owner_id, scope_key, kind, sequence FROM owner_delete_watermarks',
  );
  final tombstoneRows = names.contains('owner_delete_tombstones')
      ? await live.query(
          'SELECT owner_id, kind, item_id, scope_key FROM owner_delete_tombstones',
        )
      : const <Map<String, Object?>>[];
  // P1-01：删除标记与删除本身在同一事务写入。恢复更早的快照时，按 id 删除
  // 的消息必须同时恢复"这些序号是合法删除"的证据，否则会话会重新出现无法
  // 解释的缺口（差集与导出都会判损坏）。
  final seqDeletionRows = names.contains('message_seq_deletions')
      ? await live.query(
          'SELECT conversation_id, seq, deleted_at FROM message_seq_deletions',
        )
      : const <Map<String, Object?>>[];
  final now = const SystemClock().now().toUtc().millisecondsSinceEpoch;
  var removed = 0;
  await restored.transaction((tx) async {
    final restoredTables = await tx.query(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final existing = <String>{
      for (final row in restoredTables) row['name']! as String,
    };
    final canWriteWatermarks =
        existing.contains('owner_delete_watermarks') &&
        existing.contains('owner_delete_tombstones');
    if (canWriteWatermarks) {
      for (final row in watermarkRows) {
        await tx.execute(
          '''INSERT INTO owner_delete_watermarks
               (owner_id, scope_key, kind, sequence, updated_at)
             VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
               sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
               updated_at = excluded.updated_at''',
          [
            row['owner_id'],
            row['scope_key'],
            row['kind'],
            row['sequence'],
            now,
          ],
        );
      }
      for (final row in tombstoneRows) {
        await tx.execute(
          '''INSERT OR IGNORE INTO owner_delete_tombstones
               (owner_id, kind, item_id, scope_key, deleted_at)
             VALUES (?, ?, ?, ?, ?)''',
          [row['owner_id'], row['kind'], row['item_id'], row['scope_key'], now],
        );
      }
    }
    if (existing.contains('message_seq_deletions')) {
      for (final row in seqDeletionRows) {
        await tx.execute(
          '''INSERT OR IGNORE INTO message_seq_deletions
               (conversation_id, seq, deleted_at)
             VALUES (?, ?, ?)''',
          [row['conversation_id'], row['seq'], row['deleted_at'] ?? now],
        );
      }
    }
    Future<void> deleteFrom(
      String table,
      String where,
      List<Object?> args,
    ) async {
      if (!existing.contains(table)) return;
      final before = await tx.query('SELECT COUNT(*) AS c FROM $table');
      final countBefore = (before.single['c']! as int);
      await tx.execute('DELETE FROM $table WHERE $where', args);
      final after = await tx.query('SELECT COUNT(*) AS c FROM $table');
      removed += countBefore - (after.single['c']! as int);
    }

    // Snapshot-wide safety net: tombstoned ids are removed together with their
    // derived rows. Precise ids (not a blanket seq range) so unrelated older
    // rows in the backup are never dropped.
    for (final row in tombstoneRows) {
      final kind = row['kind'] as String;
      final id = row['item_id'] as String;
      if (kind == DeleteWatermarkKind.message.name) {
        await deleteFrom('messages', 'message_id = ?', [id]);
        if (existing.contains('conversation_summaries') &&
            existing.contains('conversation_summary_sources')) {
          await tx.execute(
            'DELETE FROM conversation_summaries WHERE id IN '
            '(SELECT summary_id FROM conversation_summary_sources '
            'WHERE source_message_id = ?)',
            [id],
          );
        }
        for (final (table, column) in _messageDerived) {
          await deleteFrom(table, '$column = ?', [id]);
        }
      } else if (kind == DeleteWatermarkKind.memory.name) {
        await deleteFrom('encrypted_memory', 'id = ?', [id]);
        for (final (table, column) in _memoryDerived) {
          await deleteFrom(table, '$column = ?', [id]);
        }
        // PR-3A：长期记忆实体、来源、整理版本与检索日志同样先套墓碑。
        await _purgeOrganismMemoryInTx(tx, existing, id, deleteFrom);
      }
    }
  });
  return DeleteWatermarkReplayReport(
    watermarks: watermarkRows.length,
    tombstones: tombstoneRows.length,
    removedRows: removed,
  );
}

/// PR-3A：旧备份恢复时，按记忆 id 墓碑或来源墓碑清理长期记忆实体、来源、
/// 检索日志与整理版本；旧备份里的派生内容不得因恢复而复活。
Future<void> _purgeOrganismMemoryInTx(
  Tx tx,
  Set<String> existing,
  String tombstoneId,
  Future<void> Function(String table, String where, List<Object?> args)
  deleteFrom,
) async {
  if (!existing.contains('organism_memories')) return;
  final memoryIds = <String>{};
  final sourceKeys = <String>{};
  if (tombstoneId.startsWith('source:')) {
    final rest = tombstoneId.substring('source:'.length);
    final separator = rest.indexOf(':');
    if (separator > 0) {
      final domain = rest.substring(0, separator);
      final stableId = rest.substring(separator + 1);
      sourceKeys.add('$domain:$stableId');
      final rows = await tx.query(
        'SELECT DISTINCT memory_id FROM organism_memory_sources '
        'WHERE source_domain=? AND stable_source_id=?',
        [domain, stableId],
      );
      for (final row in rows) {
        final id = row['memory_id'];
        if (id is String) memoryIds.add(id);
      }
    }
  } else {
    memoryIds.add(tombstoneId);
  }
  for (final memoryId in memoryIds) {
    // 先删来源（外键引用记忆），再删记忆本身；检索日志与整理版本最后清理。
    await deleteFrom('organism_memory_sources', 'memory_id = ?', [memoryId]);
    await deleteFrom('organism_memories', 'id = ?', [memoryId]);
  }
  if (existing.contains('organism_memory_retrieval_log')) {
    final rows = await tx.query(
      'SELECT id, injected_ids FROM organism_memory_retrieval_log',
    );
    for (final row in rows) {
      final raw = row['injected_ids'] as String? ?? '[]';
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        decoded = null;
      }
      final ids = decoded is List
          ? decoded.whereType<String>().toSet()
          : const <String>{};
      if (ids.any(memoryIds.contains)) {
        await tx.execute(
          'DELETE FROM organism_memory_retrieval_log WHERE id=?',
          [row['id']],
        );
      }
    }
  }
  if (existing.contains('organism_memory_consolidations')) {
    final rows = await tx.query(
      'SELECT id, claims_json, sources_json FROM organism_memory_consolidations',
    );
    for (final row in rows) {
      final claims = row['claims_json'] as String? ?? '';
      final sources = row['sources_json'] as String? ?? '';
      final hitMemory = memoryIds.any(
        (id) => claims.contains('"$id"') || sources.contains('"$id"'),
      );
      final hitSource = sourceKeys.any(sources.contains);
      if (hitMemory || hitSource) {
        await tx.execute(
          'DELETE FROM organism_memory_consolidations WHERE id=?',
          [row['id']],
        );
      }
    }
  }
}

/// Read-only tombstone lookup for callers that already hold a [Tx].
Future<Set<String>> deleteWatermarkTombstonedIdsInTx(
  Tx tx, {
  required String ownerId,
  required DeleteWatermarkKind kind,
}) async {
  if (!await DeleteWatermarkStore._tableExistsTx(
    tx,
    'owner_delete_tombstones',
  )) {
    return const <String>{};
  }
  final rows = await tx.query(
    'SELECT item_id FROM owner_delete_tombstones WHERE owner_id=? AND kind=?',
    [ownerId, kind.name],
  );
  return {for (final row in rows) row['item_id']! as String};
}

const _messageDerived = <(String, String)>[
  ('message_search_tokens', 'message_id'),
  ('message_edits', 'message_id'),
  ('message_pins', 'message_id'),
  ('conversation_summary_sources', 'source_message_id'),
  ('memory_embeddings', 'source_id'),
  ('owner_ai_image_sources', 'source_message_id'),
  ('owner_ai_direct_sources', 'source_message_id'),
];

const _memoryDerived = <(String, String)>[
  ('memory_embeddings', 'source_id'),
  ('memory_source_messages', 'memory_id'),
  ('owner_memory_embeddings', 'memory_id'),
];
