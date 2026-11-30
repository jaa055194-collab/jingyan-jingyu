import '../storage/migrations.dart';

/// 阶段五本机小模型登记：每个 owner/AI 一条。
///
/// 只记录登记信息与切换前的云端回退绑定，不保存任何权重、运行时或密钥。
/// 不设外键：本迁移会随 `modelsMigrations` 进入只建 M05 表的旧测试库。
const Migration localModelConfigMigration = Migration(
  616,
  'local model provider registration',
  '''
CREATE TABLE local_model_configs (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  enabled INTEGER NOT NULL CHECK(enabled IN (0, 1)),
  endpoint_port INTEGER NOT NULL CHECK(endpoint_port BETWEEN 1 AND 65535),
  model TEXT NOT NULL CHECK(length(trim(model)) > 0),
  display_name TEXT NOT NULL CHECK(length(trim(display_name)) > 0),
  installed_at TEXT NOT NULL,
  fallback_provider_id TEXT,
  fallback_model TEXT,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (owner_id, ai_profile_id)
);
''',
);
