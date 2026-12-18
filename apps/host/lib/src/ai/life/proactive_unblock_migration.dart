import '../../storage/migrations.dart';

/// R3/T2 cleanup of the old unreplied pause rule.
///
/// Only rows provably auto-paused by the removed two-unanswered rule
/// (`pause_reason='two_unanswered'`) are unpaused; every other pause state and
/// every manual stop (owner stop switches, disabled plans, memes/scheduled
/// specific pauses) is left untouched. Counters stay for visibility.
const proactiveUnblockMigration = Migration(
  1316,
  'unblock proactive items auto-paused by two unanswered deliveries',
  '''
UPDATE owner_noreply_items
SET paused=0, pause_reason=NULL, unanswered_streak=0,
    updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now')
WHERE paused=1 AND pause_reason='two_unanswered';
''',
);
