import '../storage/migrations.dart';

/// AC-12 first slice: FR-59 settings, generation ledger and encrypted request
/// payloads. No foreign keys are declared so partial legacy test libraries can
/// still apply nearby model migrations independently; service queries fail
/// closed when identity/provider state is absent.
const Migration imageGenerationMigration = Migration(
  506,
  'image generation settings and ledger',
  '''
CREATE TABLE image_generation_settings (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  image_enabled INTEGER NOT NULL CHECK(image_enabled IN (0, 1)),
  on_user_request INTEGER NOT NULL CHECK(on_user_request IN (0, 1)),
  chat_unprompted INTEGER NOT NULL CHECK(chat_unprompted IN (0, 1)),
  diary_illustration INTEGER NOT NULL CHECK(diary_illustration IN (0, 1)),
  moment_illustration INTEGER NOT NULL CHECK(moment_illustration IN (0, 1)),
  sticker_generation INTEGER NOT NULL CHECK(sticker_generation IN (0, 1)),
  selfie_share INTEGER NOT NULL CHECK(selfie_share IN (0, 1)),
  proactive_to_owner INTEGER NOT NULL CHECK(proactive_to_owner IN (0, 1)),
  daily_cap INTEGER NOT NULL CHECK(daily_cap BETWEEN 0 AND 1000),
  updated_at TEXT NOT NULL,
  PRIMARY KEY (owner_id, ai_profile_id)
);
CREATE TABLE image_generations (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  request_id TEXT NOT NULL CHECK(length(request_id) BETWEEN 1 AND 64),
  request_payload TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('generating','completed','failed')),
  usage_day TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  model TEXT NOT NULL,
  attachment_id TEXT,
  policy_category TEXT,
  created_at TEXT NOT NULL,
  completed_at TEXT,
  UNIQUE (owner_id, ai_profile_id, request_id)
);
CREATE INDEX image_generations_daily
  ON image_generations(owner_id, ai_profile_id, usage_day, status);
''',
);

/// AC-12 second slice: owner-controlled per-(AI profile, friend account)
/// grants. Revocation is recorded instead of deleting the historical row.
const Migration imageGenerationFriendGrantsMigration = Migration(
  507,
  'image generation per-friend grants',
  '''
CREATE TABLE image_generation_friend_grants (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  friend_account_id TEXT NOT NULL,
  granted_by TEXT NOT NULL,
  granted_at TEXT NOT NULL,
  revoked_by TEXT,
  revoked_at TEXT,
  PRIMARY KEY (owner_id, ai_profile_id, friend_account_id),
  CHECK(
    (revoked_by IS NULL AND revoked_at IS NULL)
    OR (revoked_by IS NOT NULL AND revoked_at IS NOT NULL)
  )
);
CREATE INDEX image_generation_friend_grants_active
  ON image_generation_friend_grants(owner_id, ai_profile_id, friend_account_id)
  WHERE revoked_at IS NULL;
''',
);

/// AC-12 生产者场景：历史行仍归属于用户主动请求，新行只能使用合约中的七种
/// 场景。日限仍按 owner/AI/usage_day 统计，不为生产者另开额度。
const Migration imageGenerationSceneMigration = Migration(
  508,
  'image generation producer scene',
  '''
ALTER TABLE image_generations ADD COLUMN scene TEXT NOT NULL DEFAULT 'user_request'
 CHECK(scene IN ('user_request','chat_unprompted','proactive_to_owner','selfie_share','sticker_generation','diary_illustration','moment_illustration'));
''',
);
