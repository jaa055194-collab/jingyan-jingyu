import '../storage/migrations.dart';

/// M07 brain per-AI liveness settings (FR-46).
///
/// Storage only keeps the two user-facing switches for the fast/slow reply
/// pipeline: the optional S1 padding line and the 1-4s human pacing delay.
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
];