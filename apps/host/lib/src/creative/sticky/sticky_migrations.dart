/// CR-12 便利贴预留迁移（creative 域 8xx，号段 812）。
///
/// 已发布迁移号与 SQL 只追加、不改号。三条表：
/// * `sticky_notes`：候选/确认/清空后的便利贴；正文与 quote 用
///   `storage.cipher`（AES-GCM，AAD 绑定 owner+ai+noteId+字段）加密；
/// * `sticky_note_boards`：owner+AI 维度的全局 board revision（CAS 清空）；
/// * `sticky_note_operations`：一键清空的 clientOperationId 首次响应，
///   重放返回首次结果，绝不静默覆盖其他设备后来新增的内容。
///
/// 观察者只从 `owner_ai_direct_sources` 已证明的 canonical owner-DM 文本
/// 生成候选；本迁移不采集群聊/第三人内容，也不建系统通知表。
library;

import '../../storage/migrations.dart';

/// 便利贴、目标板版本与清空操作幂等记录。
const Migration stickyNoteMigration = Migration(
  812,
  'CR-12 sticky notes, board revisions and clear operations',
  '''
CREATE TABLE sticky_notes (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  conversation_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('todo','promise','link','idea')),
  text TEXT NOT NULL,
  quote TEXT,
  source_message_ids TEXT NOT NULL,
  status TEXT NOT NULL
    CHECK(status IN ('pending','confirmed','rejected','expired','cleared','upgraded')),
  revision INTEGER NOT NULL CHECK(revision >= 1),
  board_revision INTEGER NOT NULL CHECK(board_revision >= 0),
  due_at TEXT,
  utc_offset_minutes INTEGER
    CHECK(utc_offset_minutes IS NULL
      OR utc_offset_minutes BETWEEN -720 AND 840),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  decided_at TEXT,
  proposal_expires_at TEXT,
  upgraded_commitment_id TEXT,
  reminder_delivered_at TEXT,
  UNIQUE(ai_account_id, source_message_ids)
);
CREATE INDEX sticky_notes_board
  ON sticky_notes(owner_account_id, ai_account_id, status, due_at);
CREATE INDEX sticky_notes_source
  ON sticky_notes(ai_account_id, source_message_ids);

CREATE TABLE sticky_note_boards (
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL CHECK(revision >= 0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id, ai_account_id)
);

CREATE TABLE sticky_note_operations (
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  client_operation_id TEXT NOT NULL,
  expected_board_revision INTEGER NOT NULL
    CHECK(expected_board_revision >= 0),
  response_json TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id, ai_account_id, client_operation_id)
);
''',
);
