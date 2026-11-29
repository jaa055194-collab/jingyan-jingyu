/// CR-06 共同目标（每日习惯打卡）预留迁移（creative 域 8xx，号段 811）。
///
/// 已发布迁移号与 SQL 只追加、不改号。目标标题/备注与打卡备注都是正文类字段，
/// 由 `storage.cipher`（AES-GCM）加密后落库；`goal_checks` 以服务端计算出的
/// `check_day` 与 `goal_id` 组成主键，保证同一自然日只记一次。
library;

import '../../storage/migrations.dart';

/// 目标与打卡记录表。
///
/// * `owner_account_id`：管理该目标的人类（唯一权限主体）；
/// * `subject_account_id`：目标所属者——该人类本人，或经 `ai_operator` 归属且
///   未停用的 AI 账号；
/// * `cadence`：本片只支持 `daily`，表上先留 CHECK 约束；
/// * `utc_offset_minutes`：创建时显式提交的时区偏移（-720..840），服务端只按
///   它计算 `check_day`，不推断宿主或客户端时区。
const Migration goalMigration = Migration(
  811,
  'shared goals and daily checks',
  '''
CREATE TABLE goals (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  subject_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  cadence TEXT NOT NULL CHECK(cadence IN ('daily')),
  utc_offset_minutes INTEGER NOT NULL
    CHECK(utc_offset_minutes BETWEEN -720 AND 840),
  title TEXT NOT NULL,
  note TEXT,
  created_at TEXT NOT NULL,
  archived_at TEXT
);
CREATE INDEX goals_owner ON goals(owner_account_id);
CREATE INDEX goals_subject ON goals(subject_account_id);
CREATE TABLE goal_checks (
  goal_id TEXT NOT NULL REFERENCES goals(id) ON DELETE CASCADE,
  check_day TEXT NOT NULL,
  checked_at TEXT NOT NULL,
  note TEXT,
  PRIMARY KEY(goal_id, check_day)
);
CREATE INDEX goal_checks_day ON goal_checks(goal_id, check_day);
''',
);
