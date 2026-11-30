import '../../storage/migrations.dart';

/// Migration 618: today's small things and owner-related follow-ups.
///
/// A small thing is seeded once per local day from the persona card's
/// `life.small_things` pool; the unique key makes a host restart idempotent.
/// Follow-ups are created by the memory-extraction slice later; this table is
/// the durable queue the proactive message picks from.
const lifeSmallThingsMigration = Migration(
  618,
  'life small things and follow-ups',
  '''
CREATE TABLE life_small_things (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  day TEXT NOT NULL,
  encrypted_text TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(owner_id, ai_profile_id, day, id)
);
CREATE INDEX life_small_things_day
  ON life_small_things(owner_id, ai_profile_id, day);
CREATE TABLE life_followups (
  id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  encrypted_what TEXT NOT NULL,
  due_at TEXT NOT NULL,
  asked_at TEXT,
  created_at TEXT NOT NULL
);
CREATE INDEX life_followups_due
  ON life_followups(owner_id, ai_profile_id, due_at);
''',
);
