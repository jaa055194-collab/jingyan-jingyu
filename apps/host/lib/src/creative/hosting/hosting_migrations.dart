/// CR-08 AI 群主持人迁移（creative 域 807）。
///
/// 设置复用既有 group_ai_settings（303），本片只拥有主持意图记录表。
/// 记录没有生成文案或自由正文，只有行为枚举、@ 标记、服务端日界与时间。
library;

import '../../storage/migrations.dart';

/// 主持行为意图记录；真实发言仍属于既有群 AI 触发链。
const Migration hostingMigration = Migration(
  807,
  'AI group hosting intent records',
  '''
CREATE TABLE hosting_action_records (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL
    REFERENCES social_conversations(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  action_type TEXT NOT NULL CHECK(action_type IN
    ('daily_topic','icebreaker_question','organize_poll',
     'chain_reminder','group_highlights')),
  mentioned INTEGER NOT NULL CHECK(mentioned IN (0,1)),
  day_key TEXT NOT NULL CHECK(length(day_key) = 10),
  status TEXT NOT NULL CHECK(status IN ('intent_recorded')),
  created_at TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL
);
CREATE INDEX hosting_records_owner_day
  ON hosting_action_records(conversation_id,ai_account_id,day_key);
CREATE INDEX hosting_records_interval
  ON hosting_action_records(conversation_id,ai_account_id,created_at_ms);
''',
);
