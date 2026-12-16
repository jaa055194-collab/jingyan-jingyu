import '../storage/migrations.dart';

/// R3/A1 content reference index. Version 1312 follows B1's upgrade framework
/// (1310) and durable tasks (1311) and is append-only.
///
/// A reference row links one source slot (message attachment, group file, group
/// album item, moment image, generated image, agent artifact) to an immutable
/// `attachments.id` content object. Audience and membership are *not* stored
/// here: every read re-evaluates current authority against the live source and
/// content rows. `state` records the source's own lifecycle (active, pending,
/// revoked, deleted, superseded) so backfill can never resurrect a revoked ref.
const List<Migration> referenceMigrations = [
  Migration(1312, 'content reference index', '''
CREATE TABLE content_refs (
  ref_id TEXT PRIMARY KEY NOT NULL,
  source_kind TEXT NOT NULL CHECK(source_kind IN
    ('message','group_file','group_album','moment','generated_image','agent_artifact')),
  source_id TEXT NOT NULL,
  slot TEXT NOT NULL,
  attachment_id TEXT NOT NULL,
  scope_id TEXT NOT NULL,
  source_seq INTEGER,
  revision INTEGER NOT NULL CHECK(revision >= 1),
  state TEXT NOT NULL CHECK(state IN
    ('active','pending','revoked','deleted','superseded')),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(source_kind, source_id, slot)
);
CREATE INDEX content_refs_attachment
  ON content_refs(attachment_id, state);
CREATE INDEX content_refs_scope
  ON content_refs(scope_id, source_kind, source_seq, ref_id);
CREATE INDEX content_refs_state
  ON content_refs(state, source_kind);
'''),
];
