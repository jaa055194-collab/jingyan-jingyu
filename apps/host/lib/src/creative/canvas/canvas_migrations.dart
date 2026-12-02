/// CR-01 灵魂画布迁移（creative 域 804）。
///
/// 会话保存 owner 与其 AI 的归属快照及下一服务端 seq；笔画正文只存密文，
/// clientStrokeId 在会话内唯一；导出表只保存清单与共创标注，不保存图片字节。
library;

import '../../storage/migrations.dart';

/// 灵魂画布会话、幂等笔画与导出清单。
const Migration canvasMigration = Migration(
  804,
  'CR-01 soul canvas sessions and strokes',
  '''
CREATE TABLE canvas_sessions (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  conversation_id TEXT,
  participation TEXT NOT NULL DEFAULT 'off'
    CHECK(participation IN ('perStroke','turn','off')),
  next_seq INTEGER NOT NULL DEFAULT 1 CHECK(next_seq >= 1),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  CHECK(owner_account_id <> ai_account_id)
);
CREATE INDEX canvas_sessions_owner ON canvas_sessions(owner_account_id, created_at);
CREATE INDEX canvas_sessions_ai ON canvas_sessions(ai_account_id);

CREATE TABLE canvas_strokes (
  id TEXT PRIMARY KEY NOT NULL,
  session_id TEXT NOT NULL REFERENCES canvas_sessions(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL CHECK(seq >= 1),
  actor_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  client_stroke_id TEXT NOT NULL,
  content TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(session_id, seq),
  UNIQUE(session_id, client_stroke_id)
);

CREATE TABLE canvas_exports (
  id TEXT PRIMARY KEY NOT NULL,
  session_id TEXT NOT NULL REFERENCES canvas_sessions(id) ON DELETE CASCADE,
  co_created INTEGER NOT NULL CHECK(co_created = 1),
  watermark_text TEXT NOT NULL CHECK(watermark_text = '共创'),
  stroke_count INTEGER NOT NULL CHECK(stroke_count >= 0),
  exported_at TEXT NOT NULL
);
CREATE INDEX canvas_exports_session ON canvas_exports(session_id, exported_at);
''',
);
