import 'dart:io';

import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_upgrader.dart';

import '../support/b1_upgrade_fixture.dart';

/// Child-side helper used to prove crash safety. It starts the next backfill
/// batch, writes rows inside the batch transaction, and terminates the process
/// before the transaction commits. The parent verifies that no partial batch
/// survives. It must run through the test runner so native SQLite assets are
/// available on every platform.
Future<void> runPowerLossChild({
  required String dbPath,
  required String markerPath,
}) async {
  final db = await SqliteDatabase.open(dbPath);
  await ensureUpgradeFixtureSchema(db);
  final upgrader = StorageUpgrader(db);
  final definition = itemsDefinition(
    apply: (tx, rows) async {
      // First batch should already be committed by the parent; this batch will
      // be interrupted after writing rows so rollback must cover both rows and
      // the cursor.
      for (final row in rows) {
        final id = row['id']! as int;
        await tx.execute(
          'INSERT INTO b1_item_views(item_id, label) VALUES (?, ?) '
          'ON CONFLICT(item_id) DO UPDATE SET label = excluded.label',
          [id, row['label']],
        );
        await tx.execute(
          'INSERT INTO b1_apply_counts(item_id, attempts) VALUES (?, 1) '
          'ON CONFLICT(item_id) DO UPDATE SET attempts = attempts + 1',
          [id],
        );
      }
      File(markerPath).writeAsStringSync('uncommitted batch written');
      exit(9);
    },
  );
  try {
    await upgrader.run(definition, maxBatches: 1);
  } finally {
    await db.close();
  }
}
