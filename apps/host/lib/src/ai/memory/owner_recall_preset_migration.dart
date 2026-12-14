import '../../storage/migrations.dart';

/// Per-owner, per-AI recall preset (three short-named tiers).
///
/// 638 continues main's 634 (owner recall authorization). A missing row and a
/// row without a preset both mean `safe`, which is the existing behaviour:
/// negatives are never injected. The two other tiers are an explicit owner
/// choice with their own disclosure.
const ownerRecallPresetMigration = Migration(
  638,
  'owner recall authorization preset',
  '''
ALTER TABLE owner_recall_authorization
  ADD COLUMN preset TEXT NOT NULL DEFAULT 'safe';
''',
);
