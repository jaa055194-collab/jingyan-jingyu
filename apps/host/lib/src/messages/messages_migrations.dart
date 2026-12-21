import '../storage/migrations.dart';

/// Append-only migrations allocated to M03 (200–299).
const List<Migration> messagesMigrations = [
  Migration(200, 'persistent message store', '''
CREATE TABLE message_heads (
  conversation_id TEXT PRIMARY KEY NOT NULL,
  seq INTEGER NOT NULL CHECK(seq >= 0)
);
CREATE TABLE messages (
  message_id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq > 0),
  sender_id TEXT NOT NULL,
  client_msg_id TEXT NOT NULL CHECK(length(client_msg_id) BETWEEN 1 AND 64),
  kind TEXT NOT NULL,
  body TEXT NOT NULL,
  sent_at TEXT NOT NULL,
  UNIQUE(conversation_id, seq),
  UNIQUE(conversation_id, sender_id, client_msg_id)
);
CREATE TABLE message_acks (
  conversation_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq >= 0),
  PRIMARY KEY(conversation_id, device_id)
);
'''),
  Migration(205, 'message recall state', '''
ALTER TABLE messages ADD COLUMN recalled_at TEXT;
'''),
  Migration(206, 'message edit history', '''
CREATE TABLE message_edits (
  edit_id TEXT PRIMARY KEY NOT NULL,
  message_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  editor_id TEXT NOT NULL,
  body TEXT NOT NULL,
  edited_at TEXT NOT NULL
);
CREATE INDEX idx_message_edits_message ON message_edits(message_id);
'''),
  Migration(207, 'scheduled messages', '''
CREATE TABLE scheduled_messages (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  body TEXT NOT NULL,
  deliver_at TEXT NOT NULL,
  status TEXT NOT NULL CHECK(status IN ('pending','delivered','cancelled','expired')),
  created_at TEXT NOT NULL
);
CREATE INDEX idx_scheduled_due ON scheduled_messages(status, deliver_at);
'''),
  Migration(208, 'message reactions', '''
CREATE TABLE message_reactions (
  message_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  account_id TEXT NOT NULL,
  emoji TEXT NOT NULL CHECK(length(emoji) BETWEEN 1 AND 32),
  created_at TEXT NOT NULL,
  PRIMARY KEY(message_id, account_id, emoji)
);
CREATE INDEX idx_message_reactions_message ON message_reactions(message_id);
'''),
  Migration(209, 'message pins', '''
CREATE TABLE message_pins (
  conversation_id TEXT NOT NULL,
  message_id TEXT NOT NULL,
  account_id TEXT NOT NULL,
  pinned_at TEXT NOT NULL,
  PRIMARY KEY(conversation_id, message_id)
);
CREATE INDEX idx_message_pins_conversation ON message_pins(conversation_id);
'''),
  Migration(210, 'encrypted search blind index', '''
CREATE TABLE message_search_tokens (
  message_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  token_hmac TEXT NOT NULL,
  PRIMARY KEY(message_id, token_hmac)
);
CREATE INDEX idx_search_tokens_hmac ON message_search_tokens(token_hmac);
CREATE TABLE search_index_key (
  id TEXT PRIMARY KEY NOT NULL,
  sealed TEXT NOT NULL
);
'''),
  Migration(211, 'favorites', '''
CREATE TABLE favorites (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK(kind IN ('text','message','link','file')),
  message_id TEXT,
  conversation_id TEXT,
  title TEXT,
  content TEXT,
  created_at TEXT NOT NULL,
  CHECK(
    (kind = 'message' AND message_id IS NOT NULL AND conversation_id IS NOT NULL AND content IS NULL)
    OR (kind != 'message' AND message_id IS NULL AND conversation_id IS NULL AND content IS NOT NULL)
  )
);
CREATE INDEX idx_favorites_owner ON favorites(owner_account_id);
'''),
  Migration(212, 'favorite search blind index', '''
CREATE TABLE favorite_search_tokens (
  favorite_id TEXT NOT NULL,
  owner_account_id TEXT NOT NULL,
  token_hmac TEXT NOT NULL,
  PRIMARY KEY(favorite_id, token_hmac)
);
CREATE INDEX idx_favorite_search_tokens_owner
  ON favorite_search_tokens(owner_account_id, token_hmac);
'''),
  Migration(213, 'attachments index and chunked upload', '''
CREATE TABLE attachments (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  conversation_id TEXT,
  kind TEXT NOT NULL,
  mime TEXT NOT NULL,
  size INTEGER NOT NULL CHECK(size >= 0),
  sha256 TEXT NOT NULL,
  rel_path TEXT NOT NULL,
  width INTEGER,
  height INTEGER,
  duration_ms INTEGER,
  extracted_text TEXT,
  extraction_status TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX idx_attachments_owner ON attachments(owner_account_id);
CREATE TABLE attachment_uploads (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  conversation_id TEXT,
  kind TEXT NOT NULL,
  mime TEXT NOT NULL,
  declared_size INTEGER NOT NULL CHECK(declared_size >= 0),
  received_bytes INTEGER NOT NULL DEFAULT 0,
  next_chunk INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL CHECK(status IN ('pending','completed','aborted')),
  created_at TEXT NOT NULL
);
CREATE INDEX idx_attachment_uploads_owner ON attachment_uploads(owner_account_id);
CREATE TABLE attachment_upload_chunks (
  upload_id TEXT NOT NULL,
  chunk_index INTEGER NOT NULL,
  size INTEGER NOT NULL CHECK(size >= 0),
  PRIMARY KEY(upload_id, chunk_index)
);
'''),
  Migration(214, 'favorite tags and note', '''
ALTER TABLE favorites ADD COLUMN tags TEXT;
ALTER TABLE favorites ADD COLUMN note TEXT;
'''),
  // R3/A4-1: idempotent upload completion receipts. Completion replay returns
  // the same attachment id/sha/size without re-inserting or double-settling.
  // Kept in messagesMigrations so isolated AttachmentService fixtures that do
  // not load the lifecycle quota migrations still have the columns.
  Migration(215, 'attachment upload completion receipts', '''
ALTER TABLE attachment_uploads ADD COLUMN completed_attachment_id TEXT;
ALTER TABLE attachment_uploads ADD COLUMN completed_sha256 TEXT;
ALTER TABLE attachment_uploads ADD COLUMN completed_extraction_status TEXT;
ALTER TABLE attachment_uploads ADD COLUMN completed_at TEXT;
'''),
  Migration(218, 'durable accepted message dispatch queue', '''
CREATE TABLE accepted_message_jobs (
  conversation_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  client_msg_id TEXT NOT NULL CHECK(length(client_msg_id) BETWEEN 1 AND 64),
  message_id TEXT,
  state TEXT NOT NULL CHECK(state IN ('pending','ready','done')),
  attempts INTEGER NOT NULL DEFAULT 0,
  next_attempt_at TEXT NOT NULL,
  lease_until TEXT,
  created_at TEXT NOT NULL,
  completed_at TEXT,
  failure_code TEXT,
  PRIMARY KEY(conversation_id, sender_id, client_msg_id)
);
CREATE INDEX idx_accepted_message_jobs_due
  ON accepted_message_jobs(state, next_attempt_at);
CREATE INDEX idx_accepted_message_jobs_pending
  ON accepted_message_jobs(state, created_at);
'''),
  Migration(219, 'scheduled message client idempotency key', '''
ALTER TABLE scheduled_messages ADD COLUMN client_scheduled_id TEXT
  CHECK(client_scheduled_id IS NULL OR length(client_scheduled_id) BETWEEN 1 AND 64);
CREATE UNIQUE INDEX scheduled_client_id
  ON scheduled_messages(conversation_id, sender_id, client_scheduled_id)
  WHERE client_scheduled_id IS NOT NULL;
'''),
  Migration(220, 'scheduled message comparable due time', '''
ALTER TABLE scheduled_messages ADD COLUMN deliver_at_us INTEGER;
ALTER TABLE scheduled_messages ADD COLUMN delivered_published_at TEXT;
UPDATE scheduled_messages
SET deliver_at_us = CAST(ROUND((julianday(deliver_at) - 2440587.5) * 86400000000.0) AS INTEGER)
WHERE deliver_at IS NOT NULL;
UPDATE scheduled_messages
SET delivered_published_at = created_at
WHERE status = 'delivered';
CREATE INDEX idx_scheduled_due_us ON scheduled_messages(status, deliver_at_us, id);
CREATE INDEX idx_scheduled_owner_status_due
  ON scheduled_messages(conversation_id, sender_id, status, deliver_at_us, id);
'''),
  // R3 M1：按来源在提交事务内登记后续分发，每个目的地一条独立回执。
  // 键固定为 (消息ID, 操作类型, 修订号, 目的地)；待处理时间索引供重试与恢复。
  // 旧 accepted_message_jobs 保留用于升级前已存在的 pending 恢复。
  Migration(221, 'message dispatch jobs by destination', '''
CREATE TABLE message_dispatch_jobs (
  message_id TEXT NOT NULL,
  operation TEXT NOT NULL CHECK(operation IN ('append','edit','recall','delete')),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0),
  destination TEXT NOT NULL CHECK(length(destination) BETWEEN 1 AND 64),
  origin TEXT NOT NULL CHECK(length(origin) BETWEEN 1 AND 32),
  conversation_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN ('ready','done')),
  attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts >= 0),
  next_attempt_at TEXT NOT NULL,
  lease_until TEXT,
  created_at TEXT NOT NULL,
  completed_at TEXT,
  failure_code TEXT,
  PRIMARY KEY(message_id, operation, revision, destination)
);
CREATE INDEX idx_message_dispatch_jobs_due
  ON message_dispatch_jobs(state, next_attempt_at);
CREATE INDEX idx_message_dispatch_jobs_message
  ON message_dispatch_jobs(message_id);
'''),
  // P1-01 / P1-03：编辑与撤回保留原 seq，因此需要会话内单调修订号让已同步的
  // 另一台设备增量合并；账号离开后保留群留下的真实序号空洞必须与"存储损坏"
  // 区分开，这里只记录被删除的序号（不含任何正文）。
  Migration(1308, 'message revisions and sequence deletion markers', '''
ALTER TABLE messages ADD COLUMN revision INTEGER NOT NULL DEFAULT 0
  CHECK(revision >= 0);
CREATE INDEX idx_messages_revision ON messages(conversation_id, revision);
CREATE TABLE conversation_revisions (
  conversation_id TEXT PRIMARY KEY NOT NULL,
  revision INTEGER NOT NULL DEFAULT 0 CHECK(revision >= 0)
);
CREATE TABLE message_seq_deletions (
  conversation_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq > 0),
  deleted_at INTEGER NOT NULL,
  PRIMARY KEY(conversation_id, seq)
);
'''),
  // P2-01：已读按设备维度保留在 message_acks；账号+会话合并已读上界单独
  // 保存，使设备撤销后上界仍单调不倒退。只存序号，不含任何消息内容。
  // 旧宿主的 message_acks 行由 SqliteMessageStore 按 device 表归属回填。
  Migration(1309, 'account merged read positions', '''
CREATE TABLE message_account_reads (
  conversation_id TEXT NOT NULL,
  account_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(seq >= 0),
  PRIMARY KEY(conversation_id, account_id)
);
'''),
];
