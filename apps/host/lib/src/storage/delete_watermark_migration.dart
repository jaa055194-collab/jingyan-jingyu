import '../storage/migrations.dart';

/// 636: independent owner delete watermarks.
///
/// These tables are deliberately **not** derived data: they survive regardless
/// of whether the lexical tokens, embeddings, summaries or image evidence have
/// already been purged, so a later restore/rebuild/import can be tested against
/// them before anything becomes readable again.
///
/// * `owner_delete_watermarks` is a monotonic per (owner, scope, kind) counter.
///   The triggers reject any write that would move it backwards.
/// * `owner_delete_tombstones` records the exact ids that were deleted. They are
///   written in the same transaction as the deletion itself.
const deleteWatermarkMigration = Migration(
  636,
  'independent owner delete watermarks and tombstones',
  '''
CREATE TABLE owner_delete_watermarks (
  owner_id TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('message','memory','owner')),
  sequence INTEGER NOT NULL CHECK (sequence >= 0),
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (owner_id, scope_key, kind)
);
CREATE TABLE owner_delete_tombstones (
  owner_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('message','memory','owner')),
  item_id TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  deleted_at INTEGER NOT NULL,
  PRIMARY KEY (owner_id, kind, item_id)
);
CREATE INDEX owner_delete_tombstones_owner_kind
  ON owner_delete_tombstones(owner_id, kind, item_id);
CREATE TRIGGER owner_delete_watermarks_monotonic_update
BEFORE UPDATE ON owner_delete_watermarks
WHEN NEW.sequence < OLD.sequence
BEGIN
  SELECT RAISE(ABORT, 'delete watermark must not decrease');
END;
''',
);
