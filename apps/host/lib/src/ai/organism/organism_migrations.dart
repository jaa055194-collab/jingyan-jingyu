/// PR-1 约定事件日志与追问唯一占位（迁移 1331）。
///
/// 编号：main 上 1300–1329 已被占用（见 my_attachments_migrations.dart），
/// task-5 的约定改期占用 1330；本迁移顺延取 1331，只追加、不改号。
///
/// 两张表：
///
/// * `organism_events`：append-only 事件账本。同一实例（owner + ai_profile）
///   内 `(source_domain, stable_source_id, source_revision)` 唯一：重复写入
///   幂等（返回已有事件、不新增行）；同键不同内容 → 由服务层判冲突、不覆盖；
///   迟到旧版本只追加成自己的行，投影按 `source_revision` 取最新，旧版本
///   永远不会覆盖新状态。`instance_seq` 是实例内单调提交序号（同实例唯一），
///   重放按它排序。
/// * `organism_commitment_followups`：每条约定根（rootCommitmentId）最多成功
///   追问一次的唯一占位。主键就是 root id，只挂根、不挂排期代次——改期推进
///   `companion_commitments.schedule_generation` 不会重置它，因此"改期不重新
///   发放追问次数"。它与可见消息、回执、配额结算在同一个投递事务里写入。
library;

import '../../storage/migrations.dart';

/// 约定事件账本与追问唯一占位（PR-1 提交 C）。
const Migration organismMigration = Migration(
  1331,
  'organism events and once-per-root commitment followup placeholder',
  '''
CREATE TABLE organism_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  source_domain TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  source_revision INTEGER NOT NULL CHECK(source_revision >= 0),
  kind TEXT NOT NULL,
  cause_id TEXT,
  occurred_at TEXT NOT NULL,
  received_at TEXT NOT NULL,
  instance_seq INTEGER NOT NULL CHECK(instance_seq >= 1),
  evidence_level TEXT NOT NULL,
  audience TEXT NOT NULL,
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  payload TEXT NOT NULL,
  UNIQUE(owner_id, ai_profile_id, source_domain, stable_source_id,
         source_revision),
  UNIQUE(owner_id, ai_profile_id, instance_seq)
);
CREATE INDEX organism_events_instance
  ON organism_events(owner_id, ai_profile_id, instance_seq, id);
CREATE INDEX organism_events_source
  ON organism_events(owner_id, ai_profile_id, source_domain, stable_source_id);

CREATE TABLE organism_commitment_followups (
  root_commitment_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  schedule_generation INTEGER NOT NULL CHECK(schedule_generation >= 1),
  schedule_id TEXT NOT NULL,
  slot_id TEXT,
  message_id TEXT,
  asked_at TEXT NOT NULL
);
CREATE INDEX organism_commitment_followups_instance
  ON organism_commitment_followups(owner_id, ai_profile_id, asked_at);
''',
);
