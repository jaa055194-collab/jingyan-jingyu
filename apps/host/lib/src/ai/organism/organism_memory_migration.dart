/// PR-3A：长期记忆实体、来源引用、已校验整理版本与检索日志（迁移 1335）。
///
/// 编号：main@0e0e82f7 上 1332=E1、1333=E2、1334 为 G7 PR2 预留；1335 空闲。
/// 推送前须再次复核最新 main 与在途 PR 的占号。
///
/// 纪律（共同稿 v2 §7.8 / GPT 2026-12-25 21:24 裁决）：
/// * 事件账本仍是唯一的 `organism_events`；本迁移只存长期记忆实体、来源引用、
///   已校验整理版本和检索日志，事件里只放 id / 引用 / 元数据，不放正文。
/// * 原文与摘要放在受控存储：正文/摘要用列加密（AES-GCM），来源只存引用。
/// * 删除以 `owner_delete_watermarks` / `owner_delete_tombstones`（kind=memory）
///   为准；本表可被重建，旧备份恢复前先套墓碑。
library;

import '../../storage/migrations.dart';

const Migration organismMemoryMigration = Migration(
  1335,
  'organism long-term memory entities, sources, consolidations and retrieval log',
  '''
CREATE TABLE organism_memories (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN (
    'experience','fact','commitment','decision','stance','relationship','preference')),
  status TEXT NOT NULL CHECK(status IN (
    'pending','active','superseded','retired','rejected','deleted')),
  evidence_level TEXT NOT NULL CHECK(evidence_level IN (
    'owner_confirmed','owner_action','host_decision','host_receipt','model_claim')),
  lossability TEXT NOT NULL CHECK(lossability IN ('volatile','durable','pinned')),
  salience INTEGER NOT NULL CHECK(salience >= 0),
  content_cipher TEXT NOT NULL,
  subject_key TEXT NOT NULL,
  scene_key TEXT NOT NULL,
  valid_from TEXT,
  valid_until TEXT,
  origin TEXT NOT NULL,
  supersedes_id TEXT,
  revision INTEGER NOT NULL CHECK(revision >= 1),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  last_direct_use_at TEXT,
  direct_use_count INTEGER NOT NULL DEFAULT 0 CHECK(direct_use_count >= 0)
);
CREATE INDEX organism_memories_instance
  ON organism_memories(owner_id, ai_profile_id, status, kind);
CREATE INDEX organism_memories_subject
  ON organism_memories(owner_id, ai_profile_id, subject_key, scene_key);

CREATE TABLE organism_memory_sources (
  memory_id TEXT NOT NULL REFERENCES organism_memories(id),
  source_domain TEXT NOT NULL,
  stable_source_id TEXT NOT NULL,
  source_revision INTEGER NOT NULL CHECK(source_revision >= 0),
  evidence_level TEXT NOT NULL,
  audience TEXT NOT NULL,
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  occurred_at TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN ('valid','withdrawn')),
  PRIMARY KEY(memory_id, source_domain, stable_source_id, source_revision)
);
CREATE INDEX organism_memory_sources_source
  ON organism_memory_sources(source_domain, stable_source_id);

CREATE TABLE organism_memory_consolidations (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  status TEXT NOT NULL CHECK(status IN ('validated','invalidated')),
  input_seq INTEGER NOT NULL CHECK(input_seq >= 0),
  input_owner_seq INTEGER NOT NULL CHECK(input_owner_seq >= 0),
  auth_epoch INTEGER NOT NULL CHECK(auth_epoch >= 0),
  summary_cipher TEXT NOT NULL,
  claims_json TEXT NOT NULL,
  sources_json TEXT NOT NULL,
  created_at TEXT NOT NULL,
  supersedes_id TEXT,
  UNIQUE(owner_id, ai_profile_id, version)
);
CREATE INDEX organism_memory_consolidations_instance
  ON organism_memory_consolidations(owner_id, ai_profile_id, version);

CREATE TABLE organism_memory_retrieval_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  request_key TEXT NOT NULL,
  outcome TEXT NOT NULL CHECK(outcome IN (
    'injected','no_evidence','forbidden','temporarily_unavailable')),
  injected_ids TEXT NOT NULL,
  query_digest TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(owner_id, ai_profile_id, request_key)
);
''',
);
