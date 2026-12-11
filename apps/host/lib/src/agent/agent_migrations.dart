import '../storage/migrations.dart';

/// P1 complete-agent control-plane storage. Versions are append-only.
const List<Migration> agentMigrations = [
  Migration(1300, 'versioned encrypted agent policies', '''
CREATE TABLE agent_policies (
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_id TEXT NOT NULL REFERENCES ai_profile(id),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  schema_version INTEGER NOT NULL CHECK(schema_version = 1),
  payload TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_id)
);
'''),
];
