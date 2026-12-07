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
