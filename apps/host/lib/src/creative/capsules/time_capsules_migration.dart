/// CR-02 时间胶囊预留迁移（creative 域 8xx，本片使用 810）。
///
/// 只登记 schema；由 `jingyu_host.dart` 的迁移列表装配。已发布迁移号与 SQL
/// 只追加、不改号。
library;

import '../../storage/migrations.dart';

/// 时间胶囊：本人写给自有 AI 的加密留言，到点由 AI 在既有已同意的私聊投递。
///
/// * `content` 只存 AES-GCM 密文（AAD 绑定 id 与 owner），到期前任何路径都不解密。
/// * `ai_account_id` 是接收 AI 的账户 id；归属/active 在每次读/投递时重新校验。
/// * `status` 仅三种终态：sealed（未投递）/delivered（已投递）/cancelled（已取消）。
const Migration timeCapsulesMigration = Migration(
  810,
  'CR-02 time capsules',
  '''
CREATE TABLE time_capsules (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  content TEXT NOT NULL,
  open_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('sealed','delivered','cancelled')),
  delivered_message_id TEXT,
  delivered_at TEXT,
  CHECK(
    (status = 'delivered' AND delivered_message_id IS NOT NULL AND delivered_at IS NOT NULL)
    OR (status != 'delivered' AND delivered_message_id IS NULL AND delivered_at IS NULL)
  )
);
CREATE INDEX idx_time_capsules_owner ON time_capsules(owner_account_id, open_at);
CREATE INDEX idx_time_capsules_due ON time_capsules(status, open_at);
''',
);
