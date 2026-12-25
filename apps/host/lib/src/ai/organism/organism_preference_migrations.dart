/// PR-4B：可撤销 P1 偏好增量、锁定/回退与撤销阻断（迁移 1337）。
///
/// 编号：1336=PR-4A（已合入 main）、1335=PR-3A；1337 已按 GPT 04:26 批准暂占，
/// 提交前已复核 main@a3ed42c60 与并行迁移占号，无冲突。
///
/// * `organism_preference_state`：每实例的人格基线版本、锁定版本、锁与自动生效开关。
/// * `organism_preference_increments`：提议/确认/撤销/回退版本，含改前快照、来源与
///   加密的主人原文；同一字段版本唯一。
/// * `organism_preference_revocations`：主人明确撤销的（字段、来源、值摘要）阻断
///   自动恢复；旧证据重复出现也不得自动恢复。
library;

import '../../storage/migrations.dart';

const Migration organismPreferenceIncrementMigration = Migration(
  1337,
  'revocable P1 preference increments, snapshots, locks and revocation blocks',
  '''
CREATE TABLE organism_preference_state (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  baseline_version INTEGER NOT NULL DEFAULT 1 CHECK(baseline_version >= 1),
  lock_version INTEGER NOT NULL DEFAULT 0 CHECK(lock_version >= 0),
  locked INTEGER NOT NULL DEFAULT 0 CHECK(locked IN (0, 1)),
  auto_enabled INTEGER NOT NULL DEFAULT 0 CHECK(auto_enabled IN (0, 1)),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id)
);

CREATE TABLE organism_preference_increments (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  field_key TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  value_cipher TEXT NOT NULL,
  owner_text_cipher TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('proposed','confirmed','rejected','revoked','superseded','rolled_back','invalidated')),
  version INTEGER NOT NULL CHECK(version >= 1),
  baseline_version INTEGER NOT NULL CHECK(baseline_version >= 1),
  lock_version INTEGER NOT NULL CHECK(lock_version >= 0),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  source_domain TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  source_revision INTEGER NOT NULL CHECK(source_revision >= 0),
  auto_applied INTEGER NOT NULL DEFAULT 0 CHECK(auto_applied IN (0, 1)),
  supersedes_id TEXT,
  snapshot_value_cipher TEXT,
  snapshot_version INTEGER,
  snapshot_increment_id TEXT,
  rollback_of TEXT,
  invalidated_reason TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  confirmed_at TEXT,
  revoked_at TEXT,
  UNIQUE(owner_id, ai_profile_id, field_key, version)
);
CREATE INDEX organism_preference_increments_field
  ON organism_preference_increments(owner_id, ai_profile_id, field_key, version);
CREATE INDEX organism_preference_increments_status
  ON organism_preference_increments(owner_id, ai_profile_id, status);

CREATE TABLE organism_preference_revocations (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  field_key TEXT NOT NULL,
  source_domain TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  value_digest TEXT NOT NULL,
  revoked_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id, field_key, source_domain, stable_source_id, value_digest)
);
''',
);
