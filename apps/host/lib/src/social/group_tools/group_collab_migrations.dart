import '../../storage/migrations.dart';

/// M04 group collaboration tables owned by the poll/chain worker.
///
/// Append-only: versions 320 (polls) and 321 (chains) are reserved here and must
/// never be renumbered. The host combines this list with the other module
/// migrations in `jingyu_host.dart`.
///
/// Sealed columns (AES-256-GCM via `ColumnCipher`):
/// * `group_polls.question`       aad `groupPoll:question:<pollId>`
/// * `group_polls.options`        aad `groupPoll:options:<pollId>` (`[]` JSON array of strings)
/// * `group_poll_votes.choice`    aad `groupPoll:vote:<pollId>:<voterId>` (`[]` JSON array of ints)
/// * `group_chains.title`         aad `groupChain:title:<chainId>`
/// * `group_chains.note`          aad `groupChain:note:<chainId>`
/// * `group_chain_entries.text`   aad `groupChain:entry:<chainId>:<accountId>`
const List<Migration> groupCollabMigrations = [
  Migration(320, 'group polls and votes', '''
CREATE TABLE group_polls (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  creator_id TEXT NOT NULL,
  question TEXT NOT NULL,
  options TEXT NOT NULL,
  multi_select INTEGER NOT NULL CHECK(multi_select IN (0,1)),
  anonymous INTEGER NOT NULL CHECK(anonymous IN (0,1)),
  closes_at TEXT,
  closed_at TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX group_polls_conversation ON group_polls(conversation_id, created_at);
CREATE TABLE group_poll_votes (
  poll_id TEXT NOT NULL REFERENCES group_polls(id) ON DELETE CASCADE,
  voter_id TEXT NOT NULL,
  choice TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (poll_id, voter_id)
);
'''),
  Migration(321, 'group chains and entries', '''
CREATE TABLE group_chains (
  id TEXT PRIMARY KEY NOT NULL,
  conversation_id TEXT NOT NULL REFERENCES social_conversations(id) ON DELETE CASCADE,
  creator_id TEXT NOT NULL,
  title TEXT NOT NULL,
  note TEXT,
  closes_at TEXT,
  closed_at TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX group_chains_conversation ON group_chains(conversation_id, created_at);
CREATE TABLE group_chain_entries (
  id TEXT PRIMARY KEY NOT NULL,
  chain_id TEXT NOT NULL REFERENCES group_chains(id) ON DELETE CASCADE,
  account_id TEXT NOT NULL,
  text TEXT NOT NULL,
  position INTEGER NOT NULL CHECK(position >= 1),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(chain_id, account_id),
  UNIQUE(chain_id, position)
);
CREATE INDEX group_chain_entries_order ON group_chain_entries(chain_id, position);
'''),
];
