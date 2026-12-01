/// CR-05 双人小剧场迁移（creative 域 8xx，固定号 806）。
///
/// 所有正文列由服务用 AES-GCM 加密；存档 snapshot 加密保存回合快照。
/// 这些表与人格卡、正式记忆、消息及朋友圈表无外键和写入联动。
library;

import '../../storage/migrations.dart';

const Migration theaterMigration = Migration(
  806,
  'theater scripts sessions saves highlights and display-only style presets',
  '''
CREATE TABLE theater_scripts (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  world_book TEXT NOT NULL,
  background TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX theater_scripts_owner
  ON theater_scripts(owner_account_id, created_at);

CREATE TABLE theater_sessions (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  script_id TEXT NOT NULL REFERENCES theater_scripts(id) ON DELETE CASCADE,
  current_turn INTEGER NOT NULL CHECK(current_turn >= 0),
  branch_revision INTEGER NOT NULL DEFAULT 0 CHECK(branch_revision >= 0),
  current_save_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX theater_sessions_owner
  ON theater_sessions(owner_account_id, updated_at);
CREATE INDEX theater_sessions_script ON theater_sessions(script_id);

CREATE TABLE theater_turns (
  id TEXT PRIMARY KEY NOT NULL,
  session_id TEXT NOT NULL REFERENCES theater_sessions(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  sequence INTEGER NOT NULL CHECK(sequence > 0),
  user_input TEXT NOT NULL,
  narration TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(session_id, sequence)
);
CREATE INDEX theater_turns_session
  ON theater_turns(session_id, sequence);

CREATE TABLE theater_saves (
  id TEXT PRIMARY KEY NOT NULL,
  session_id TEXT NOT NULL REFERENCES theater_sessions(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  turn_sequence INTEGER NOT NULL CHECK(turn_sequence >= 0),
  snapshot TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX theater_saves_session
  ON theater_saves(session_id, created_at);

CREATE TABLE theater_highlights (
  id TEXT PRIMARY KEY NOT NULL,
  session_id TEXT NOT NULL REFERENCES theater_sessions(id) ON DELETE CASCADE,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  content TEXT NOT NULL,
  generated INTEGER NOT NULL CHECK(generated = 1),
  annotation TEXT NOT NULL,
  watermark TEXT NOT NULL,
  turn_count INTEGER NOT NULL CHECK(turn_count > 0),
  created_at TEXT NOT NULL
);
CREATE INDEX theater_highlights_session
  ON theater_highlights(session_id, created_at);

CREATE TABLE theater_style_presets (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  content TEXT NOT NULL,
  status TEXT NOT NULL
    CHECK(status IN ('pendingReview', 'approved', 'rejected')),
  created_at TEXT NOT NULL,
  reviewed_at TEXT
);
CREATE INDEX theater_style_presets_owner
  ON theater_style_presets(owner_account_id, created_at);
''',
);
