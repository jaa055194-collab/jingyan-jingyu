import '../../storage/migrations.dart';

/// One-time, bounded authorization to let one AI's ordinary private-chat history
/// assembly use already-stored owner↔AI direct turns.
///
/// Default is **no authorization**: a missing row means nothing is authorized,
/// and reading never writes one. `range_days IS NULL` means "all history" and
/// is only accepted from an explicit, twice-confirmed request; the row stores
/// the range, caps and a snapshot of the live chat recipient so the grant is
/// bound to the recipient that was disclosed. `consumed` flips to 1 exactly
/// once, which is what a later history loader claims in its own transaction.
/// This table never stores message content, memory or summaries.
const ownerHistoryBackfillMigration = Migration(
  627,
  'one-time bounded history backfill authorization',
  '''
CREATE TABLE owner_history_backfill (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  range_days INTEGER CHECK(range_days IS NULL OR
    (typeof(range_days)='integer' AND range_days BETWEEN 1 AND 3650)),
  max_messages INTEGER NOT NULL CHECK(typeof(max_messages)='integer'
    AND max_messages BETWEEN 1 AND 200),
  max_bytes INTEGER NOT NULL CHECK(typeof(max_bytes)='integer'
    AND max_bytes BETWEEN 1 AND 4096),
  consumed INTEGER NOT NULL DEFAULT 0 CHECK(consumed IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(typeof(revision)='integer'
    AND revision>=0),
  created_at TEXT NOT NULL,
  consumed_at TEXT,
  target_token TEXT NOT NULL,
  request_key TEXT CHECK(request_key IS NULL OR
    (typeof(request_key)='text' AND length(request_key) BETWEEN 1 AND 64)),
  PRIMARY KEY(owner_id,ai_profile_id)
);
CREATE INDEX owner_history_backfill_ai ON owner_history_backfill(ai_profile_id);
CREATE UNIQUE INDEX owner_history_backfill_request
  ON owner_history_backfill(owner_id,ai_profile_id,request_key)
  WHERE request_key IS NOT NULL;
''',
);
