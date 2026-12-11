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
  Migration(1302, 'agent runs events and persisted approvals', '''
CREATE TABLE agent_runs (
  id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  source_message_id TEXT NOT NULL UNIQUE,
  status TEXT NOT NULL CHECK(status IN
    ('running','awaiting_approval','completed','failed','cancelled')),
  policy_revision INTEGER NOT NULL,
  tools_executed INTEGER NOT NULL DEFAULT 0 CHECK(tools_executed >= 0),
  error_code TEXT,
  final_message_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  completed_at TEXT
);
CREATE INDEX agent_runs_owner ON agent_runs(owner_id, ai_id, created_at);
CREATE TABLE agent_run_events (
  run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL CHECK(seq >= 1),
  type TEXT NOT NULL,
  at TEXT NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY(run_id, seq)
);
CREATE TABLE agent_approvals (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
  tool_call_id TEXT NOT NULL,
  tool_name TEXT NOT NULL,
  tier TEXT NOT NULL CHECK(tier IN ('read','write','exec')),
  arguments_summary TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('pending','allowed','denied','expired')),
  decision TEXT,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  resolved_at TEXT,
  UNIQUE(run_id, tool_call_id)
);
CREATE INDEX agent_approvals_pending
 ON agent_approvals(status, expires_at);
'''),
];
