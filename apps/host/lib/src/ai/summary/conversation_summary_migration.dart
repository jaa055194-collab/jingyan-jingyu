import '../../storage/migrations.dart';

/// P4 summary consolidation, local-only first version: summaries, sources,
/// invalidation generation and the per-AI switch.
///
/// Invalidation order is fixed: every trigger first advances
/// `conversation_summary_invalidation.generation`, then expires the affected
/// summaries and clears their ciphertext, then deletes the source edges. This
/// migration provides no independent deletion watermark and no backup
/// rotation, so it must never be used to claim that deletion cannot be undone.
const conversationSummaryMigration = Migration(
  632,
  'owner conversation summaries with invalidation generation',
  '''
CREATE TABLE owner_summary_settings (
  owner_account_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0),
  enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
  template_version TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id,ai_profile_id)
);

CREATE TABLE conversation_summaries (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('rolling')),
  version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
  status TEXT NOT NULL CHECK(status IN ('published','superseded','expired','pending')),
  generation INTEGER NOT NULL DEFAULT 0 CHECK(generation >= 0),
  template_version TEXT NOT NULL,
  source_set_hash TEXT NOT NULL,
  source_count INTEGER NOT NULL DEFAULT 0 CHECK(source_count >= 0),
  omitted_turns INTEGER NOT NULL DEFAULT 0 CHECK(omitted_turns >= 0),
  event_start TEXT,
  event_end TEXT,
  encrypted_body TEXT,
  created_at TEXT NOT NULL,
  expired_at TEXT,
  UNIQUE(owner_account_id,ai_profile_id,kind,source_set_hash,template_version)
);
CREATE INDEX conversation_summaries_owner
  ON conversation_summaries(owner_account_id,ai_profile_id,status,created_at);

CREATE TABLE conversation_summary_sources (
  summary_id TEXT NOT NULL REFERENCES conversation_summaries(id) ON DELETE CASCADE,
  source_message_id TEXT NOT NULL,
  source_sent_at TEXT NOT NULL,
  position INTEGER NOT NULL CHECK(position >= 0),
  PRIMARY KEY(summary_id,source_message_id)
);
CREATE INDEX conversation_summary_sources_message
  ON conversation_summary_sources(source_message_id);

CREATE TABLE conversation_summary_invalidation (
  owner_account_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  generation INTEGER NOT NULL DEFAULT 0 CHECK(generation >= 0),
  reason TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id,ai_profile_id)
);

CREATE TRIGGER conversation_summary_message_recall
AFTER UPDATE OF recalled_at ON messages
WHEN NEW.recalled_at IS NOT NULL AND OLD.recalled_at IS NULL
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  SELECT DISTINCT s.owner_account_id,s.ai_profile_id,1,'message_recalled',
    strftime('%Y-%m-%dT%H:%M:%fZ','now')
  FROM conversation_summaries s
  JOIN conversation_summary_sources src ON src.summary_id = s.id
  WHERE src.source_message_id = NEW.message_id
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'message_recalled',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE id IN (SELECT summary_id FROM conversation_summary_sources
    WHERE source_message_id = NEW.message_id)
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries WHERE status='expired');
END;

CREATE TRIGGER conversation_summary_message_edit
AFTER INSERT ON message_edits
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  SELECT DISTINCT s.owner_account_id,s.ai_profile_id,1,'message_edited',
    strftime('%Y-%m-%dT%H:%M:%fZ','now')
  FROM conversation_summaries s
  JOIN conversation_summary_sources src ON src.summary_id = s.id
  WHERE src.source_message_id = NEW.message_id
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'message_edited',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE id IN (SELECT summary_id FROM conversation_summary_sources
    WHERE source_message_id = NEW.message_id)
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries WHERE status='expired');
END;

CREATE TRIGGER conversation_summary_message_delete
AFTER DELETE ON messages
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  SELECT DISTINCT s.owner_account_id,s.ai_profile_id,1,'message_deleted',
    strftime('%Y-%m-%dT%H:%M:%fZ','now')
  FROM conversation_summaries s
  JOIN conversation_summary_sources src ON src.summary_id = s.id
  WHERE src.source_message_id = OLD.message_id
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'message_deleted',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE id IN (SELECT summary_id FROM conversation_summary_sources
    WHERE source_message_id = OLD.message_id)
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries WHERE status='expired');
END;

CREATE TRIGGER conversation_summary_grant_change
AFTER UPDATE OF enabled,revision,ai_profile_id ON owner_ai_direct_grants
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  VALUES(NEW.owner_account_id,NEW.ai_profile_id,1,'grant_changed',
    strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'grant_changed',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE owner_account_id = NEW.owner_account_id
    AND ai_profile_id = NEW.ai_profile_id
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries
    WHERE owner_account_id = NEW.owner_account_id
      AND ai_profile_id = NEW.ai_profile_id);
END;

CREATE TRIGGER conversation_summary_recipient_change
AFTER UPDATE OF provider_id,model ON model_bindings
WHEN NEW.capability = 'chat'
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  VALUES(NEW.owner_id,NEW.ai_profile_id,1,'recipient_changed',
    strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'recipient_changed',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE owner_account_id = NEW.owner_id
    AND ai_profile_id = NEW.ai_profile_id
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries
    WHERE owner_account_id = NEW.owner_id
      AND ai_profile_id = NEW.ai_profile_id);
END;

CREATE TRIGGER conversation_summary_settings_disable
AFTER UPDATE OF enabled ON owner_summary_settings
WHEN NEW.enabled = 0 AND OLD.enabled = 1
BEGIN
  INSERT INTO conversation_summary_invalidation
    (owner_account_id,ai_profile_id,generation,reason,updated_at)
  VALUES(NEW.owner_account_id,NEW.ai_profile_id,1,'summary_disabled',
    strftime('%Y-%m-%dT%H:%M:%fZ','now'))
  ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
    generation = generation + 1,
    reason = 'summary_disabled',
    updated_at = excluded.updated_at;
  UPDATE conversation_summaries SET status='expired',encrypted_body=NULL,
    expired_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
  WHERE owner_account_id = NEW.owner_account_id
    AND ai_profile_id = NEW.ai_profile_id
    AND status IN ('published','pending');
  DELETE FROM conversation_summary_sources WHERE summary_id IN (
    SELECT id FROM conversation_summaries
    WHERE owner_account_id = NEW.owner_account_id
      AND ai_profile_id = NEW.ai_profile_id);
END;
''',
);