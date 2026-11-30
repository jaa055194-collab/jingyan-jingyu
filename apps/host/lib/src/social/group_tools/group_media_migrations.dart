/// 阶段六群媒体迁移（M04 号段 330–331）：群相册与群文件。
///
/// 已发布迁移号与 SQL 只追加、不改号。说明（相册说明、文件名）由调用方用
/// `storage.cipher`（AES-GCM）加密后落库；本迁移只存密文，不存明文正文。
/// 附件本体沿用既有宿主明文磁盘存储（`attachments` 索引 + `{mediaDir}` 文件），
/// 时间列统一存 UTC ISO-8601 字符串，可与 `social_members.joined_at`
/// 换算出的定宽 ISO 字符串做字典序比较（历史边界）。
library;

import '../../storage/migrations.dart';

/// 群相册条目（330）与群文件登记（331）。
///
/// 两个表都按 `(conversation_id, attachment_id)` 唯一：同一会话里的同一个附件
/// 只能登记一次；删除条目时由服务层一并删除附件索引与文件。
const List<Migration> groupMediaMigrations = [
  Migration(330, 'group album items', '''
CREATE TABLE group_album_items (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  uploader_id TEXT NOT NULL,
  attachment_id TEXT NOT NULL,
  caption TEXT,
  created_at TEXT NOT NULL,
  UNIQUE(conversation_id, attachment_id)
);
CREATE INDEX group_album_conversation ON group_album_items(conversation_id, created_at);
'''),
  Migration(331, 'group files', '''
CREATE TABLE group_files (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  uploader_id TEXT NOT NULL,
  attachment_id TEXT NOT NULL,
  name TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(conversation_id, attachment_id)
);
CREATE INDEX group_files_conversation ON group_files(conversation_id, created_at);
'''),
];
