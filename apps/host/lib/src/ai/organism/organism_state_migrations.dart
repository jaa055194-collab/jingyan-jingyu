/// 有机体 O6：实例状态头、初始化回执与动作偏好（迁移 1338）。
///
/// 编号：main 上 1300–1337 已被占用（1337=PR-4B `organism_preference_migrations`）。
/// 本迁移顺延取 **1338**，只追加、不改号；提交前已复核 main@69420f0e 与在途 PR
/// （#434/#265/#8 均为历史草稿，无新增迁移）无冲突。DDL 与 `schema_migrations`
/// 行由 `SqliteDatabase.open` 放在同一事务里，失败整段回滚。
///
/// 三张表（排单 L160 与 GPT大人 2026-12-27 13:23 裁决认可）：
///
/// * `ai_state_heads`：每实例（owner_id + ai_profile_id）一行的版本头。
///   `view_rev` 是派生视图版本，`revision` 是行级 CAS 版本，两者分开；
///   `auth_epoch` 是建立该投影时的授权代次（适配 `owner_ai_direct_grants.revision`，
///   无授权=0），`persona_rev` 只计 P0/P1 身份版本（`persona_history` 中
///   initialize/edit/revert/lock 的最大 version，P2 `selfIterate` 心跳不推进），
///   `catalog_rev` 是能力目录版本，`source_cursors` 只记录已提交来源水位。
/// * `ai_instance_init_receipts`：初始化幂等回执，键为
///   `(owner_id, ai_profile_id, request_id)`。同一请求重放返回同一回执，
///   与首次 head 创建在**同一事务**内完成；已存在的实例状态绝不重置。
/// * `ai_action_preferences`：仅承载 O2 新动作（`voice.listen`/`voice.read`/
///   `favorite.read`/`world.sit`）的主人偏好，不复制既有域开关。
///   行带 `revision`（偏好修订，与授权代次分开核验）与 `auth_epoch`（写入时的
///   授权代次）；旧代次的行不再生效，但**不物理删除**（日常撤权保留失效记录）。
///
/// 证据触发器（与 `lifecycle/evidence_outbox.dart` 的 kind 常量逐字一致）：
/// * `organism_grant_revoked`：直连授权失效。既覆盖显式 `revoke`（直接 UPDATE），
///   也覆盖既有 307/505 触发器在 `ai_operator`/`account`/`ai_profile`/
///   `account_blocks` 变更时造成的授权失效——后者不经过 Dart，所以同类证据在
///   源表上各写一份（SQLite 只有 `recursive_triggers=ON` 时才会级联触发，
///   宿主未开启该 PRAGMA；两条路径都写时恢复重放按"只收紧、取最大代次"幂等合并，
///   重复与乱序都不会放宽权限）。
/// * `organism_action_revoked`：同一授权代次内动作偏好收紧（allow→ask/disabled、
///   ask→disabled）。`ai_action_preferences` 的 UPDATE 触发器在偏好变严时记录，
///   因此**任何**写入路径（含恢复重放自身）都留证；旧备份恢复后原 `allow`
///   不得复活。
///
/// payload 只含 id/键/代次/修订/时间，绝不含消息正文、人格文本或凭据。
library;

import '../../storage/migrations.dart';

/// epoch 毫秒的 SQLite 表达式（与 1333 的 `_nowMs` 一致，证据按毫秒记发生时间）。
const String _nowMs =
    "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";

/// 授权失效的证据写入（INSERT...SELECT，源表触发器共用）。
///
/// [predicate] 使用触发器作用域内的 OLD/NEW 与表别名 `r`。代次取
/// `CASE WHEN r.enabled=1 THEN r.revision+1 ELSE r.revision END`：若本触发器先于
/// 307/505 的失效触发器执行，授权行尚未被改写（enabled=1），代次为修订+1；若在其后
/// 执行，授权行已被改写（enabled=0，revision 已 +1），代次直接取当前修订。两种顺序
/// 得到的都是失效后的新代次。
String _grantRevokedSelect(String predicate) =>
    '''
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  SELECT 'organism_grant_revoked',
         json_object(
           'owner_id', r.owner_account_id,
           'ai_profile_id', r.ai_profile_id,
           'auth_epoch', CASE WHEN r.enabled = 1 THEN r.revision + 1 ELSE r.revision END
         ),
         $_nowMs
  FROM owner_ai_direct_grants r
  WHERE $predicate
''';

