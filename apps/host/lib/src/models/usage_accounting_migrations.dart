import '../storage/migrations.dart';

/// R3/T4: the attempt/item/allocation/receipt ledger for capability usage.
///
/// This migration is purely additive: migration 503's `usage_ledger` and 504's
/// timezone column keep their published shape and legacy semantics. A new
/// writer only uses these tables; the compatibility projection into
/// `usage_ledger` is maintained by `UsageAccounting` in the same transaction.
///
/// Counters and amounts are canonical non-negative decimal strings so SQLite
/// never compares or sums them as integers; `NULL` always means unknown.
const Migration usageAccountingMigration = Migration(
  1320,
  'usage attempts items allocations and receipts',
  '''
CREATE TABLE usage_attempts (
  attempt_pk INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  request_id TEXT NOT NULL,
  task_id TEXT,
  root_task_id TEXT,
  step_id TEXT,
  attempt_no INTEGER CHECK(attempt_no IS NULL OR attempt_no >= 0),
  request_digest TEXT NOT NULL,
  digest_version TEXT NOT NULL,
  capability TEXT NOT NULL,
  budget_layer TEXT NOT NULL,
  origin TEXT,
  executor TEXT NOT NULL CHECK(executor IN ('host','android')),
  backend TEXT NOT NULL CHECK(backend IN ('cloud','hostLocal','deviceLocal')),
  provider_ref TEXT,
  model_ref TEXT,
  provider_request_ref TEXT,
  policy_rev TEXT,
  started_at_utc TEXT NOT NULL,
  budget_day TEXT NOT NULL,
  zone_id TEXT,
  offset_minutes INTEGER CHECK(offset_minutes IS NULL OR (offset_minutes BETWEEN -840 AND 840)),
  zone_revision TEXT,
  dispatch_state TEXT NOT NULL CHECK(dispatch_state IN ('none','claimed','handedOff','finished')),
  state TEXT NOT NULL CHECK(state IN ('reserved','settled','noCharge','pendingReview')),
  reason TEXT,
  revision INTEGER NOT NULL DEFAULT 1 CHECK(revision >= 1),
  UNIQUE(owner_id, ai_id, request_id)
);
CREATE INDEX usage_attempts_day
  ON usage_attempts(owner_id, ai_id, budget_day, capability, started_at_utc, attempt_pk);
CREATE INDEX usage_attempts_state
  ON usage_attempts(owner_id, ai_id, state, started_at_utc, attempt_pk);
CREATE INDEX usage_attempts_task
  ON usage_attempts(owner_id, ai_id, root_task_id, step_id, attempt_no);

CREATE TABLE usage_items (
  attempt_pk INTEGER NOT NULL REFERENCES usage_attempts(attempt_pk) ON DELETE CASCADE,
  item_key TEXT NOT NULL,
  metric TEXT NOT NULL,
  unit TEXT NOT NULL,
  actual TEXT,
  source TEXT,
  confidence TEXT,
  currency TEXT CHECK(currency IS NULL OR (length(currency) = 3 AND currency = upper(currency))),
  tariff_version TEXT,
  conversion_version TEXT,
  rounding_rule TEXT,
  status TEXT,
  PRIMARY KEY(attempt_pk, item_key)
);

CREATE TABLE usage_allocations (
  attempt_pk INTEGER NOT NULL REFERENCES usage_attempts(attempt_pk) ON DELETE CASCADE,
  bucket_id TEXT NOT NULL,
  bucket_kind TEXT NOT NULL CHECK(bucket_kind IN
    ('dailyTokens','layerTokens','capabilityTokens','capabilityUnit','parentTask')),
  scope TEXT NOT NULL,
  period TEXT NOT NULL,
  initial_bound TEXT,
  remaining_hold TEXT,
  charged TEXT,
  proof_kind TEXT NOT NULL,
  proof_version TEXT,
  state TEXT NOT NULL CHECK(state IN ('held','settled','released','exceeded')),
  PRIMARY KEY(attempt_pk, bucket_id)
);
CREATE INDEX usage_allocations_bucket
  ON usage_allocations(bucket_kind, scope, period, state);
CREATE INDEX usage_allocations_state ON usage_allocations(state);

CREATE TABLE usage_receipts (
  attempt_pk INTEGER NOT NULL REFERENCES usage_attempts(attempt_pk) ON DELETE CASCADE,
  evidence_source TEXT NOT NULL,
  event_id TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK(revision >= 1),
  payload_digest TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('settle','noCharge','partial','conflict','reconcile')),
  received_at TEXT NOT NULL,
  reason TEXT,
  actor TEXT NOT NULL,
  prior_revision INTEGER,
  PRIMARY KEY(attempt_pk, evidence_source, event_id, revision)
);
''',
);
