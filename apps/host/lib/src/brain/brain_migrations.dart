import '../storage/migrations.dart';

/// M07 brain per-AI liveness settings (FR-46).
///
/// Storage only keeps the two historical user-facing switches for the fast/slow
/// reply pipeline: the retired S1 padding line flag and the 1-4s human pacing
/// delay. `padding_enabled` is retained for stored rows and the settings route;
/// the reply pipeline no longer sends a separate padding line.
/// There is no secret, chat text, model output or credentials here.
const List<Migration> brainMigrations = [
  Migration(610, 'owner AI brain liveness settings', '''
CREATE TABLE brain_liveness_settings (
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  padding_enabled INTEGER NOT NULL CHECK(padding_enabled IN (0,1)),
  pacing_enabled INTEGER NOT NULL CHECK(pacing_enabled IN (0,1)),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id)
);
'''),
  Migration(614, 'persisted three-layer meme library and AI proposal inbox', '''
CREATE TABLE brain_memes (
  id TEXT NOT NULL PRIMARY KEY,
  layer TEXT NOT NULL CHECK(layer IN ('circle','personal')),
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_profile_id TEXT REFERENCES ai_profile(id),
  reply TEXT NOT NULL CHECK(length(reply) BETWEEN 1 AND 120),
  regex_triggers TEXT NOT NULL CHECK(json_valid(regex_triggers)),
  keywords TEXT NOT NULL CHECK(json_valid(keywords)),
  occasion TEXT CHECK(occasion IS NULL OR occasion IN ('group','private')),
  relationship TEXT,
  expires_at TEXT,
  source TEXT NOT NULL CHECK(source IN ('user','ai_approved')),
  created_at TEXT NOT NULL,
  CHECK(
    (layer='circle' AND ai_profile_id IS NULL) OR
    (layer='personal' AND ai_profile_id IS NOT NULL)
  )
);
CREATE INDEX brain_memes_owner_ai
  ON brain_memes(owner_id, ai_profile_id, layer);

CREATE TABLE brain_meme_proposals (
  id TEXT NOT NULL PRIMARY KEY,
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  suggested_reply TEXT NOT NULL CHECK(length(suggested_reply) BETWEEN 1 AND 120),
  regex_triggers TEXT NOT NULL CHECK(json_valid(regex_triggers)),
  keywords TEXT NOT NULL CHECK(json_valid(keywords)),
  occasion TEXT CHECK(occasion IS NULL OR occasion IN ('group','private')),
  relationship TEXT,
  expires_at TEXT,
  reason TEXT,
  status TEXT NOT NULL CHECK(status IN ('pending','approved','rejected')),
  created_at TEXT NOT NULL,
  decided_at TEXT,
  CHECK(
    (status='pending' AND decided_at IS NULL) OR
    (status IN ('approved','rejected') AND decided_at IS NOT NULL)
  )
);
CREATE INDEX brain_meme_proposals_owner_ai
  ON brain_meme_proposals(owner_id, ai_profile_id, status);
'''),
];
