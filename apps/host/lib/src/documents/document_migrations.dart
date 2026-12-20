/// R3/D2 document library storage (migration 1321, append-only).
///
/// Four tables cooperate with the existing `attachments` and `owner_files`
/// rows written by the host persistence:
/// * `document_artifact_versions`: immutable published versions. The bytes live
///   in the owner's `file` attachment; this table is the version ledger.
/// * `owner_document_cards`: exactly one owner-private card per
///   `(ownerId, aiProfileId, artifactId)`, refreshed by every new version.
/// * `document_receipts`: one durable receipt per logical `create_document`
///   call key (idempotent replay + same-id-different-arguments conflict).
/// * `document_staged_blobs`: final-storage blobs written before the business
///   transaction, so a lost commit can be reconciled/discarded instead of
///   leaving an unreachable orphan.
library;

import '../storage/migrations.dart';

/// R3/D2 document artifact versions, owner cards, receipts and staged blobs.
const Migration documentLibraryMigration = Migration(1321, '''
R3/D2 document artifact versions, owner cards, receipts and staged blobs
''', '''
CREATE TABLE document_artifact_versions (
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  base_version INTEGER,
  format TEXT NOT NULL CHECK(format IN ('docx','xlsx','pptx','html','markdown')),
  name TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL CHECK(size >= 1 AND size <= 16777216),
  sha256 TEXT NOT NULL,
  attachment_id TEXT NOT NULL REFERENCES attachments(id),
  preview_ref TEXT NOT NULL,
  run_id TEXT NOT NULL,
  call_key TEXT NOT NULL UNIQUE,
  target_conversation_id TEXT,
  delivery TEXT NOT NULL CHECK(delivery IN ('library','pending_delivery_approval')),
  created_at_ms INTEGER NOT NULL,
  PRIMARY KEY(owner_id, ai_id, artifact_id, version)
);
CREATE INDEX document_versions_artifact
  ON document_artifact_versions(owner_id, ai_id, artifact_id, version DESC);
CREATE INDEX document_versions_attachment
  ON document_artifact_versions(attachment_id);

CREATE TABLE owner_document_cards (
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  format TEXT NOT NULL,
  name TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL,
  sha256 TEXT NOT NULL,
  preview_ref TEXT NOT NULL,
  attachment_id TEXT NOT NULL REFERENCES attachments(id),
  run_id TEXT NOT NULL,
  origin_conversation_id TEXT,
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY(owner_id, ai_id, artifact_id)
);
CREATE INDEX owner_document_cards_updated
  ON owner_document_cards(owner_id, ai_id, updated_at_ms DESC, artifact_id);

CREATE TABLE document_receipts (
  receipt_id TEXT PRIMARY KEY,
  call_key TEXT NOT NULL UNIQUE,
  arguments_digest TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  run_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  base_version INTEGER,
  format TEXT NOT NULL,
  name TEXT NOT NULL,
  mime TEXT NOT NULL,
  bytes INTEGER NOT NULL CHECK(bytes >= 1),
  sha256 TEXT NOT NULL,
  preview_ref TEXT NOT NULL,
  delivery TEXT NOT NULL CHECK(delivery IN ('library','pending_delivery_approval')),
  target_conversation_id TEXT,
  created_at_ms INTEGER NOT NULL
);
CREATE INDEX document_receipts_artifact
  ON document_receipts(owner_id, ai_id, artifact_id, version);

CREATE TABLE document_staged_blobs (
  attachment_id TEXT PRIMARY KEY,
  call_key TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  artifact_id TEXT NOT NULL,
  version INTEGER NOT NULL CHECK(version >= 1),
  sha256 TEXT NOT NULL,
  size INTEGER NOT NULL,
  created_at_ms INTEGER NOT NULL
);
CREATE INDEX document_staged_blobs_call ON document_staged_blobs(call_key);
''');
