/// R3/D2 separate send-to-conversation approval state (migration 1322).
///
/// One row per bound preview (owner+AI+artifact version+target+auth revision):
/// a pending/approved/denied/used owner decision with the same 2-minute TTL
/// and single-use `once` semantics as G4a/G4b. Delivery receipts themselves
/// reuse the G4b `agent_writeback_receipts` / `agent_artifact_versions`
/// conventions, so replay/restart dedupe is shared with the write-back path.
library;

import '../storage/migrations.dart';

/// R3/D2 document delivery approvals (separate approval for every send target).
const Migration documentDeliveryMigration = Migration(
  1322,
  'R3/D2 document send-to-conversation approvals',
  '''
CREATE TABLE document_delivery_approvals (
  approval_id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  target_conversation_id TEXT NOT NULL,
  target_kind TEXT NOT NULL CHECK(target_kind IN ('private_share','group')),
  session_id TEXT NOT NULL,
  turn_key TEXT NOT NULL,
  auth_revision INTEGER NOT NULL CHECK(auth_revision >= 0),
  preview_key TEXT NOT NULL UNIQUE,
  content_digest TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  expires_at_ms INTEGER NOT NULL CHECK(expires_at_ms > created_at_ms),
  decision TEXT CHECK(decision IN ('once','deny')),
  decided_by TEXT,
  decided_at_ms INTEGER,
  used_at_ms INTEGER,
  delivered_operation_key TEXT
);
CREATE INDEX document_delivery_approvals_artifact
  ON document_delivery_approvals(owner_id, ai_id, artifact_id, version, target_conversation_id);
CREATE INDEX document_delivery_approvals_owner
  ON document_delivery_approvals(owner_id, ai_id, created_at_ms);
''',
);