/// O6 状态头/初始化回执/动作偏好与撤权证据触发器。
final Migration organismStateMigration = Migration(
  1338,
  'organism instance state heads, init receipts, action preferences and revocation evidence',
  '''
-- 缩减/旧 schema 兼容：正常计划里 evidence_outbox 由 1333 创建；若测试或旧库
-- 只跑部分迁移（跳过 1333 但包含 1338），下方证据触发器仍需要该表存在。
-- IF NOT EXISTS 在正常计划中是 no-op（与 1333 的列定义逐字一致）。
CREATE TABLE IF NOT EXISTS evidence_outbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  kind TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_evidence_outbox_kind
  ON evidence_outbox(kind, seq);

CREATE TABLE ai_state_heads (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  view_rev INTEGER NOT NULL DEFAULT 1 CHECK(view_rev >= 1),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  persona_rev INTEGER NOT NULL DEFAULT 0 CHECK(persona_rev >= 0),
  catalog_rev INTEGER NOT NULL DEFAULT 1 CHECK(catalog_rev >= 1),
  source_cursors TEXT NOT NULL DEFAULT '{}',
  revision INTEGER NOT NULL DEFAULT 1 CHECK(revision >= 1),
  init_receipt_id TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id)
);

CREATE TABLE ai_instance_init_receipts (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  request_id TEXT NOT NULL,
  receipt_id TEXT NOT NULL,
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  persona_rev INTEGER NOT NULL CHECK(persona_rev >= 0),
  created INTEGER NOT NULL CHECK(created IN (0,1)),
  as_of TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id, request_id)
);
CREATE INDEX ai_instance_init_receipts_instance
  ON ai_instance_init_receipts(owner_id, ai_profile_id, created_at);

CREATE TABLE ai_action_preferences (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id),
  action_id TEXT NOT NULL,
  scope_id TEXT NOT NULL,
  preference TEXT NOT NULL CHECK(preference IN ('allow','ask','disabled')),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id, action_id, scope_id)
);
CREATE INDEX ai_action_preferences_instance
  ON ai_action_preferences(owner_id, ai_profile_id, auth_epoch);

-- 显式撤权（直接 UPDATE owner_ai_direct_grants 的路径）。
CREATE TRIGGER o6_evidence_grant_revoked
AFTER UPDATE OF enabled, revision ON owner_ai_direct_grants
WHEN NEW.enabled = 0 AND (OLD.enabled <> 0 OR NEW.revision > OLD.revision)
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'organism_grant_revoked',
    json_object(
      'owner_id', NEW.owner_account_id,
      'ai_profile_id', NEW.ai_profile_id,
      'auth_epoch', NEW.revision
    ),
    $_nowMs
  );
END;

-- 307/505 既有触发器导致的授权失效：源表各自留证（不依赖级联触发）。
CREATE TRIGGER o6_evidence_grant_revoked_operator_update
AFTER UPDATE OF operator_id, ai_id ON ai_operator
WHEN OLD.operator_id <> NEW.operator_id OR OLD.ai_id <> NEW.ai_id
BEGIN
${_grantRevokedSelect('r.ai_account_id = OLD.ai_id')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_operator_delete
AFTER DELETE ON ai_operator
BEGIN
${_grantRevokedSelect('r.ai_account_id = OLD.ai_id')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_account_disable
AFTER UPDATE OF disabled, kind ON account
WHEN NEW.disabled = 1 OR OLD.kind <> NEW.kind
BEGIN
${_grantRevokedSelect('r.owner_account_id = OLD.id OR r.ai_account_id = OLD.id')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_profile_update
AFTER UPDATE OF id, account_id ON ai_profile
WHEN OLD.id <> NEW.id OR OLD.account_id <> NEW.account_id
BEGIN
${_grantRevokedSelect('r.ai_profile_id = OLD.id')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_profile_delete
AFTER DELETE ON ai_profile
BEGIN
${_grantRevokedSelect('r.ai_profile_id = OLD.id')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_block_insert
AFTER INSERT ON account_blocks
BEGIN
${_grantRevokedSelect('(r.owner_account_id = NEW.blocker AND r.ai_account_id = NEW.target) OR (r.owner_account_id = NEW.target AND r.ai_account_id = NEW.blocker)')};
END;

CREATE TRIGGER o6_evidence_grant_revoked_block_update
AFTER UPDATE OF blocker, target ON account_blocks
BEGIN
${_grantRevokedSelect('(r.owner_account_id = NEW.blocker AND r.ai_account_id = NEW.target) OR (r.owner_account_id = NEW.target AND r.ai_account_id = NEW.blocker)')};
END;

-- 动作偏好收紧：allow < ask < disabled，只有变严才留证（写宽不是撤权）。
CREATE TRIGGER o6_evidence_action_tightened
AFTER UPDATE OF preference ON ai_action_preferences
WHEN (CASE OLD.preference WHEN 'allow' THEN 0 WHEN 'ask' THEN 1 ELSE 2 END)
   < (CASE NEW.preference WHEN 'allow' THEN 0 WHEN 'ask' THEN 1 ELSE 2 END)
BEGIN
  INSERT INTO evidence_outbox(kind, payload_json, created_at)
  VALUES (
    'organism_action_revoked',
    json_object(
      'owner_id', NEW.owner_id,
      'ai_profile_id', NEW.ai_profile_id,
      'action_id', NEW.action_id,
      'scope_id', NEW.scope_id,
      'preference', NEW.preference,
      'revision', NEW.revision,
      'auth_epoch', NEW.auth_epoch,
      'updated_at', NEW.updated_at
    ),
    $_nowMs
  );
END;
''',
);
