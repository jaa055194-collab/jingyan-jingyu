import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/storage_upgrader.dart';

/// Test-only schema for the B1 upgrade framework. It is created outside the
/// migration list so it does not change the application's schema version.
const List<String> b1UpgradeFixtureDdl = [
  '''
CREATE TABLE IF NOT EXISTS b1_items (
  id INTEGER PRIMARY KEY,
  label TEXT NOT NULL
)
''',
  '''
CREATE TABLE IF NOT EXISTS b1_item_views (
  item_id INTEGER PRIMARY KEY,
  label TEXT NOT NULL
)
''',
  '''
CREATE TABLE IF NOT EXISTS b1_apply_counts (
  item_id INTEGER PRIMARY KEY,
  attempts INTEGER NOT NULL CHECK(attempts >= 1),
  FOREIGN KEY(item_id) REFERENCES b1_items(id)
)
''',
  '''
CREATE TABLE IF NOT EXISTS b1_revocations (
  id TEXT PRIMARY KEY,
  revoked_at TEXT NOT NULL
)
''',
  '''
CREATE TABLE IF NOT EXISTS b1_receipts (
  id TEXT PRIMARY KEY,
  payload TEXT NOT NULL
)
''',
];

Future<void> ensureUpgradeFixtureSchema(Database db) async {
  for (final sql in b1UpgradeFixtureDdl) {
    await db.execute(sql);
  }
}

Future<void> seedUpgradeItems(Database db, int count) async {
  for (var id = 1; id <= count; id++) {
    await db.execute('INSERT INTO b1_items(id, label) VALUES (?, ?)', [
      id,
      'item-$id',
    ]);
  }
}

Future<void> applyItemRows(Tx tx, List<Map<String, Object?>> rows) async {
  for (final row in rows) {
    final id = row['id']! as int;
    final label = row['label']! as String;
    await tx.execute(
      'INSERT INTO b1_item_views(item_id, label) VALUES (?, ?) '
      'ON CONFLICT(item_id) DO UPDATE SET label = excluded.label',
      [id, label],
    );
    await tx.execute(
      'INSERT INTO b1_apply_counts(item_id, attempts) VALUES (?, 1) '
      'ON CONFLICT(item_id) DO UPDATE SET attempts = attempts + 1',
      [id],
    );
  }
}

Future<BackfillEvidence> verifyItemRows(Tx tx, UpgradeState state) async {
  final expected = (await tx.query(
    'SELECT COUNT(*) AS n FROM b1_items',
  )).single['n'];
  final observed = (await tx.query(
    'SELECT COUNT(*) AS n FROM b1_item_views',
  )).single['n'];
  final missing = (await tx.query(
    'SELECT COUNT(*) AS n FROM b1_item_views v '
    'LEFT JOIN b1_items i ON i.id = v.item_id WHERE i.id IS NULL',
  )).single['n'];
  final badApplies = (await tx.query(
    'SELECT COUNT(*) AS n FROM b1_item_views v '
    'LEFT JOIN b1_apply_counts c ON c.item_id = v.item_id '
    'WHERE c.item_id IS NULL OR c.attempts != 1',
  )).single['n'];
  final plan = await tx.query(
    'EXPLAIN QUERY PLAN SELECT label FROM b1_item_views WHERE item_id = ?',
    [1],
  );
  final values = await tx.query(
    'SELECT item_id, label FROM b1_item_views ORDER BY item_id',
  );
  final digest = sha256
      .convert(
        utf8.encode(
          values.map((r) => '${r['item_id']}:${r['label']}').join('|'),
        ),
      )
      .toString();
  return BackfillEvidence(
    effectiveRows: expected as int,
    observedRows: observed as int,
    orphanCount: (missing as int) + (badApplies as int),
    referencesOk: missing == 0 && badApplies == 0,
    queryPlan: [for (final row in plan) row['detail']! as String],
    sampleDigest: digest,
  );
}

UpgradeDefinition itemsDefinition({
  BackfillApply? apply,
  BackfillVerify? verify,
  String name = 'b1.items.v2',
  int batchSize = 2,
}) => UpgradeDefinition(
  name: name,
  sourceTable: 'b1_items',
  keyColumn: 'id',
  fromVersion: 1,
  toVersion: 2,
  batchSize: batchSize,
  apply: apply ?? applyItemRows,
  verify: verify ?? verifyItemRows,
);
