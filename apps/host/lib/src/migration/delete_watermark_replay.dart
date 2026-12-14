/// 636: replay the live deletion watermarks onto a restored snapshot **before**
/// it is published, so a backup can never resurrect content that was deleted
/// after the backup was taken.
///
/// A live host without the watermark tables simply has no watermarks to replay
/// (equivalent to a fresh install) and must never block a legal drill/import;
/// fail-closed is reserved for unreadable/unverifiable data, which sqlite
/// throws on below.
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

final class DeleteWatermarkReplayResult {
  const DeleteWatermarkReplayResult({
    required this.watermarks,
    required this.tombstones,
    required this.removedRows,
  });

  final int watermarks;
  final int tombstones;
  final int removedRows;
}

const _messageDerived = <(String, String)>[
  ('message_search_tokens', 'message_id'),
  ('message_edits', 'message_id'),
  ('message_pins', 'message_id'),
  ('message_reactions', 'message_id'),
  ('conversation_summary_sources', 'source_message_id'),
  ('memory_embeddings', 'source_id'),
  ('owner_ai_image_sources', 'source_message_id'),
  ('owner_ai_direct_sources', 'source_message_id'),
];

const _memoryDerived = <(String, String)>[
  ('memory_embeddings', 'source_id'),
  ('memory_source_messages', 'memory_id'),
];

bool _hasTable(sqlite3.Database db, String name) =>
    db
        .select(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [name],
        )
        .isNotEmpty;

Future<DeleteWatermarkReplayResult> replayLiveDeleteWatermarks({
  required String liveDatabasePath,
  required String restoredDatabasePath,
}) async {
  if (!File(liveDatabasePath).existsSync()) {
    // Fresh install: there is no live deletion history to protect against.
    return const DeleteWatermarkReplayResult(
      watermarks: 0,
      tombstones: 0,
      removedRows: 0,
    );
  }
  final live = sqlite3.sqlite3.open(
    liveDatabasePath,
    mode: sqlite3.OpenMode.readOnly,
  );
  final restored = sqlite3.sqlite3.open(restoredDatabasePath);
  try {
    // A live host without the watermark tables simply has no watermarks to
    // replay (equivalent to a fresh install) — that must never block a legal
    // drill/import. Fail-closed is reserved for *unreadable/unverifiable* data,
    // which sqlite throws on below.
    if (!_hasTable(live, 'owner_delete_watermarks') ||
        !_hasTable(live, 'owner_delete_tombstones')) {
      return const DeleteWatermarkReplayResult(
        watermarks: 0,
        tombstones: 0,
        removedRows: 0,
      );
    }
    // A restored snapshot without the watermark tables still gets the deletions
    // applied; only the watermark bookkeeping is skipped (the host recreates the
    // schema through migration 636 on startup).
    final canWriteWatermarks =
        _hasTable(restored, 'owner_delete_watermarks') &&
        _hasTable(restored, 'owner_delete_tombstones');
    final watermarkRows = live.select(
      'SELECT owner_id, scope_key, kind, sequence FROM owner_delete_watermarks',
    );
    final tombstoneRows = _hasTable(live, 'owner_delete_tombstones')
        ? live.select(
            'SELECT owner_id, kind, item_id, scope_key FROM '
            'owner_delete_tombstones',
          )
        : const <sqlite3.Row>[];
    // P1-01：按 id 删除的消息还要带上"这些序号是合法删除"的证据，否则恢复后
    // 的会话会重新出现无法解释的序号缺口（差集与导出都会判损坏）。
    final seqDeletionRows = _hasTable(live, 'message_seq_deletions')
        ? live.select(
            'SELECT conversation_id, seq, deleted_at FROM message_seq_deletions',
          )
        : const <sqlite3.Row>[];
    final canWriteSeqDeletions = _hasTable(restored, 'message_seq_deletions');
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    var removed = 0;
    restored.execute('BEGIN IMMEDIATE');
    try {
      if (canWriteWatermarks) {
        for (final row in watermarkRows) {
          restored.execute(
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
          restored.execute(
            '''INSERT OR IGNORE INTO owner_delete_tombstones
                 (owner_id, kind, item_id, scope_key, deleted_at)
               VALUES (?, ?, ?, ?, ?)''',
            [
              row['owner_id'],
              row['kind'],
              row['item_id'],
              row['scope_key'],
              now,
            ],
          );
        }
      }
      if (canWriteSeqDeletions) {
        for (final row in seqDeletionRows) {
          restored.execute(
            '''INSERT OR IGNORE INTO message_seq_deletions
                 (conversation_id, seq, deleted_at)
               VALUES (?, ?, ?)''',
            [row['conversation_id'], row['seq'], row['deleted_at'] ?? now],
          );
        }
      }
      void deleteFrom(String table, String column, Object? value) {
        if (!_hasTable(restored, table)) return;
        restored.execute(
          'DELETE FROM "$table" WHERE "$column" = ?',
          [value],
        );
        removed +=
            restored.select('SELECT changes() AS c').first['c']! as int;
      }

      for (final row in tombstoneRows) {
        final kind = row['kind'] as String;
        final id = row['item_id'] as String;
        if (kind == 'message') {
          deleteFrom('messages', 'message_id', id);
          if (_hasTable(restored, 'conversation_summaries') &&
              _hasTable(restored, 'conversation_summary_sources')) {
            restored.execute(
              'DELETE FROM conversation_summaries WHERE id IN '
              '(SELECT summary_id FROM conversation_summary_sources '
              'WHERE source_message_id = ?)',
              [id],
            );
          }
          for (final (table, column) in _messageDerived) {
            deleteFrom(table, column, id);
          }
        } else if (kind == 'memory') {
          deleteFrom('encrypted_memory', 'id', id);
          for (final (table, column) in _memoryDerived) {
            deleteFrom(table, column, id);
          }
        }
      }
      restored.execute('COMMIT');
    } catch (_) {
      restored.execute('ROLLBACK');
      rethrow;
    }
    return DeleteWatermarkReplayResult(
      watermarks: watermarkRows.length,
      tombstones: tombstoneRows.length,
      removedRows: removed,
    );
  } finally {
    live.close();
    restored.close();
  }
}
