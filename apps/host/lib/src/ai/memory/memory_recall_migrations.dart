import '../../storage/migrations.dart';

/// P1-3 retrieval storage. Explicit opt-in; the composition root registers this
/// list in the single default migration plan (versions are append-only).
///
/// 628 keeps encrypted float32 vectors for authorised memory rows and for
/// owner-direct messages, keyed by model so two embedding models can never be
/// compared. 629 is the retrieval log: metadata only, never a body or a query.
const memoryRecallMigrations = [
  Migration(628, 'encrypted memory and message embeddings', '''
CREATE TABLE memory_embeddings (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  source_kind TEXT NOT NULL CHECK(source_kind IN ('memory','message')),
  source_id TEXT NOT NULL,
  embedding_model_key TEXT NOT NULL,
  dimensions INTEGER NOT NULL CHECK(dimensions > 0),
  vector BLOB NOT NULL,
  content_hash TEXT NOT NULL,
  source_revision TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id, scope_key, source_kind, source_id, embedding_model_key)
);
CREATE INDEX memory_embeddings_lookup
  ON memory_embeddings(owner_id, ai_profile_id, scope_key, source_kind, embedding_model_key);

-- A recalled message can never be a retrieval source again: drop its vectors.
CREATE TRIGGER memory_embeddings_message_recall
AFTER UPDATE OF recalled_at ON messages
WHEN NEW.recalled_at IS NOT NULL
BEGIN
  DELETE FROM memory_embeddings
   WHERE source_kind = 'message' AND source_id = NEW.message_id;
END;

-- An edit invalidates the vector; the maintainer re-embeds the new body.
CREATE TRIGGER memory_embeddings_message_edit
AFTER INSERT ON message_edits
BEGIN
  DELETE FROM memory_embeddings
   WHERE source_kind = 'message' AND source_id = NEW.message_id;
END;

CREATE TRIGGER memory_embeddings_message_delete
AFTER DELETE ON messages
BEGIN
  DELETE FROM memory_embeddings
   WHERE source_kind = 'message' AND source_id = OLD.message_id;
END;

-- T2 or any non-active memory row stops being retrievable immediately.
CREATE TRIGGER memory_embeddings_memory_invalidate
AFTER UPDATE OF status, tier ON encrypted_memory
WHEN NEW.tier = 't2' OR NEW.status <> 'active'
BEGIN
  DELETE FROM memory_embeddings
   WHERE source_kind = 'memory' AND source_id = NEW.id;
END;

CREATE TRIGGER memory_embeddings_memory_delete
AFTER DELETE ON encrypted_memory
BEGIN
  DELETE FROM memory_embeddings
   WHERE source_kind = 'memory' AND source_id = OLD.id;
END;
'''),
  Migration(629, 'memory recall log without content', '''
CREATE TABLE memory_recall_log (
  id TEXT PRIMARY KEY NOT NULL,
  at TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  scope_key TEXT NOT NULL,
  purpose TEXT NOT NULL,
  request_id TEXT NOT NULL,
  status TEXT NOT NULL,
  channels TEXT NOT NULL,
  candidate_count INTEGER NOT NULL,
  fused_count INTEGER NOT NULL,
  selected_count INTEGER NOT NULL,
  omitted_count INTEGER NOT NULL,
  usage TEXT NOT NULL,
  embedding_model_key TEXT,
  reranker_model_key TEXT,
  latency_ms INTEGER NOT NULL,
  latency_bucket TEXT NOT NULL,
  last_used_at TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX memory_recall_log_pair
  ON memory_recall_log(owner_id, ai_profile_id, at);
'''),
];
