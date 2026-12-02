import '../storage/migrations.dart';

/// 阶段五模型插座：供应商分型 + 按 AI/能力保存的请求参数。
///
/// `providers.kind` 只允许 `cloud` / `local`，由 [ProviderRegistry] 在应用层
/// 校验（SQLite ADD COLUMN 的默认值让历史行全部按 cloud 处理）。
/// `model_binding_params` 与 `model_bindings` 一一对应，但不设外键：旧测试库
/// 可能只应用本迁移而不应用 502（绑定表），生产库始终两表同在；绑定清理由
/// [BindingMatrix] 负责级联删除参数行。
const Migration modelBindingParamsMigration = Migration(
  615,
  'provider kind and model binding parameters',
  '''
ALTER TABLE providers ADD COLUMN kind TEXT NOT NULL DEFAULT 'cloud';
CREATE TABLE model_binding_params (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  capability TEXT NOT NULL,
  temperature REAL,
  top_p REAL,
  thinking INTEGER,
  json_mode INTEGER,
  max_tokens INTEGER,
  timeout_ms INTEGER,
  PRIMARY KEY (owner_id, ai_profile_id, capability)
);
''',
);
