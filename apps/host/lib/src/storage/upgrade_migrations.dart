import '../storage/migrations.dart';

/// B1 storage upgrade framework. Append-only: 1310 is the first version in the
/// B1 allocation and later units register their own backfills through
/// [StorageUpgrader] instead of rewriting rows in this migration.
const List<Migration> upgradeMigrations = [
  Migration(1310, 'storage upgrade state, backfill cursor and audit', '''
CREATE TABLE storage_upgrades (
  name TEXT PRIMARY KEY NOT NULL,
  source_table TEXT NOT NULL,
  key_column TEXT NOT NULL,
  read_version INTEGER NOT NULL CHECK(read_version >= 1),
  write_version INTEGER NOT NULL CHECK(write_version >= 1),
  previous_read_version INTEGER NOT NULL CHECK(previous_read_version >= 1),
  cursor TEXT,
  status TEXT NOT NULL CHECK(status IN
    ('pending','running','backfilled','verified','rolled_back','failed')),
  processed INTEGER NOT NULL DEFAULT 0 CHECK(processed >= 0),
  batch_count INTEGER NOT NULL DEFAULT 0 CHECK(batch_count >= 0),
  error_count INTEGER NOT NULL DEFAULT 0 CHECK(error_count >= 0),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0),
  writer_enabled INTEGER NOT NULL DEFAULT 0 CHECK(writer_enabled IN (0,1)),
  last_error_code TEXT,
  evidence_json TEXT,
  verification_digest TEXT,
  updated_at TEXT NOT NULL,
  CHECK(previous_read_version <= write_version),
  CHECK(read_version BETWEEN previous_read_version AND write_version)
);
CREATE INDEX storage_upgrades_status ON storage_upgrades(status);
CREATE TABLE storage_upgrade_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  event TEXT NOT NULL CHECK(event IN
    ('registered','failed','verified','cutover','rollback')),
  from_version INTEGER,
  to_version INTEGER,
  detail_json TEXT NOT NULL,
  at TEXT NOT NULL
);
CREATE INDEX storage_upgrade_events_name
  ON storage_upgrade_events(name, id);
'''),
];
