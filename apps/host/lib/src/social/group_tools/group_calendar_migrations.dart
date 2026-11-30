/// 阶段六群协作工具迁移（M04 号段 322–323）：群待办与群日历。
///
/// 已发布迁移号与 SQL 只追加、不改号。正文类字段（待办标题/备注、日历事件
/// 标题/备注）都由调用方用 `storage.cipher`（AES-GCM）加密后落库；本迁移只
/// 存密文，不存明文正文。时间列统一存 UTC ISO-8601 字符串，本地时区语义由
/// `utc_offset_minutes` 显式携带，不依赖宿主时区。
library;

import '../../storage/migrations.dart';

/// 群待办（322）与群日历事件（323）。
const List<Migration> groupCalendarMigrations = [
  Migration(322, 'group todos', '''
CREATE TABLE group_todos (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  creator_id TEXT NOT NULL,
  title TEXT NOT NULL,
  note TEXT,
  assignee_id TEXT,
  due_at TEXT,
  status TEXT NOT NULL CHECK(status IN ('open','done')),
  completed_by TEXT,
  completed_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX group_todos_conversation ON group_todos(conversation_id, status, created_at);
'''),
  Migration(323, 'group calendar events with optional commitment link', '''
CREATE TABLE group_calendar_events (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  creator_id TEXT NOT NULL,
  title TEXT NOT NULL,
  note TEXT,
  starts_at TEXT NOT NULL,
  ends_at TEXT,
  utc_offset_minutes INTEGER NOT NULL CHECK(utc_offset_minutes BETWEEN -720 AND 840),
  source_commitment_id TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX group_calendar_range ON group_calendar_events(conversation_id, starts_at);
'''),
];