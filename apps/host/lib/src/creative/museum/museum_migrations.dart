/// CR-10 记忆博物馆预留迁移（creative 域 8xx，号段 809）。
///
/// 配文由 `ColumnCipher` 加密。`source_ref/source_confirmed` 仅保存来源引用与
/// 可信调用方声明；宿主尚无生产记忆/相册授权源，本迁移不代表已核验来源授权。
library;

import '../../storage/migrations.dart';

/// 博物馆展品、审批上墙、隐私与撤下状态。
const Migration museumMigration = Migration(
  809,
  'memory museum exhibits approval privacy and removal',
  '''
CREATE TABLE museum_exhibits (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  source_kind TEXT NOT NULL CHECK(source_kind IN ('memory','album','moment')),
  source_id TEXT NOT NULL,
  source_ref TEXT NOT NULL,
  source_confirmed INTEGER NOT NULL CHECK(source_confirmed IN (0,1)),
  proposed_by TEXT NOT NULL CHECK(proposed_by IN ('ai','owner')),
  caption TEXT NOT NULL,
  privacy TEXT NOT NULL CHECK(privacy IN ('ownerOnly','both')),
  status TEXT NOT NULL CHECK(status IN ('proposed','onWall','removed')),
  created_at TEXT NOT NULL,
  approved_at TEXT,
  removed_at TEXT,
  CHECK(status <> 'proposed' OR
    (approved_at IS NULL AND removed_at IS NULL)),
  CHECK(status <> 'onWall' OR
    (approved_at IS NOT NULL AND removed_at IS NULL)),
  CHECK(status <> 'removed' OR
    (approved_at IS NOT NULL AND removed_at IS NOT NULL))
);
CREATE INDEX museum_exhibits_pair
  ON museum_exhibits(owner_account_id,ai_account_id,created_at);
CREATE INDEX museum_exhibits_wall
  ON museum_exhibits(owner_account_id,ai_account_id,status,privacy);
''',
);
