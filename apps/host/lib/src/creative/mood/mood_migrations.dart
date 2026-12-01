/// CR-04 情绪天气迁移（creative 域 805）。
///
/// 天气是可枚举状态而非自由正文，源只区分 manual/inferred/life_engine；
/// 关怀事件按 owner+AI+自然日唯一，从数据库层保证每日最多一条。
library;

import '../../storage/migrations.dart';

/// 双方每日天气、设置与关怀意图事件。
const Migration moodMigration = Migration(
  805,
  'mood weather settings entries and care intents',
  '''
CREATE TABLE mood_settings (
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),
  allow_inferred INTEGER NOT NULL CHECK(allow_inferred IN (0,1)),
  allow_care INTEGER NOT NULL CHECK(allow_care IN (0,1)),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id, ai_account_id)
);
CREATE TABLE mood_entries (
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  day_key TEXT NOT NULL CHECK(length(day_key) = 10),
  subject TEXT NOT NULL CHECK(subject IN ('owner','ai')),
  weather TEXT NOT NULL
    CHECK(weather IN ('sunny','cloudy','rainy','stormy','snowy','windy')),
  source TEXT NOT NULL
    CHECK(source IN ('manual','inferred','life_engine')),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id, ai_account_id, day_key, subject)
);
CREATE INDEX mood_entries_care
  ON mood_entries(owner_account_id,ai_account_id,subject,day_key);
CREATE TABLE mood_care_events (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  day_key TEXT NOT NULL CHECK(length(day_key) = 10),
  created_at TEXT NOT NULL,
  UNIQUE(owner_account_id,ai_account_id,day_key)
);
CREATE INDEX mood_care_events_day
  ON mood_care_events(owner_account_id,ai_account_id,day_key);
''',
);
