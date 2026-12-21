/// R3/A4 追加迁移（1317–1319）。
///
/// 与 `lifecycleMigrations`（1200–1299 基线）分开登记，避免破坏既有版本号段
/// 契约；由 `defaultMigrationPlan()` 追加。编号避开 A1 1312、M2 1313、
/// T4 1320、D2 1321–1322、N2 1323–1325；A3 使用 1314–1316。
library;

import '../storage/migrations.dart';

/// A4-1：上传预占、兼容直接用量、阈值告警与上传完成回执。
const List<Migration> quotaMigrations = [
  Migration(1317, 'quota reservations alerts and upload receipts', '''
CREATE TABLE quota_reservations (
  owner_account_id TEXT NOT NULL,
  upload_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('video','voice','file','image','text','live2d')),
  reserved_bytes INTEGER NOT NULL CHECK(reserved_bytes >= 0),
  status TEXT NOT NULL CHECK(status IN ('reserved','settled','released')),
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  settled_attachment_id TEXT,
  settled_at TEXT,
  PRIMARY KEY(owner_account_id, upload_id)
);
CREATE INDEX quota_reservations_owner_status
  ON quota_reservations(owner_account_id, status, expires_at);
CREATE UNIQUE INDEX quota_reservations_settled_object
  ON quota_reservations(owner_account_id, settled_attachment_id)
  WHERE settled_attachment_id IS NOT NULL;

CREATE TABLE quota_direct_usage (
  owner_account_id TEXT NOT NULL,
  usage_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  bytes INTEGER NOT NULL CHECK(bytes >= 0),
  created_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id, usage_id)
);

CREATE TABLE quota_alerts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_account_id TEXT NOT NULL,
  threshold TEXT NOT NULL CHECK(threshold IN ('warning_80','full_100')),
  used_bytes INTEGER NOT NULL CHECK(used_bytes >= 0),
  reserved_bytes INTEGER NOT NULL CHECK(reserved_bytes >= 0),
  quota_bytes INTEGER NOT NULL CHECK(quota_bytes > 0),
  created_at TEXT NOT NULL
);
CREATE INDEX quota_alerts_owner ON quota_alerts(owner_account_id, id);

CREATE TABLE quota_alert_state (
  owner_account_id TEXT PRIMARY KEY NOT NULL,
  above_warning INTEGER NOT NULL DEFAULT 0 CHECK(above_warning IN (0,1)),
  above_full INTEGER NOT NULL DEFAULT 0 CHECK(above_full IN (0,1)),
  updated_at TEXT NOT NULL
);
'''),
];
