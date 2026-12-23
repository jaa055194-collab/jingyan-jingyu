/// R3/A4-2 追加迁移（1327）：对象生命周期、持有、回收权与删除回执。
///
/// 编号避开 A3 1314、A4-1 1326、T3 1317–1318、T4 1320、D2 1321–1322、
/// N2 1323–1325。到期/回收状态放在独立 `attachment_lifecycle` 表，不改 A1
/// `content_refs.state` 的 CHECK 约束；A1 通过
/// `ContentReferenceService.lifecycleGate` 端口读取。
library;

import '../storage/migrations.dart';

const List<Migration> reclaimMigrations = [
  Migration(1327, 'attachment lifecycle holds claims and reclaim receipts', '''
CREATE TABLE attachment_lifecycle (
  attachment_id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN
    ('active','expired','pending_reclaim','deleting','deleted')),
  expires_at TEXT,
  reminded_at TEXT,
  reason TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX attachment_lifecycle_state
  ON attachment_lifecycle(state, updated_at);
CREATE INDEX attachment_lifecycle_owner
  ON attachment_lifecycle(owner_account_id, state);

CREATE TABLE reclaim_holds (
  hold_id TEXT PRIMARY KEY NOT NULL,
  attachment_id TEXT NOT NULL,
  holder_kind TEXT NOT NULL CHECK(holder_kind IN
    ('upload','download','export','generation')),
  holder_id TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(attachment_id, holder_kind, holder_id)
);
CREATE INDEX reclaim_holds_attachment
  ON reclaim_holds(attachment_id, expires_at);

CREATE TABLE reclaim_claims (
  attachment_id TEXT PRIMARY KEY NOT NULL,
  claim_token TEXT NOT NULL,
  generation INTEGER NOT NULL DEFAULT 1,
  status TEXT NOT NULL CHECK(status IN ('deleting','deleted')),
  claimed_at TEXT NOT NULL,
  lease_expires_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE reclaim_receipts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  attachment_id TEXT NOT NULL UNIQUE,
  owner_account_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  bytes INTEGER NOT NULL CHECK(bytes >= 0),
  reason TEXT NOT NULL,
  claim_token TEXT NOT NULL,
  file_deleted INTEGER NOT NULL CHECK(file_deleted IN (0,1)),
  created_at TEXT NOT NULL
);
CREATE INDEX reclaim_receipts_owner ON reclaim_receipts(owner_account_id, id);
'''),
];
