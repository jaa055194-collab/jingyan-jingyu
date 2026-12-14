import '../../storage/migrations.dart';

/// Per-item unanswered counters and per-item pause for proactive messages.
///
/// Scheduled deliveries are never counted: the service refuses the `scheduled`
/// source kind, so this table only ever holds proactive items. Pausing is
/// per item and never touches a global switch.
const ownerNoReplyMigration = Migration(
  635,
  'owner per-item unanswered counters and pause',
  '''
CREATE TABLE owner_noreply_items (
  owner_id TEXT NOT NULL,
  ai_profile_id TEXT NOT NULL,
  source_kind TEXT NOT NULL
    CHECK(source_kind IN ('owner_model_proactive','owner_rule_greeting')),
  item_id TEXT NOT NULL,
  delivered_count INTEGER NOT NULL DEFAULT 0 CHECK(delivered_count >= 0),
  unanswered_streak INTEGER NOT NULL DEFAULT 0 CHECK(unanswered_streak >= 0),
  paused INTEGER NOT NULL DEFAULT 0 CHECK(paused IN (0,1)),
  pause_reason TEXT,
  last_delivered_at TEXT,
  last_response_at TEXT,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id,source_kind,item_id)
);
CREATE INDEX owner_noreply_items_owner
  ON owner_noreply_items(owner_id,ai_profile_id,paused);
''',
);
