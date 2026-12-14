/// 636: replay the live deletion watermarks onto a restored snapshot **before**
/// it is published, so a backup can never resurrect content that was deleted
/// after the backup was taken.
///
/// Fail-closed: when the live database has no watermark tables (older host) or
/// the restored snapshot cannot carry them, the restore is refused instead of
/// silently publishing resurrected rows.
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

import 'migration_errors.dart';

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
    if (!_hasTable(live, 'owner_delete_watermarks')) {
      throw const MigrationException.usage(
        'delete_watermark_live_table_missing',
        '当前宿主缺少独立删除水位表（迁移 636），无法证明已删除内容不会复活；拒绝恢复',
      );
    }
    if (!_hasTable(restored, 'owner_delete_watermarks') ||
        !_hasTable(restored, 'owner_delete_tombstones')) {
      throw const MigrationException.probe(
        'delete_watermark_restored_table_missing',
        '恢复包内的数据库缺少删除水位表，无法重放删除水位；拒绝发布',
      );
    }
    final watermarkRows = live.select(
      'SELECT owner_id, scope_key, kind, sequence FROM owner_delete_watermarks',
    );
    final tombstoneRows = _hasTable(live, 'owner_delete_tombstones')
        ? live.select(
            'SELECT owner_id, kind, item_id, scope_key FROM '
            'owner_delete_tombstones',
          )
        : const <sqlite3.Row>[];
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    var removed = 0;
    restored.execute('BEGIN IMMEDIATE');
    try {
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
