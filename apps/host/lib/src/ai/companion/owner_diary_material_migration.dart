import '../../storage/migrations.dart';

/// Per-owner, per-AI switches for what a diary entry may be written from.
///
/// 639 is the next free number after main's 638 (owner recall presets). A
/// missing row means the product default, which is **both switches off**: the
/// diary keeps its existing material (life-event labels and the private-chat
/// message count) and never receives her itinerary or any chat text. Reading
/// never writes a row.
const ownerDiaryMaterialMigration = Migration(
  639,
  'owner diary material settings',
  '''
CREATE TABLE owner_diary_material_settings (
  owner_account_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  read_itinerary INTEGER NOT NULL DEFAULT 0 CHECK(read_itinerary IN (0,1)),
  read_chat INTEGER NOT NULL DEFAULT 0 CHECK(read_chat IN (0,1)),
  revision INTEGER NOT NULL DEFAULT 0 CHECK(typeof(revision)='integer' AND revision>=0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(owner_account_id,ai_profile_id)
);
CREATE INDEX owner_diary_material_settings_ai
  ON owner_diary_material_settings(ai_profile_id);
''',
);
