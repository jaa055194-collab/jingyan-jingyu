import '../../storage/migrations.dart';

/// Migration 619: auditable proactive-settings history plus the current row's
/// change markers and the owner-visible daily cap (1–3 messages per day).
///
/// `owner_model_proactive_history` records both owner edits and her own
/// autonomous adjustments. Before/after snapshots and reasons are encrypted;
/// `actor` and revision stay queryable so the client can render "她自己改过"
/// and the owner can revert to any exact revision.
const ownerModelProactiveHistoryMigration = Migration(
  619,
  'owner model proactive settings history and self adjustment',
  '''
ALTER TABLE owner_model_proactive ADD COLUMN changed_at TEXT;
ALTER TABLE owner_model_proactive ADD COLUMN changed_by TEXT;
ALTER TABLE owner_model_proactive ADD COLUMN daily_limit INTEGER NOT NULL DEFAULT 3
  CHECK(daily_limit BETWEEN 1 AND 3);
CREATE TABLE owner_model_proactive_history (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>0),
  actor TEXT NOT NULL CHECK(actor IN ('owner','self')),
  changed_at TEXT NOT NULL,
  encrypted_reason TEXT NOT NULL,
  encrypted_before TEXT NOT NULL,
  encrypted_after TEXT NOT NULL,
  UNIQUE(owner_id, ai_profile_id, revision)
);
CREATE INDEX owner_model_proactive_history_pair
  ON owner_model_proactive_history(owner_id, ai_profile_id, revision DESC);
''',
);
