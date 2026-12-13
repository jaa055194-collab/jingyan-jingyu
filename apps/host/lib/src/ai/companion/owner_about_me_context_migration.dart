import '../../storage/migrations.dart';

/// Per-owner, per-AI switch for injecting the already-saved ≤120-character
/// "about me" summary into that AI's ordinary private-chat S2 reply.
///
/// A missing row means the product default: **enabled**, revision 0. Reading
/// never writes a row, so a never-touched AI keeps the default without any
/// stored state. The summary itself stays owned by `companion_profile`; this
/// table only stores the per-AI context switch and its CAS revision.
const ownerAboutMeContextMigration = Migration(
  624,
  'owner about-me context settings',
  '''
CREATE TABLE owner_about_me_context (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(typeof(revision)='integer' AND revision>=0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id)
);
CREATE INDEX owner_about_me_context_ai ON owner_about_me_context(ai_profile_id);
''',
);
