/// CR-11 语音信箱预留迁移（creative 域 8xx，号段 813）。
///
/// 转写正文与要点摘要只保存 AES-GCM 密文；`day_key` 由服务端时钟与显式
/// UTC offset 计算，用于同一 owner+AI 的 AI 主动留言自然日限额。
library;

import '../../storage/migrations.dart';

/// 异步语音留言表。音频本体仍由既有附件能力管理，这里只保存附件 id。
const Migration voicemailMigration = Migration(
  813,
  'asynchronous voice mailbox',
  '''
CREATE TABLE voicemail_messages (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  direction TEXT NOT NULL CHECK(direction IN ('ownerToAi', 'aiToOwner')),
  audio_ref TEXT NOT NULL,
  duration_ms INTEGER NOT NULL CHECK(duration_ms > 0),
  utc_offset_minutes INTEGER NOT NULL
    CHECK(utc_offset_minutes BETWEEN -720 AND 840),
  day_key TEXT NOT NULL CHECK(length(day_key) = 10),
  transcript TEXT,
  summary TEXT,
  transcript_status TEXT NOT NULL
    CHECK(transcript_status IN ('pending', 'ok', 'failed')),
  transcript_error TEXT,
  created_at TEXT NOT NULL,
  listened_at TEXT
);
CREATE INDEX voicemail_messages_owner_ai_created
  ON voicemail_messages(owner_account_id, ai_account_id, created_at);
CREATE INDEX voicemail_messages_ai_daily_limit
  ON voicemail_messages(owner_account_id, ai_account_id, direction, day_key);
''',
);
