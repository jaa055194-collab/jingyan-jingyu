/// PR-4A：普通主动由头的投递唯一占位、丢弃审计与回执（迁移 1336）。
///
/// 编号：1335=PR-3A、1334=G7 PR2（已占）；1336 空闲。
///
/// * `organism_proactive_attempts`：一次生成/投递尝试。`status='delivered'` 的
///   `(owner_id, ai_profile_id, reason_key)` 部分唯一索引保证同一进展最多一条
///   普通主动；`discarded` 允许任意条（审计/释放预占，不阻断后续合法投递）。
/// * `organism_proactive_receipts`：投递回执，`(attempt_id, receipt_id)` 唯一，
///   重复回执幂等。
library;

import '../../storage/migrations.dart';

const Migration organismProactiveReasonMigration = Migration(
  1336,
  'proactive reason delivery attempts, unique placeholder and receipts',
  '''
CREATE TABLE organism_proactive_attempts (
  attempt_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('commitment_followup','open_item','memory')),
  reason_key TEXT NOT NULL,
  source_domain TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  source_revision INTEGER NOT NULL CHECK(source_revision >= 0),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  status TEXT NOT NULL CHECK(status IN ('delivered','discarded')),
  message_id TEXT,
  reason_code TEXT,
  settings_revision INTEGER NOT NULL DEFAULT 0,
  persona_version INTEGER NOT NULL DEFAULT 0,
  model_usage_json TEXT NOT NULL DEFAULT '{}',
  generated_at TEXT NOT NULL,
  delivered_at TEXT,
  receipt_id TEXT
);
CREATE UNIQUE INDEX organism_proactive_attempt_delivered_once
  ON organism_proactive_attempts(owner_id, ai_profile_id, reason_key)
  WHERE status = 'delivered';
CREATE INDEX organism_proactive_attempt_instance_time
  ON organism_proactive_attempts(owner_id, ai_profile_id, delivered_at);
CREATE INDEX organism_proactive_attempt_source
  ON organism_proactive_attempts(owner_id, ai_profile_id, source_domain, stable_source_id);

CREATE TABLE organism_proactive_receipts (
  attempt_id TEXT NOT NULL REFERENCES organism_proactive_attempts(attempt_id),
  receipt_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  received_at TEXT NOT NULL,
  PRIMARY KEY(attempt_id, receipt_id)
);
CREATE INDEX organism_proactive_receipts_kind
  ON organism_proactive_receipts(kind, received_at);
''',
);
