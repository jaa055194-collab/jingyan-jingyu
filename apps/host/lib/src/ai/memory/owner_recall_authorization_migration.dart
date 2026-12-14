import '../../storage/migrations.dart';

/// Per-owner, per-AI authorisation for the recall purposes (P1-4a/P1-4b).
///
/// 634 is the next free number after main's 633 (owner image vision grants).
/// A missing row means the product default, which is **disabled**: recall stays
/// denied until the owner explicitly turns it on for this AI. Reading never
/// writes a row.
const ownerRecallAuthorizationMigration = Migration(
  634,
  'owner recall authorization settings',
  '''
CREATE TABLE owner_recall_authorization (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(typeof(revision)='integer' AND revision>=0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id)
);
CREATE INDEX owner_recall_authorization_ai
  ON owner_recall_authorization(ai_profile_id);
''',
);
