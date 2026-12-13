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
  Migration(1303, 'agent run queue status and durable arrival order', '''
CREATE TABLE agent_runs_v1303 (
  id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  source_message_id TEXT NOT NULL UNIQUE,
  status TEXT NOT NULL CHECK(status IN
    ('queued','running','awaiting_approval','completed','failed','cancelled')),
  policy_revision INTEGER NOT NULL,
  tools_executed INTEGER NOT NULL DEFAULT 0 CHECK(tools_executed >= 0),
  error_code TEXT,
  final_message_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  completed_at TEXT,
  queue_seq INTEGER
);
INSERT INTO agent_runs_v1303(
  id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
  policy_revision,tools_executed,error_code,final_message_id,created_at,updated_at,completed_at
) SELECT id,owner_id,ai_id,ai_account_id,conversation_id,source_message_id,status,
  policy_revision,tools_executed,error_code,final_message_id,created_at,updated_at,completed_at
  FROM agent_runs;
CREATE TABLE agent_run_events_v1303_backup AS SELECT * FROM agent_run_events;
CREATE TABLE agent_approvals_v1303_backup AS SELECT * FROM agent_approvals;
DROP TABLE agent_runs;
ALTER TABLE agent_runs_v1303 RENAME TO agent_runs;
CREATE INDEX agent_runs_owner ON agent_runs(owner_id, ai_id, created_at);
CREATE INDEX agent_runs_queue ON agent_runs(status, queue_seq);
INSERT INTO agent_run_events SELECT * FROM agent_run_events_v1303_backup;
INSERT INTO agent_approvals SELECT * FROM agent_approvals_v1303_backup;
DROP TABLE agent_run_events_v1303_backup;
DROP TABLE agent_approvals_v1303_backup;
'''),
  Migration(1304, 'owner files metadata and idempotency', '''
CREATE TABLE owner_files (
  owner_id TEXT NOT NULL REFERENCES account(id),
  attachment_id TEXT NOT NULL REFERENCES attachments(id) ON DELETE CASCADE,
  run_id TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  name TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL CHECK(size >= 0),
  created_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, attachment_id)
);
CREATE UNIQUE INDEX owner_files_idempotency
 ON owner_files(owner_id, idempotency_key);
CREATE INDEX owner_files_owner_created
 ON owner_files(owner_id, created_at, attachment_id);
CREATE INDEX owner_files_run ON owner_files(owner_id, run_id);
'''),
];
