import '../../storage/migrations.dart';

/// Per-owner, per-AI switch for handing recent conversation history to the
/// model, plus the lookup index the history loader needs.
///
/// 625 mirrors the P0-A `owner_about_me_context` pattern: a missing row means
/// the product default (**enabled**, revision 0) and reading never writes a row.
/// 626 indexes `owner_reply_attempts` for the pairing query (owner, AI,
/// conversation, status), which is the only sanctioned way to pair a published
/// reply with its source message.
const ownerHistoryContextMigrations = <Migration>[
  Migration(
    625,
    'owner history context settings',
    '''
CREATE TABLE owner_history_context (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(typeof(revision)='integer' AND revision>=0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id)
);
CREATE INDEX owner_history_context_ai ON owner_history_context(ai_profile_id);
''',
  ),
  Migration(
    626,
    'owner reply attempts history index',
    '''
CREATE INDEX owner_reply_attempts_history
  ON owner_reply_attempts(owner_account_id, ai_profile_id, conversation_id, status);
''',
  ),
];
