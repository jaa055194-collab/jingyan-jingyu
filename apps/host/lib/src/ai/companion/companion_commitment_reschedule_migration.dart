/// PR-1 约定改期（`reschedule`）所需的追加迁移（1330）。
///
/// 编号：main 上 1300–1329 已被占用（A1 1312、M2 1313、agent/G5 1314–1316、
/// W5 1317–1319、T4 1320、D2 1321–1322、N2 1323–1325、A4-1 1326、A4-2 1327、
/// A3 1329），本迁移顺延取 1330；只追加、不改号。
///
/// 变更内容（全部是"排期代次"落地所需的最小结构）：
///
/// * `companion_commitments` 增加 `revision`（乐观并发/CAS）与
///   `schedule_generation`（当前有效排期代次，初始 1）。
/// * 新增 `companion_commitment_schedules`：每次改期产生一条新排期实例
///   （新 `id` + 新 `generation`），旧排期标记 `superseded`；约定根 id 不变。
///   已有数据回填为代次 1（`id = <commitmentId>-g1`、状态 `active`）。
/// * `companion_commitment_reminders` 重建为以
///   `(commitment_id, schedule_generation, reminder_kind)` 为主键：旧代次提醒
///   保留为历史但不再展示/可确认，迟到回执无法误确认新代次提醒。
///   已有提醒回填为代次 1，`delivered_at` 原样保留。
/// * 新增 `companion_commitment_commands`：稳定命令 ID 的幂等账本。只存
///   非敏感的结果标量（id/代次/修订号/时间），不存标题等正文；正文仍只在
///   `companion_commitments` 的加密列里。
///
/// 迁移由 `SqliteDatabase.open` 按版本号在单事务内执行、按 `schema_migrations`
/// 去重，因此对已升级库重复启动不会重跑；对 1329 及更早的旧库可安全升级。
library;

import '../../storage/migrations.dart';

/// 约定改期：排期代次、幂等命令账本与按代次隔离的提醒主键。
const Migration companionCommitmentRescheduleMigration = Migration(
  1330,
  'companion commitment schedule generations, reschedule commands and '
      'generation-scoped reminders',
  '''
ALTER TABLE companion_commitments
  ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;
ALTER TABLE companion_commitments
  ADD COLUMN schedule_generation INTEGER NOT NULL DEFAULT 1;

CREATE TABLE companion_commitment_schedules (
  id TEXT PRIMARY KEY NOT NULL,
  commitment_id TEXT NOT NULL
    REFERENCES companion_commitments(id) ON DELETE CASCADE,
  generation INTEGER NOT NULL CHECK(generation >= 1),
  starts_at TEXT NOT NULL,
  ends_at TEXT,
  utc_offset_minutes INTEGER NOT NULL
    CHECK(utc_offset_minutes BETWEEN -720 AND 840),
  status TEXT NOT NULL CHECK(status IN ('active','superseded')),
  created_at TEXT NOT NULL,
  superseded_at TEXT,
  UNIQUE(commitment_id, generation)
);
CREATE INDEX companion_commitment_schedules_active
  ON companion_commitment_schedules(commitment_id, status);

INSERT INTO companion_commitment_schedules
  (id, commitment_id, generation, starts_at, ends_at, utc_offset_minutes,
   status, created_at, superseded_at)
SELECT id || '-g1', id, 1, starts_at, ends_at, utc_offset_minutes,
       'active', created_at, NULL
FROM companion_commitments;

ALTER TABLE companion_commitment_reminders
  RENAME TO companion_commitment_reminders_legacy_1330;

CREATE TABLE companion_commitment_reminders (
  commitment_id TEXT NOT NULL
    REFERENCES companion_commitments(id) ON DELETE CASCADE,
  schedule_generation INTEGER NOT NULL CHECK(schedule_generation >= 1),
  reminder_kind TEXT NOT NULL
    CHECK(reminder_kind IN ('three_days_before','same_day')),
  due_at TEXT NOT NULL,
  delivered_at TEXT,
  PRIMARY KEY(commitment_id, schedule_generation, reminder_kind)
);

INSERT INTO companion_commitment_reminders
  (commitment_id, schedule_generation, reminder_kind, due_at, delivered_at)
SELECT commitment_id, 1, reminder_kind, due_at, delivered_at
FROM companion_commitment_reminders_legacy_1330;

DROP TABLE companion_commitment_reminders_legacy_1330;

CREATE TABLE companion_commitment_commands (
  command_id TEXT PRIMARY KEY NOT NULL,
  commitment_id TEXT NOT NULL
    REFERENCES companion_commitments(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  command_kind TEXT NOT NULL CHECK(command_kind IN ('reschedule')),
  result TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX companion_commitment_commands_commitment
  ON companion_commitment_commands(commitment_id, created_at);
''',
);
