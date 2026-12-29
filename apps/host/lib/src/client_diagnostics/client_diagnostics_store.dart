import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/migrations.dart';
import '../storage/sqlite_database.dart';

/// Short-lived operational metadata stays out of host.sqlite, its long-lived
/// backups, and user data migration packages. Only canonical events are stored.
final class ClientDiagnosticsStore {
  ClientDiagnosticsStore(this.path);

  static const retention = Duration(days: 14);
  static const maxRowsPerOwner = 4096;
  final String path;
  SqliteDatabase? _db;

  static const _schema = Migration(1, 'isolated client diagnostics', '''
CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE client_diagnostics (
  owner_id TEXT NOT NULL,
  received_ms INTEGER NOT NULL,
  event TEXT NOT NULL,
  UNIQUE (owner_id, event)
);
CREATE INDEX client_diagnostics_expiry ON client_diagnostics(received_ms);
CREATE INDEX client_diagnostics_owner ON client_diagnostics(owner_id, received_ms);
''');

  Future<void> open() async {
    if (_db != null) return;
    final db = await SqliteDatabase.open(path, migrations: const [_schema]);
    try {
      // Bound the separate database even with many accounts. No WAL archival.
      await db.query('PRAGMA journal_mode = DELETE');
      await db.query('PRAGMA secure_delete = ON');
      await db.query('PRAGMA max_page_count = 16384');
      _db = db;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> close() async {
    final db = _db;
    _db = null;
    await db?.close();
  }

  static const _purge = 'DELETE FROM client_diagnostics WHERE received_ms <= ?';

  Future<void> purge(int nowMs) async {
    await _db!.execute(_purge, [nowMs - retention.inMilliseconds]);
  }

  Future<void> append(
    String accountId,
    int nowMs,
    List<ClientDiagnosticEvent> events,
  ) async {
    // Scope is derived from the authenticated principal, never the wire body.
    // Avoid keeping a second copy of account or device identifiers on disk.
    final owner = sha256.convert(utf8.encode(accountId)).toString();
    await _db!.transaction((tx) async {
      await tx.execute(_purge, [nowMs - retention.inMilliseconds]);
      for (final event in events) {
        await tx.execute(
          'INSERT INTO client_diagnostics(owner_id, received_ms, event) '
          'VALUES (?, ?, ?) ON CONFLICT(owner_id, event) DO NOTHING',
          [owner, nowMs, jsonEncode(event.toUploadJson())],
        );
      }
      await tx.execute(
        'DELETE FROM client_diagnostics WHERE rowid IN ('
        'SELECT rowid FROM client_diagnostics WHERE owner_id = ? '
        'ORDER BY received_ms DESC, rowid DESC LIMIT -1 OFFSET ?)',
        [owner, maxRowsPerOwner],
      );
    });
  }
}
