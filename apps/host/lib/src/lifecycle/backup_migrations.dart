/// R3/E2 追加迁移（1333）：备份快照/轮转/演练台账、证据外发箱（evidence
/// outbox）、证据检查点、投递墓碑、离开作业表，以及离开/回执的增量列。
///
/// 编号：E1 PR2 占用 1332，本迁移使用下一个空闲号 1333（append-only，不重排）。
/// 全部为增量变更：新表 + 可空/带默认值的列 + 新触发器；不触碰既有用户内容。
///
/// 证据触发器（与源写入同一事务）把删除水位/墓碑、离开、账号停用、设备/刷新
/// 令牌撤销、成功投递回执镜像进 `evidence_outbox`，由独立证据日志同步器搬到
/// `<evidenceDir>/evidence.sqlite`（不在 dataDir、不在任何快照 tar 内）。
///
/// 由 Lead 在 `migration_plan.dart` 注册（本文件只导出列表，不改共享装配）。
library;

import '../storage/migrations.dart';

/// epoch 毫秒的 SQLite 表达式（触发器内使用；证据日志按毫秒记录发生时间）。
const String _nowMs = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";

const List<Migration> backupMigrations = [
  Migration(1333, 'e2 backup ledger evidence outbox and departure jobs', '''
CREATE TABLE backup_snapshots (
  id TEXT PRIMARY KEY NOT NULL,
  created_at TEXT NOT NULL,
  db_sha256 TEXT NOT NULL,
  tar_sha256 TEXT NOT NULL,
  age_sha256 TEXT NOT NULL,
  manifest_json TEXT NOT NULL,
  target TEXT NOT NULL CHECK(target IN ('local','remote')),
  evidence_seq INTEGER NOT NULL CHECK(evidence_seq >= 0),
  state TEXT NOT NULL CHECK(state IN ('created','verified','failed')),
  failure_reason TEXT,
  remote_verified INTEGER NOT NULL DEFAULT 0 CHECK(remote_verified IN (0,1)),
  path TEXT NOT NULL,
  -- 轮转完成（本地+远端副本均已清除）的时间；非空表示已轮转出，不再作为现存快照。
  rotated_at TEXT
);
CREATE INDEX idx_backup_snapshots_created ON backup_snapshots(created_at);
CREATE INDEX idx_backup_snapshots_state ON backup_snapshots(state, created_at);
CREATE INDEX idx_backup_snapshots_live ON backup_snapshots(rotated_at, created_at);

CREATE TABLE backup_rotations (
  id TEXT PRIMARY KEY NOT NULL,
  ran_at TEXT NOT NULL,
  verified_snapshot_id TEXT NOT NULL,
  removed_json TEXT NOT NULL,
  kept_json TEXT NOT NULL,
  departed_purged_json TEXT NOT NULL
);
CREATE INDEX idx_backup_rotations_ran ON backup_rotations(ran_at);

CREATE TABLE backup_drill_runs (
  id TEXT PRIMARY KEY NOT NULL,
  ran_at TEXT NOT NULL,
  snapshot_id TEXT NOT NULL,
  integrity_ok INTEGER NOT NULL CHECK(integrity_ok IN (0,1)),
  foreign_keys_ok INTEGER NOT NULL CHECK(foreign_keys_ok IN (0,1)),
  media_ok INTEGER NOT NULL CHECK(media_ok IN (0,1)),
  replay_ok INTEGER NOT NULL CHECK(replay_ok IN (0,1)),
  state TEXT NOT NULL CHECK(state IN ('passed','failed','pending_verification')),
  report_json TEXT NOT NULL
);
CREATE INDEX idx_backup_drill_runs_ran ON backup_drill_runs(ran_at);

CREATE TABLE evidence_outbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_evidence_outbox_kind ON evidence_outbox(kind, seq);

CREATE TABLE evidence_checkpoint (
  id INTEGER PRIMARY KEY CHECK(id = 1),
  synced_seq INTEGER NOT NULL DEFAULT 0 CHECK(synced_seq >= 0),
  updated_at INTEGER NOT NULL
);
INSERT INTO evidence_checkpoint(id, synced_seq, updated_at) VALUES (1, 0, 0);

CREATE TABLE delivery_tombstones (
  kind TEXT NOT NULL,
  key TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY(kind, key)
);

CREATE TABLE departure_jobs (
  account_id TEXT PRIMARY KEY NOT NULL,
  ai_disposition TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN ('frozen','cleaning','done','failed')),
  cleaned_json TEXT NOT NULL DEFAULT '{}',
  pending_json TEXT NOT NULL DEFAULT '{}',
  failed_json TEXT NOT NULL DEFAULT '{}',
  retention_state TEXT NOT NULL DEFAULT 'pendingRotation',
  receipt_json TEXT,
  failure_reason TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX idx_departure_jobs_state ON departure_jobs(state, updated_at);

ALTER TABLE departure_ledger ADD COLUMN departed_at TEXT;
ALTER TABLE departure_ledger ADD COLUMN rotation_due_at TEXT;
ALTER TABLE departure_ledger ADD COLUMN state TEXT NOT NULL DEFAULT 'done';
ALTER TABLE departure_ledger ADD COLUMN progress_json TEXT NOT NULL DEFAULT '{}';

ALTER TABLE deletion_receipts ADD COLUMN pending_cleanup_json TEXT NOT NULL DEFAULT '{}';
ALTER TABLE deletion_receipts ADD COLUMN failed_json TEXT NOT NULL DEFAULT '{}';
ALTER TABLE deletion_receipts ADD COLUMN retention_state TEXT NOT NULL DEFAULT 'pendingRotation';

-- 旧库回填：已有删除回执的离开记录按回执时间回填离开时间与轮转到期时间。
UPDATE departure_ledger
SET departed_at = (
  SELECT MIN(r.generated_at) FROM deletion_receipts r
  WHERE r.account_id = departure_ledger.account_id
)
WHERE departed_at IS NULL
  AND EXISTS (SELECT 1 FROM deletion_receipts r WHERE r.account_id = departure_ledger.account_id);
UPDATE departure_ledger
SET rotation_due_at = (
  SELECT r.backup_rotation_due_at FROM deletion_receipts r
  WHERE r.account_id = departure_ledger.account_id
  ORDER BY r.generated_at DESC LIMIT 1
)
WHERE rotation_due_at IS NULL
  AND EXISTS (SELECT 1 FROM deletion_receipts r WHERE r.account_id = departure_ledger.account_id);

-- 证据捕获触发器：写在源事务里，任何路径都不会漏记。
CREATE TRIGGER e2_evidence_owner_tombstone
AFTER INSERT ON owner_delete_tombstones
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    CASE NEW.kind
      WHEN 'message' THEN 'message_tombstone'
      WHEN 'memory' THEN 'memory_tombstone'
      ELSE 'owner_tombstone'
    END,
    json_object(
      'owner_id', NEW.owner_id,
      'kind', NEW.kind,
      'item_id', NEW.item_id,
      'scope_key', NEW.scope_key,
      'deleted_at', NEW.deleted_at
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_owner_watermark_insert
AFTER INSERT ON owner_delete_watermarks
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'owner_watermark',
    json_object(
      'owner_id', NEW.owner_id,
      'scope_key', NEW.scope_key,
      'kind', NEW.kind,
      'sequence', NEW.sequence,
      'updated_at', NEW.updated_at
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_owner_watermark_update
AFTER UPDATE ON owner_delete_watermarks
WHEN OLD.sequence IS NOT NEW.sequence OR OLD.updated_at IS NOT NEW.updated_at
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'owner_watermark',
    json_object(
      'owner_id', NEW.owner_id,
      'scope_key', NEW.scope_key,
      'kind', NEW.kind,
      'sequence', NEW.sequence,
      'updated_at', NEW.updated_at
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_seq_deletion
AFTER INSERT ON message_seq_deletions
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'seq_deletion',
    json_object(
      'conversation_id', NEW.conversation_id,
      'seq', NEW.seq,
      'deleted_at', NEW.deleted_at
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_account_departed_receipt
AFTER INSERT ON deletion_receipts
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'account_departed',
    json_object(
      'account_id', NEW.account_id,
      'receipt_id', NEW.id,
      'departed_at', NEW.generated_at,
      'generated_at', NEW.generated_at,
      'ai_disposition', NEW.ai_disposition,
      'rotation_due_at', NEW.backup_rotation_due_at,
      'object_counts', NEW.object_counts,
      'retention_state', NEW.retention_state,
      'pending_cleanup_json', NEW.pending_cleanup_json,
      'failed_json', NEW.failed_json,
      'source', 'receipt'
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_account_departed_ledger
AFTER UPDATE OF departed_at, state ON departure_ledger
WHEN NEW.departed_at IS NOT NULL
  AND (OLD.departed_at IS NOT NEW.departed_at OR OLD.state IS NOT NEW.state)
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'account_departed',
    json_object(
      'account_id', NEW.account_id,
      'departed_at', NEW.departed_at,
      'state', NEW.state,
      'rotation_due_at', NEW.rotation_due_at,
      'source', 'ledger'
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_account_disabled
AFTER UPDATE OF disabled ON account
WHEN NEW.disabled = 1 AND OLD.disabled IS NOT NEW.disabled
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'account_disabled',
    json_object('account_id', NEW.id),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_device_revoked
AFTER DELETE ON device
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'device_revoked',
    json_object('device_id', OLD.id, 'account_id', OLD.account_id),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_refresh_token_revoked
AFTER DELETE ON refresh_token
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'refresh_token_revoked',
    json_object('device_id', OLD.device_id),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_delivery_receipt_proactive
AFTER INSERT ON proactive_receipts
WHEN NEW.state = 'sent'
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'delivery_receipt',
    json_object(
      'kind', 'proactive',
      'slot_id', NEW.slot_id,
      'owner_id', NEW.owner_id,
      'ai_profile_id', NEW.ai_profile_id,
      'channel', NEW.channel,
      'local_day', NEW.local_day,
      'plan_slot', NEW.plan_slot,
      'client_msg_id', NEW.client_msg_id,
      'message_id', NEW.message_id,
      'state', NEW.state,
      'reason', NEW.reason,
      'created_at', NEW.created_at,
      -- 槽位字段随回执一并记录：恢复时若槽位行已被清理，可据此重建/墓碑化。
      'plan_id', (SELECT s.plan_id FROM proactive_slots s WHERE s.slot_id = NEW.slot_id),
      'nominal_at', (SELECT s.nominal_at FROM proactive_slots s WHERE s.slot_id = NEW.slot_id),
      'due_at', (SELECT s.due_at FROM proactive_slots s WHERE s.slot_id = NEW.slot_id),
      'valid_until', (SELECT s.valid_until FROM proactive_slots s WHERE s.slot_id = NEW.slot_id),
      'plan_revision', (SELECT s.plan_revision FROM proactive_slots s WHERE s.slot_id = NEW.slot_id)
    ),
    $_nowMs
  );
END;

CREATE TRIGGER e2_evidence_delivery_receipt_writeback
AFTER INSERT ON agent_writeback_receipts
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'delivery_receipt',
    json_object(
      'kind', 'agent_writeback',
      'operation_key', NEW.operation_key,
      'owner_id', NEW.owner_id,
      'ai_id', NEW.ai_id,
      'conversation_id', NEW.conversation_id,
      'turn_key', NEW.turn_key,
      'part', NEW.part,
      'stable_source_id', NEW.stable_source_id,
      'session_id', NEW.session_id,
      'session_generation', NEW.session_generation,
      'auth_generation', NEW.auth_generation,
      'digest', NEW.digest,
      'message_id', NEW.message_id,
      'message_seq', NEW.message_seq,
      'artifact_id', NEW.artifact_id,
      'artifact_version', NEW.artifact_version,
      'attachment_id', NEW.attachment_id,
      'created_at', NEW.created_at
    ),
    $_nowMs
  );
END;
'''),
];
