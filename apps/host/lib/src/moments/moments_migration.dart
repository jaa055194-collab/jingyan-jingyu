import '../storage/migrations.dart';

/// M·朋友圈（FR-26/FR-27）动态域迁移，M04 social 段 310。
///
/// 正文与话题一律以既有 AES-GCM 列加密落库（AAD 绑定作者与实体 id）；
/// `moment_seq` 是一行自增计数器，删除动态不会回收已发出的序号（FR-27）。
const momentsMigration = Migration(
  310,
  'moments feed, topics, likes and comments',
  '''
CREATE TABLE moment_seq (
  id TEXT PRIMARY KEY NOT NULL,
  next_seq INTEGER NOT NULL CHECK(next_seq >= 1)
);
INSERT INTO moment_seq(id, next_seq) VALUES ('moment', 1);
CREATE TABLE moments (
  id TEXT PRIMARY KEY NOT NULL,
  author_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  visibility TEXT NOT NULL CHECK(visibility IN ('self', 'friends', 'all')),
  body TEXT NOT NULL,
  seq INTEGER NOT NULL UNIQUE CHECK(seq >= 1),
  created_at INTEGER NOT NULL
);
CREATE INDEX moments_seq ON moments(seq);
CREATE INDEX moments_author ON moments(author_account_id, seq);
CREATE TABLE moment_topics (
  moment_id TEXT NOT NULL REFERENCES moments(id) ON DELETE CASCADE,
  ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
  topic TEXT NOT NULL,
  PRIMARY KEY(moment_id, ordinal)
);
CREATE TABLE moment_likes (
  moment_id TEXT NOT NULL REFERENCES moments(id) ON DELETE CASCADE,
  account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  created_at INTEGER NOT NULL,
  PRIMARY KEY(moment_id, account_id)
);
CREATE TABLE moment_comments (
  id TEXT PRIMARY KEY NOT NULL,
  moment_id TEXT NOT NULL REFERENCES moments(id) ON DELETE CASCADE,
  author_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  body TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX moment_comments_moment ON moment_comments(moment_id, created_at, id);
''',
);

/// 离线发布幂等键（客户端离线队列重放时携带的 `clientMomentId`）。
///
/// 同一作者 + 同一 `clientMomentId` 最多一行；缺失/为 NULL 的旧行不受唯一
/// 索引约束（SQLite 的 NULL 互不相等），因此旧库升级后行为完全不变。
const momentsIdempotencyMigration = Migration(
  311,
  'moment client idempotency keys',
  '''
ALTER TABLE moments ADD COLUMN client_moment_id TEXT;
CREATE UNIQUE INDEX moments_client_id
  ON moments(author_account_id, client_moment_id)
  WHERE client_moment_id IS NOT NULL;
''',
);

/// AC-12：AI 生成朋友圈只保存附件与生图记录引用；正文与话题仍沿用列加密。
const momentsImageMigration = Migration(
  312,
  'moment generated image attachment',
  '''
ALTER TABLE moments ADD COLUMN attachment_id TEXT;
ALTER TABLE moments ADD COLUMN generation_id TEXT;
ALTER TABLE moments ADD COLUMN generated INTEGER NOT NULL DEFAULT 0;
ALTER TABLE moments ADD COLUMN generated_label TEXT;
''',
);

/// 修复迁移：外部重建的数据库（如按账号裁剪重建时按 `moment_` 前缀跳过
/// 数据表）可能把唯一的 `moment_seq` 计数器行删掉，而 `schema_migrations`
/// 仍记录 310 已应用，原始种子 INSERT 永不重跑；此后每次发布都在
/// `_nextSeq` 抛 StateError（500），客户端离线队列无法排空。按既有动态的
/// 最大 seq 回填计数器，保持单调且不与 UNIQUE 约束冲突；已有行不动。
/// 守卫用无 FROM 的标量子查询形式：WHERE 为假时聚合 SELECT 仍会输出一行，
/// 会让 INSERT 在健康库上撞主键，故不能用聚合列 + WHERE 的写法。
const momentsSeqRepairMigration = Migration(
  313,
  'restore missing moment_seq counter row',
  '''
INSERT INTO moment_seq(id, next_seq)
SELECT 'moment', COALESCE((SELECT MAX(seq) FROM moments), 0) + 1
WHERE NOT EXISTS (SELECT 1 FROM moment_seq WHERE id = 'moment');
''',
);
