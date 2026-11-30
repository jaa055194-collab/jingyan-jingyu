/// 群语音房持久化迁移（编号 720–729，M08 段内追加）。
///
/// 只建本模块自用的表；房内音频从不落盘，这里只保存房间状态、旁听候选
/// 正文（AES-GCM 加密列）与参与者元数据。
library;

import '../storage/migrations.dart';

/// 语音房与旁听候选。
const voiceRoomMigrations = <Migration>[
  Migration(720, 'voice rooms', '''
CREATE TABLE voice_rooms (
  conversation_id TEXT PRIMARY KEY,
  ai_listen INTEGER NOT NULL CHECK(ai_listen IN (0,1)),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
'''),
  Migration(721, 'voice room listen candidates', '''
CREATE TABLE voice_room_candidates (
  id TEXT PRIMARY KEY,
  conversation_id TEXT NOT NULL,
  speaker_account_id TEXT NOT NULL,
  transcript TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('pending','confirmed','discarded')),
  created_at TEXT NOT NULL,
  decided_by TEXT,
  decided_at TEXT
);
CREATE INDEX voice_room_candidates_pending
  ON voice_room_candidates(conversation_id, status, created_at);
'''),
];
