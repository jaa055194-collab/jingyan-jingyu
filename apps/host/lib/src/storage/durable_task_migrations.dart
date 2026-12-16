import '../storage/migrations.dart';

/// B1 durable long-task ownership and delivery receipts. Version 1311 follows
/// the upgrade framework at 1310 and is append-only.
const List<Migration> durableTaskMigrations = [
  Migration(1311, 'durable long tasks, execution grants and receipts', '''
CREATE TABLE execution_grants (
  scope_key TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  ai_id TEXT,
  grant_version INTEGER NOT NULL CHECK(grant_version >= 1),
  revoked_at TEXT,
  updated_at TEXT NOT NULL
);
CREATE INDEX execution_grants_owner
  ON execution_grants(owner_account_id, ai_id);
CREATE TABLE durable_tasks (
  business_id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  ai_id TEXT,
  target_kind TEXT NOT NULL,
  target_id TEXT NOT NULL,
  executor_id TEXT NOT NULL,
  input_digest TEXT NOT NULL,
  grant_scope TEXT NOT NULL,
  grant_version INTEGER NOT NULL CHECK(grant_version >= 1),
  status TEXT NOT NULL CHECK(status IN
    ('pending','running','awaiting_review','completed','failed','cancelled','rejected')),
  progress_json TEXT NOT NULL DEFAULT '{}',
  receipt_id TEXT,
  receipt_json TEXT,
  result_digest TEXT,
  last_error_code TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  completed_at TEXT,
  CHECK((status = 'completed') =
    (receipt_id IS NOT NULL AND receipt_json IS NOT NULL AND result_digest IS NOT NULL))
);
CREATE INDEX durable_tasks_owner
  ON durable_tasks(owner_account_id, ai_id, created_at);
CREATE INDEX durable_tasks_executor
  ON durable_tasks(executor_id, status);
CREATE TABLE durable_task_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  business_id TEXT NOT NULL,
  owner_account_id TEXT NOT NULL,
  event TEXT NOT NULL CHECK(event IN
    ('created','progress','completed','late_rejected','needs_review','cancelled','failed')),
  actor_id TEXT NOT NULL,
  detail_json TEXT NOT NULL,
  at TEXT NOT NULL
);
CREATE INDEX durable_task_events_business
  ON durable_task_events(business_id, id);
'''),
];
