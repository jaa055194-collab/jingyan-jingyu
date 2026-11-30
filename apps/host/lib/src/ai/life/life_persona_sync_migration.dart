import '../../storage/migrations.dart';

/// Separate opt-in M06 migration for the life→persona P2 sync watermark.
///
/// Kept out of [lifeMigrations] so the durable rule-engine schema (602) stays a
/// standalone slice; composition-root registration is explicit here. Only the
/// owner/AI pair and last activity id are stored: no prose, secrets or history.
const Migration lifePersonaSyncMigration = Migration(
  611,
  'life state to persona P2 sync watermark',
  '''
CREATE TABLE life_persona_sync (
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  last_synced_at TEXT NOT NULL,
  last_activity_id TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id)
);
''',
);
