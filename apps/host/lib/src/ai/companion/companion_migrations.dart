/// 阶段二「记忆与陪伴」预留迁移（M06 号段，612；610/611 已由阶段一使用）。
///
/// 已发布迁移号与 SQL 只追加、不改号。本迁移一次建齐四个子域的持久化结构：
///
/// * `companion_about_me` / `companion_about_me_history` /
///   `companion_profile_proposals`：关于我档案、带历史的可回滚变更、AI 提议
///   （FR-51、FR-56）。
/// * `companion_diary_entries` / `companion_diary_share_offers`：AI 日记与
///   「她同意让你看」的分享提议（FR-52、FR-56）。
/// * `companion_commitments` / `companion_commitment_reminders`：约定与日程候选、
///   确认状态机、提醒投递位点（FR-53）。
///
/// 所有正文类字段（档案 JSON、日记正文、约定标题/备注/原文引用、提议内容/原因）
/// 都由调用方用 `storage.cipher`（AES-GCM）加密后落库；本迁移不存明文正文。
library;

import '../../storage/migrations.dart';

/// 关于我、AI 日记、约定日程与统一提议收件箱。
const Migration companionMigration = Migration(
  612,
  'memory companion: about-me profile, diary, commitments and proposal inbox',
  '''
CREATE TABLE companion_about_me (
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL,
  profile TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (ai_account_id, owner_account_id)
);

CREATE TABLE companion_about_me_history (
  id TEXT PRIMARY KEY NOT NULL,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL,
  actor TEXT NOT NULL CHECK(actor IN ('owner','ai_proposal','rollback')),
  changes TEXT NOT NULL,
  profile TEXT NOT NULL,
  reason TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX companion_about_me_history_ai
  ON companion_about_me_history(ai_account_id, owner_account_id, revision);

CREATE TABLE companion_profile_proposals (
  id TEXT PRIMARY KEY NOT NULL,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  base_revision INTEGER NOT NULL,
  changes TEXT NOT NULL,
  reason TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('pending','approved','rejected','expired')),
  created_at TEXT NOT NULL,
  decided_at TEXT,
  expires_at TEXT NOT NULL
);
CREATE INDEX companion_profile_proposals_pending
  ON companion_profile_proposals(ai_account_id, owner_account_id, status, expires_at);

CREATE TABLE companion_diary_entries (
  id TEXT PRIMARY KEY NOT NULL,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  diary_day TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('written','skipped')),
  content TEXT,
  skipped_reason TEXT,
  visibility TEXT NOT NULL CHECK(visibility IN ('private','owner_visible')),
  visible_at TEXT,
  created_at TEXT NOT NULL,
  UNIQUE(ai_account_id, owner_account_id, diary_day)
);

CREATE TABLE companion_diary_share_offers (
  id TEXT PRIMARY KEY NOT NULL,
  entry_id TEXT NOT NULL REFERENCES companion_diary_entries(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  status TEXT NOT NULL CHECK(status IN ('pending','approved','rejected','expired')),
  created_at TEXT NOT NULL,
  decided_at TEXT,
  expires_at TEXT NOT NULL,
  UNIQUE(entry_id)
);

CREATE TABLE companion_commitments (
  id TEXT PRIMARY KEY NOT NULL,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  detail TEXT,
  starts_at TEXT NOT NULL,
  ends_at TEXT,
  utc_offset_minutes INTEGER NOT NULL
    CHECK(utc_offset_minutes BETWEEN -720 AND 840),
  status TEXT NOT NULL
    CHECK(status IN ('candidate','confirmed','cancelled','completed')),
  evidence_level TEXT NOT NULL CHECK(evidence_level IN ('user_stated','model_claim')),
  source TEXT NOT NULL CHECK(source IN ('owner_manual','chat_rule','model_extract')),
  confidence INTEGER NOT NULL CHECK(confidence BETWEEN 0 AND 100),
  quote TEXT,
  source_message_ids TEXT NOT NULL,
  dedupe_key TEXT NOT NULL,
  reminder_offsets_minutes TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  decided_at TEXT,
  completed_at TEXT,
  candidate_expires_at TEXT,
  UNIQUE(ai_account_id, owner_account_id, dedupe_key)
);
CREATE INDEX companion_commitments_list
  ON companion_commitments(ai_account_id, owner_account_id, status, starts_at);

CREATE TABLE companion_commitment_reminders (
  commitment_id TEXT NOT NULL
    REFERENCES companion_commitments(id) ON DELETE CASCADE,
  reminder_kind TEXT NOT NULL
    CHECK(reminder_kind IN ('three_days_before','same_day')),
  due_at TEXT NOT NULL,
  delivered_at TEXT,
  PRIMARY KEY(commitment_id, reminder_kind)
);
''',
);

/// AC-12：日记配图只记录生成结果与附件引用，正文加密方式不变。
/// 613/614/617/618 已被 persona/model/life 迁移占用，本切片使用 620/621。
const companionDiaryIllustrationMigration = Migration(
  620,
  'companion diary illustration references',
  '''
ALTER TABLE companion_diary_entries ADD COLUMN attachment_id TEXT;
ALTER TABLE companion_diary_entries ADD COLUMN generation_id TEXT;
''',
);

/// AC-12：生图审批收件箱。title/detail/payload 都由服务层 AES-GCM 加密落库；
/// 同一生成结果最多只能有一条 pending 审批。
const companionImageApprovalsMigration = Migration(
  621,
  'companion image approval inbox',
  '''
CREATE TABLE companion_image_approvals (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  generation_id TEXT NOT NULL,
  scene TEXT NOT NULL,
  target_kind TEXT NOT NULL CHECK(target_kind IN ('diary','moment')),
  target_id TEXT,
  title TEXT NOT NULL,
  detail TEXT,
  payload TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('pending','approved','rejected','expired')),
  created_at TEXT NOT NULL,
  decided_at TEXT,
  expires_at TEXT NOT NULL
);
CREATE INDEX companion_image_approvals_pending
  ON companion_image_approvals(ai_account_id, owner_account_id, status, expires_at);
CREATE UNIQUE INDEX companion_image_approvals_pending_generation
  ON companion_image_approvals(generation_id)
  WHERE status = 'pending';
''',
);
