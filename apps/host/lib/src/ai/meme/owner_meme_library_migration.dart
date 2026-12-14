import '../../storage/migrations.dart';

/// Owner meme library with per-meme cooldown and a per-AI daily cap.
///
/// No row means default off: an AI without rows has no usable meme and no
/// candidate. Uses are recorded so the cooldown window and the daily cap can be
/// evaluated without any reply-chain injection.
const ownerMemeLibraryMigration = Migration(
  637,
  'owner meme library with cooldown and daily cap',
  '''
CREATE TABLE owner_meme_library (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  trigger_terms TEXT NOT NULL,
  semantic_description TEXT NOT NULL,
  response_template TEXT NOT NULL,
  source_at TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0),
  cooldown_minutes INTEGER NOT NULL DEFAULT 720 CHECK(cooldown_minutes >= 0),
  last_used_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX owner_meme_library_owner
  ON owner_meme_library(owner_id,ai_profile_id,enabled);

CREATE TABLE owner_meme_uses (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  meme_id TEXT NOT NULL,
  used_at TEXT NOT NULL
);
CREATE INDEX owner_meme_uses_day
  ON owner_meme_uses(owner_id,ai_profile_id,used_at);
''',
);
