import '../storage/migrations.dart';

/// P1b: links one owner-private Android exchange to the canonical direct-chat
/// turn it now shares with ordinary private chat.
///
/// Metadata only: no message text, no FK to `messages` (departure deletes these
/// rows explicitly in the same transaction as the canonical messages). The
/// exchange `seq`/`exchange_id` contract stays exactly as the Android client
/// expects; this table only records which canonical rows back that exchange.
const androidPrivateChatLinksMigration = Migration(
  630,
  'android private chat canonical links',
  '''
CREATE TABLE android_private_chat_canonical_links (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  seq INTEGER NOT NULL CHECK(typeof(seq)='integer' AND seq>0),
  exchange_id TEXT NOT NULL CHECK(length(exchange_id) BETWEEN 1 AND 64),
  user_message_id TEXT NOT NULL CHECK(length(user_message_id) BETWEEN 1 AND 64),
  reply_message_id TEXT NOT NULL CHECK(length(reply_message_id) BETWEEN 1 AND 64),
  request_id TEXT NOT NULL CHECK(length(request_id) BETWEEN 1 AND 64),
  grant_revision INTEGER NOT NULL
    CHECK(typeof(grant_revision)='integer' AND grant_revision>=0),
  created_at INTEGER NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id,seq),
  UNIQUE(owner_id,ai_profile_id,exchange_id),
  UNIQUE(user_message_id),
  UNIQUE(reply_message_id)
);
CREATE INDEX android_private_chat_canonical_links_profile
  ON android_private_chat_canonical_links(ai_profile_id);
''',
);
