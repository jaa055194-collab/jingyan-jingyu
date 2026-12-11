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
  Migration(1301, 'agent model cost usage companion ledger', '''
CREATE TABLE agent_model_usage (
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  request_id TEXT NOT NULL,
  run_id TEXT NOT NULL,
  budget_day TEXT NOT NULL,
  cost_micros INTEGER CHECK(cost_micros IS NULL OR cost_micros >= 0),
  created_at TEXT NOT NULL,
  settled_at TEXT,
  PRIMARY KEY(owner_id, ai_id, request_id)
);
CREATE INDEX agent_model_usage_day
 ON agent_model_usage(owner_id, ai_id, budget_day);
'''),
];
