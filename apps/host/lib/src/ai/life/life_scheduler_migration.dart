import '../../storage/migrations.dart';

/// Migration 617: durable daily life schedule, on-demand activity details and
/// long-running hobby counters.
///
/// The plan itself is stored encrypted (`plan_json` is a sealed column) because
/// it contains narrative notes and small things derived from the encrypted
/// persona card. Activity details are prose generated once per activity and are
/// never rewritten. Hobby progress is a monotonic integer counter.
const lifeSchedulerMigration = Migration(
  617,
  'daily life schedule, activity details and hobbies',
  '''
CREATE TABLE scheduler_state (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  day TEXT NOT NULL,
  plan_json TEXT NOT NULL,
  generated_at TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK(typeof(revision)='integer' AND revision>0),
  PRIMARY KEY(owner_id, ai_profile_id, day)
);
CREATE TABLE life_activity_details (
  activity_id TEXT PRIMARY KEY NOT NULL,
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  encrypted_detail TEXT NOT NULL,
  at TEXT NOT NULL
);
CREATE INDEX life_activity_details_pair
  ON life_activity_details(owner_id, ai_profile_id, at);
CREATE TABLE life_hobbies (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  unit TEXT NOT NULL,
  progress INTEGER NOT NULL CHECK(typeof(progress)='integer' AND progress>=0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id, name)
);
CREATE TABLE life_presence (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  ai_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  place_kind TEXT NOT NULL CHECK(place_kind IN ('home','street','friend','villa')),
  space_id TEXT NOT NULL,
  status_label TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_id, ai_profile_id)
);
''',
);
