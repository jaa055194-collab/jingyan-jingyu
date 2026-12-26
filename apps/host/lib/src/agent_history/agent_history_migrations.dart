import '../storage/migrations.dart';

/// Historical Agent storage is preserved intact by R3/G8. These append-only
/// versions are still part of the default migration plan so an old database
/// opens and upgrades without dropping tables or re-executing any row.
///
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
  Migration(1305, 'unattended scheduled agent runs', '''
CREATE TABLE agent_schedules (
  id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL REFERENCES account(id),
  ai_id TEXT NOT NULL REFERENCES ai_profile(id),
  schema_version INTEGER NOT NULL CHECK(schema_version = 1),
  prompt TEXT NOT NULL,
  due_at TEXT NOT NULL,
  recurrence TEXT NOT NULL CHECK(recurrence IN ('once','daily','weekly')),
  enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
  allowed_tool_ids TEXT NOT NULL,
  budget_caps TEXT NOT NULL,
  last_run_id TEXT,
  last_status TEXT,
  last_fired_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX agent_schedules_owner
 ON agent_schedules(owner_id, ai_id, created_at);
CREATE INDEX agent_schedules_due ON agent_schedules(enabled, due_at);
ALTER TABLE agent_runs ADD COLUMN origin TEXT NOT NULL DEFAULT 'chat';
ALTER TABLE agent_runs ADD COLUMN schedule_id TEXT;
ALTER TABLE agent_runs ADD COLUMN scheduled_answer TEXT;
CREATE INDEX agent_runs_schedule ON agent_runs(schedule_id, created_at);
'''),
  // P4-t2: delivering a scheduled answer into the owner's own private chat.
  // `deliver_to_chat` is the explicit per-schedule toggle and is DEFAULT OFF, so
  // every existing schedule keeps storing its answer encrypted on the run row
  // exactly as before. The two delivery columns are the visible outcome of the
  // delivery attempt: a failed delivery is a stored status, never a silent drop.
  Migration(1306, 'scheduled answer delivery', '''
ALTER TABLE agent_schedules ADD COLUMN deliver_to_chat INTEGER NOT NULL DEFAULT 0 CHECK(deliver_to_chat IN (0,1));
ALTER TABLE agent_schedules ADD COLUMN last_delivery_status TEXT;
ALTER TABLE agent_runs ADD COLUMN scheduled_delivery_status TEXT;
ALTER TABLE agent_runs ADD COLUMN scheduled_delivery_error TEXT;
'''),
  // P4-t1 fix: a one-off schedule auto-disables once its occurrence is
  // consumed, which is indistinguishable from the owner switching it off. The
  // consumed occurrence is recorded durably so a one-off run that had to QUEUE
  // behind a busy slot still starts when the slot frees, while a run whose
  // schedule the owner switched off still fails closed.
  Migration(1307, 'scheduled occurrence consumption', '''
ALTER TABLE agent_schedules ADD COLUMN consumed_occurrence_at TEXT;
'''),
];

/// R3/G4b: idempotent bound-private-chat write-back receipts and the versioned
/// artifact delivery ledger. Kept outside [agentMigrations] so the shared
/// migration plan can append it after the other 131x upgrades in version order.
const Migration agentWritebackMigration = Migration(
  1314,
  'official writeback receipts and artifact versions',
  '''
CREATE TABLE agent_writeback_receipts (
  operation_key TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  part TEXT NOT NULL CHECK(part IN ('question','answer','artifact')),
  turn_key TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  session_generation INTEGER NOT NULL CHECK(session_generation >= 1),
  auth_generation INTEGER NOT NULL CHECK(auth_generation >= 0),
  digest TEXT NOT NULL,
  message_id TEXT NOT NULL,
  message_seq INTEGER NOT NULL CHECK(message_seq >= 1),
  artifact_id TEXT,
  artifact_version INTEGER,
  attachment_id TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX agent_writeback_receipts_turn ON agent_writeback_receipts(owner_id, ai_id, conversation_id, turn_key);
CREATE INDEX agent_writeback_receipts_owner ON agent_writeback_receipts(owner_id, ai_id, conversation_id);
CREATE TABLE agent_artifact_versions (
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  base_version INTEGER,
  name TEXT NOT NULL,
  mime TEXT NOT NULL,
  attachment_id TEXT NOT NULL REFERENCES attachments(id),
  sha256 TEXT,
  size INTEGER,
  message_id TEXT NOT NULL,
  source_turn_id TEXT NOT NULL,
  source_message_id TEXT NOT NULL,
  operation_key TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_id, conversation_id, artifact_id, version),
  UNIQUE(operation_key)
);
CREATE INDEX agent_artifact_versions_current ON agent_artifact_versions(owner_id, ai_id, conversation_id, artifact_id, version DESC);
CREATE INDEX agent_artifact_versions_message ON agent_artifact_versions(source_message_id);
''',
);

/// R3/G5: owner-intent generation fence for scheduled agent occurrences.
///
/// `agent_schedules.generation` increments only when the OWNER changes the
/// scheduling intent: enabling, disabling or an explicit reschedule. Advancing
/// the slot after a fire (`markFired` / `advanceOccurrence`) and the delivery
/// toggle keep it, because they do not start a new occurrence.
///
/// A scheduled run records the generation it was claimed under
/// (`agent_runs.schedule_generation`). P1-05 already fences admission against
/// the live row; the recorded generation extends the same fence to the durable
/// queue (a run waiting behind the busy slot must not start after its schedule
/// was stopped and re-armed, or rescheduled) and covers the frozen-clock edge
/// where a disable/re-enable leaves `due_at` and `enabled` unchanged.
///
/// Existing scheduled runs are backfilled to their schedule's current
/// generation so a legitimate queued occurrence stays runnable across the
/// upgrade; chat runs and runs whose schedule is already gone stay NULL and
/// fail closed as before.
const Migration agentScheduleGenerationMigration = Migration(
  1319,
  'agent schedule generation fence for queued occurrences',
  '''
ALTER TABLE agent_schedules ADD COLUMN generation INTEGER NOT NULL DEFAULT 1 CHECK(generation >= 1);
ALTER TABLE agent_runs ADD COLUMN schedule_generation INTEGER;
UPDATE agent_runs SET schedule_generation=(
  SELECT s.generation FROM agent_schedules s WHERE s.id=agent_runs.schedule_id
) WHERE schedule_id IS NOT NULL;
''',
);
