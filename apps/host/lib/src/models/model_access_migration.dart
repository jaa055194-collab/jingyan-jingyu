import '../storage/migrations.dart';

/// FR-58 account defaults and ordered text fallback chain, plus the safe
/// operator-facing provider catalog metadata. No secrets are stored here.
///
/// The fallback rows keep the same provider foreign key as explicit bindings:
/// deleting a referenced provider is blocked until the operator removes both
/// the binding and the fallback. Position is zero-based and re-written
/// atomically with the whole chain.
const Migration modelAccessMigration = Migration(
  509,
  'account model defaults, chat fallbacks and provider catalog',
  '''
CREATE TABLE model_account_defaults (
  owner_id TEXT NOT NULL,
  capability TEXT NOT NULL CHECK(capability IN ('chat','chatFast','vision','imageGen','tts','asr','embedding')),
  provider_id TEXT NOT NULL,
  model TEXT NOT NULL CHECK(length(trim(model)) > 0),
  PRIMARY KEY (owner_id, capability),
  FOREIGN KEY (owner_id, provider_id) REFERENCES providers(owner_id, id) ON DELETE RESTRICT
);
CREATE TABLE model_chat_fallbacks (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  position INTEGER NOT NULL CHECK(position >= 0),
  provider_id TEXT NOT NULL,
  model TEXT NOT NULL CHECK(length(trim(model)) > 0),
  PRIMARY KEY (owner_id, ai_profile_id, position),
  UNIQUE (owner_id, ai_profile_id, provider_id, model),
  FOREIGN KEY (owner_id, provider_id) REFERENCES providers(owner_id, id) ON DELETE RESTRICT
);
CREATE TABLE model_provider_catalog (
  owner_id TEXT NOT NULL,
  provider_id TEXT NOT NULL,
  models TEXT NOT NULL CHECK(json_valid(models) AND json_type(models) = 'array'),
  features TEXT NOT NULL CHECK(json_valid(features) AND json_type(features) = 'array'),
  PRIMARY KEY (owner_id, provider_id),
  FOREIGN KEY (owner_id, provider_id) REFERENCES providers(owner_id, id) ON DELETE CASCADE
);
''',
);
