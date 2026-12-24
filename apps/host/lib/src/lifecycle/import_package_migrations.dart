/// R3/E1 PR2：v2 导入批次与对象映射（1332）。
///
/// * `import_batches`：一个 (owner, packageDigest, mappingVersion) 只允许一个批次；
///   状态机 `staged → mapped → publishing → published/failed`，失败原因只存安全代码。
///   逐文件上传进度（已写区间/已上传字节/是否已整文件核验）在 `files_json`。
/// * `import_object_map`：批次内"源对象 → 目标对象"的持久映射（AI 身份预分配、消息/会话/
///   记忆/附件/模型/供应商等）。`create:true` 预分配的目标 AI 身份在发布成功前对外不可见
///   （只写本表与批次行，账号/档案行在提交事务内才插入），失败续跑/重试复用同一预分配。
///
/// 版本号说明（2026-12-24）：1330/1331 已被人格重塑 PR-1 占用（承诺重排、机体事件），
/// 本迁移取 1332；推送前需再核对 main 与在途 PR 的最大占号。
library;

import '../storage/migrations.dart';

const Migration importPackageMigrations = Migration(1332, 'import batches', '''
CREATE TABLE import_batches (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  package_digest TEXT NOT NULL,
  mapping_version INTEGER NOT NULL DEFAULT 0 CHECK(mapping_version >= 0),
  mapping_digest TEXT,
  state TEXT NOT NULL CHECK(state IN ('staged','mapped','publishing','published','failed')),
  failure_reason TEXT,
  manifest_json TEXT NOT NULL,
  sha256sums TEXT NOT NULL,
  files_json TEXT NOT NULL,
  ai_mapping_json TEXT,
  target_profiles_json TEXT,
  created_profiles_json TEXT,
  source_ai_profiles_json TEXT NOT NULL,
  declared_missing_json TEXT NOT NULL,
  blockers_json TEXT,
  problems_json TEXT,
  receipt_json TEXT,
  staging_dir TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE (owner_account_id, package_digest, mapping_version)
);
CREATE INDEX idx_import_batches_owner ON import_batches(owner_account_id, updated_at);
CREATE TABLE import_object_map (
  batch_id TEXT NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  source_id TEXT NOT NULL,
  target_id TEXT NOT NULL,
  detail_json TEXT,
  PRIMARY KEY (batch_id, kind, source_id)
);
CREATE INDEX idx_import_object_map_target ON import_object_map(batch_id, kind, target_id);
''');
