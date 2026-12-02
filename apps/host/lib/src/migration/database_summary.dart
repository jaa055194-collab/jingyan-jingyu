/// Read-only inspection helpers for a host SQLite database.
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'migration_errors.dart';

/// Summary captured into the package header and printed by export/verify.
final class DatabaseSummary {
  const DatabaseSummary({
    required this.integrityCheck,
    required this.userVersion,
    required this.schemaVersion,
    required this.migrationCount,
    required this.tableCounts,
  });

  static const int countPreviewLimit = 12;

  final String integrityCheck;
  final int userVersion;
  final int schemaVersion;
  final int migrationCount;
  final Map<String, int> tableCounts;

  /// Curated counts used by operator summaries and probe assertions.
  Map<String, int> get keyCounts => {
    'account': tableCounts['account'] ?? 0,
    'device': tableCounts['device'] ?? 0,
    'messages': tableCounts['messages'] ?? 0,
    'attachments': tableCounts['attachments'] ?? 0,
    'key_store': tableCounts['key_store'] ?? 0,
  };
}

/// Opens a host database with an immutable read-only URI.
///
/// `immutable=1` guarantees SQLite will not create WAL/SHM sidecars and cannot
/// silently mutate the restored snapshot during verification.
final class HostDatabaseReader {
  HostDatabaseReader._(this._db, this.failureKind);

  final sqlite.Database _db;
  final MigrationFailureKind failureKind;

  static HostDatabaseReader open(
    String path, {
    required MigrationFailureKind failureKind,
  }) {
    final file = File(path);
    if (!file.existsSync()) {
      throw MigrationException(failureKind, 'database_missing', '数据库文件不存在');
    }
    try {
      final uri = Uri.file(
        file.absolute.path,
        windows: Platform.isWindows,
      ).replace(queryParameters: {'immutable': '1'});
      final db = sqlite.sqlite3.open(
        uri.toString(),
        mode: sqlite.OpenMode.readOnly,
        uri: true,
      );
      db.execute('PRAGMA trusted_schema=OFF');
      return HostDatabaseReader._(db, failureKind);
    } on sqlite.SqliteException {
      throw MigrationException(
        failureKind,
        'database_open_failed',
        '数据库无法以只读方式打开',
      );
    }
  }

  List<Map<String, Object?>> select(
    String sql, [
    List<Object?> arguments = const [],
  ]) {
    try {
      final statement = _db.prepare(sql);
      try {
        return [
          for (final row in statement.select(arguments))
            Map<String, Object?>.from(row),
        ];
      } finally {
        statement.dispose();
      }
    } on sqlite.SqliteException {
      throw MigrationException(
        failureKind,
        'database_query_failed',
        '数据库只读查询失败',
      );
    }
  }

  List<String> get tableNames => [
    for (final row in select(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' ORDER BY name",
    ))
      row['name']! as String,
  ];

  bool hasTable(String name) => tableNames.contains(name);

  int rowCount(String tableName) {
    final quoted = '"${tableName.replaceAll('"', '""')}"';
    final rows = select('SELECT COUNT(*) AS c FROM $quoted');
    return rows.single['c']! as int;
  }

  String integrityCheck() {
    final rows = select('PRAGMA integrity_check');
    return rows.map((row) => row.values.single).join('\n');
  }

  int userVersion() =>
      select('PRAGMA user_version').single.values.single! as int;

  int schemaVersion() {
    if (!hasTable('schema_migrations')) return 0;
    final rows = select(
      'SELECT COALESCE(MAX(version), 0) AS version FROM schema_migrations',
    );
    return rows.single['version']! as int;
  }

  int migrationCount() {
    if (!hasTable('schema_migrations')) return 0;
    final rows = select('SELECT COUNT(*) AS c FROM schema_migrations');
    return rows.single['c']! as int;
  }

  DatabaseSummary summarise({bool requireHostTables = true}) {
    if (requireHostTables &&
        !(hasTable('key_store') && hasTable('schema_migrations'))) {
      throw MigrationException(
        failureKind,
        'not_host_database',
        '不是鲸言鲸语宿主数据库（缺少 key_store/schema_migrations）',
      );
    }
    final integrity = integrityCheck();
    if (integrity != 'ok') {
      throw MigrationException(
        failureKind,
        'database_integrity_failed',
        '数据库 PRAGMA integrity_check 未通过',
      );
    }
    final tables = tableNames;
    final counts = <String, int>{};
    for (final table in tables) {
      counts[table] = rowCount(table);
    }
    return DatabaseSummary(
      integrityCheck: integrity,
      userVersion: userVersion(),
      schemaVersion: schemaVersion(),
      migrationCount: migrationCount(),
      tableCounts: Map<String, int>.unmodifiable(counts),
    );
  }

  void close() => _db.dispose();
}
