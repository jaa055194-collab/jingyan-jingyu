import '../storage/migrations.dart';

/// R3/A3 "我的附件" lifecycle migration. Version 1329: on main@f16336e4 the
/// range 1300–1322 is already allocated (A1 1312, M2 1313, agent/G5 1314–1316,
/// W5 1317–1319, T4 1320, D2 1321–1322); N2's pending branch claims 1323–1325.
/// A3 takes 1329, leaving 1326–1328 for A4 (A3↔A4 coordination note updated).
///
/// - `content_refs.created_at_us`: integer microsecond ordering key. The 1312
///   `created_at` column is ISO TEXT; `...123Z` and `...123001Z` do not sort
///   correctly as strings, so keyset pagination needs the numeric key. Existing
///   rows are backfilled from `created_at` in the same migration.
/// - `idx_content_refs_page`: covering order for
///   `(created_at_us DESC, source_kind DESC, ref_id DESC)` keyset pages.
/// - `content_ref_hidden`: per-account list preference only. Hiding never
///   changes source authority, other members' lists, bytes, or quota. The row
///   stores the reference revision that was hidden, so a new revision (source
///   content replaced or a revoked reference re-activated) is shown again.
const List<Migration> myAttachmentsMigrations = [
  Migration(1329, 'my attachments hide and pagination key', '''
ALTER TABLE content_refs ADD COLUMN created_at_us INTEGER NOT NULL DEFAULT 0;

UPDATE content_refs SET created_at_us =
  CAST(strftime('%s', created_at) AS INTEGER) * 1000000
  + CAST(substr(rtrim(created_at, 'Z') || '000000', 21, 6) AS INTEGER);

CREATE INDEX idx_content_refs_page
  ON content_refs(state, created_at_us DESC, source_kind DESC, ref_id DESC);

CREATE TABLE content_ref_hidden (
  account_id TEXT NOT NULL,
  ref_id TEXT NOT NULL,
  hidden_revision INTEGER NOT NULL CHECK(hidden_revision >= 1),
  hidden_at TEXT NOT NULL,
  PRIMARY KEY (account_id, ref_id)
);
'''),
];
