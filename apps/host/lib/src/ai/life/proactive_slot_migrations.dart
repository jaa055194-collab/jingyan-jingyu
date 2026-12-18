import '../../storage/migrations.dart';

/// R3/T2 proactive delivery slots, generation attempts, send receipts and
/// account/AI/channel quotas.
///
/// A slot is the durable registration of one plan point (先登记再认领). Its
/// identity is the logical plan slot `(owner, AI, channel, plan, local day,
/// plan minute)`, so a repeated civil hour maps onto the same slot and a plan
/// revision bump voids the previous lease instead of duplicating a message.
/// Attempts record every real generation call separately from the single
/// visible send receipt; quotas reserve and settle send permission atomically
/// inside the claim/commit transactions.
const proactiveSlotMigration = Migration(
  1315,
  'proactive delivery slots, attempts, receipts and quotas',
  '''
CREATE TABLE proactive_slots (
  slot_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  channel TEXT NOT NULL CHECK(channel IN ('rule_greeting','model_proactive')),
  plan_id TEXT NOT NULL,
  local_day TEXT NOT NULL,
  plan_slot INTEGER NOT NULL CHECK(plan_slot BETWEEN 0 AND 1439),
  nominal_at INTEGER NOT NULL,
  due_at INTEGER NOT NULL,
  valid_until INTEGER NOT NULL CHECK(valid_until>=due_at),
  plan_revision INTEGER NOT NULL CHECK(plan_revision>=0),
  state TEXT NOT NULL CHECK(state IN ('scheduled','claimed','committed','terminal')),
  executor TEXT,
  lease_generation INTEGER NOT NULL DEFAULT 0 CHECK(lease_generation>=0),
  lease_until INTEGER,
  attempt_count INTEGER NOT NULL DEFAULT 0 CHECK(attempt_count>=0),
  quota_reserved INTEGER NOT NULL DEFAULT 0 CHECK(quota_reserved IN (0,1)),
  quota_scopes TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  UNIQUE(owner_id,ai_profile_id,channel,plan_id,local_day,plan_slot)
);
CREATE INDEX proactive_slots_due ON proactive_slots(state,due_at);
CREATE INDEX proactive_slots_lease ON proactive_slots(state,lease_until);
CREATE INDEX proactive_slots_owner_day
  ON proactive_slots(owner_id,ai_profile_id,local_day);

CREATE TABLE proactive_attempts (
  slot_id TEXT NOT NULL REFERENCES proactive_slots(slot_id) ON DELETE CASCADE,
  attempt_no INTEGER NOT NULL CHECK(attempt_no>=1),
  lease_generation INTEGER NOT NULL CHECK(lease_generation>=1),
  request_id TEXT,
  started_at INTEGER NOT NULL,
  call_issued INTEGER NOT NULL DEFAULT 0 CHECK(call_issued IN (0,1)),
  finished_at INTEGER,
  outcome TEXT NOT NULL DEFAULT 'pending' CHECK(outcome IN
    ('pending','generated','empty','invalid','deferred','expired','revoked',
     'superseded','cancelled','quota','budget','model_unavailable','failed',
     'committed')),
  failure_code TEXT,
  followup_ref TEXT,
  sealed_body TEXT,
  body_expires_at INTEGER,
  usage_state TEXT NOT NULL DEFAULT 'none'
    CHECK(usage_state IN ('none','pending','settled','unknown','released')),
  PRIMARY KEY(slot_id,attempt_no)
);
CREATE UNIQUE INDEX proactive_attempts_request
  ON proactive_attempts(request_id) WHERE request_id IS NOT NULL;

CREATE TABLE proactive_receipts (
  slot_id TEXT PRIMARY KEY NOT NULL REFERENCES proactive_slots(slot_id) ON DELETE CASCADE,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  channel TEXT NOT NULL,
  local_day TEXT NOT NULL,
  plan_slot INTEGER NOT NULL,
  client_msg_id TEXT NOT NULL,
  message_id TEXT,
  state TEXT NOT NULL CHECK(state IN
    ('sent','expired','superseded','revoked','cancelled','quota','budget',
     'model_unavailable','failed')),
  reason TEXT,
  created_at INTEGER NOT NULL
);
-- One visible message per logical plan slot, across both proactive channels.
CREATE UNIQUE INDEX proactive_receipts_visible_plan
  ON proactive_receipts(owner_id,ai_profile_id,local_day,plan_slot)
  WHERE state='sent';
CREATE INDEX proactive_receipts_message ON proactive_receipts(message_id);

CREATE TABLE proactive_quotas (
  owner_id TEXT NOT NULL,
  billing_day TEXT NOT NULL,
  scope TEXT NOT NULL CHECK(scope IN ('account','ai','channel')),
  scope_key TEXT NOT NULL DEFAULT '',
  reserved_count INTEGER NOT NULL DEFAULT 0 CHECK(reserved_count>=0),
  sent_count INTEGER NOT NULL DEFAULT 0 CHECK(sent_count>=0),
  last_sent_at INTEGER,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY(owner_id,billing_day,scope,scope_key)
);
''',
);

