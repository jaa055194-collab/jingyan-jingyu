import '../../storage/migrations.dart';

/// Per-owner, per-AI, default-off Kurolace semantic retrieval preference.
/// No memory text, query, embedding, or model artifact is stored here.
const semanticMemoryMigration = Migration(
  622,
  'owner semantic memory retrieval settings',
  '''
CREATE TABLE owner_semantic_memory_settings (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>=0),
  semantic_enabled INTEGER NOT NULL CHECK(semantic_enabled IN (0,1)),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id)
);
CREATE INDEX owner_semantic_memory_settings_ai
  ON owner_semantic_memory_settings(ai_profile_id);
''',
);
