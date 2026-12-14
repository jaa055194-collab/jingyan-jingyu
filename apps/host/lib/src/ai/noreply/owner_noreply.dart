import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// Per-item unanswered counting and per-item pause for proactive messages.
///
/// Rules:
/// * Only `owner_model_proactive` and `owner_rule_greeting` items are counted.
///   A `scheduled` delivery is never counted and never creates a row.
/// * A user reply in any channel counts as a response: it clears the streak and
///   resumes the paused items of that owner and AI.
/// * Two consecutive unanswered deliveries pause exactly that item, never
///   another item and never a global switch. The pause is resumable by a reply
///   or by an explicit resume, and always carries a machine-readable reason.
final class OwnerNoReply {
  OwnerNoReply({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  static const Set<String> countedSources = {
    'owner_model_proactive',
    'owner_rule_greeting',
  };
  static const int pauseThreshold = 2;

  Future<Result<Map<String, Object?>>> state({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    final rows = await tx.query(
      '''SELECT source_kind,item_id,delivered_count,unanswered_streak,paused,
pause_reason,last_delivered_at,last_response_at FROM owner_noreply_items
WHERE owner_id=? AND ai_profile_id=? ORDER BY source_kind,item_id''',
      [owner, profile],
    );
    final items = <Map<String, Object?>>[
      for (final row in rows) _item(row),
    ];
    return Ok(<String, Object?>{
      'available': true,
      'items': items,
      'pendingItems': items
          .where((item) => (item['unansweredStreak']! as int) > 0)
          .length,
      'pausedItems': items.where((item) => item['paused'] == true).length,
    });
  });

  Future<Result<Map<String, Object?>>> recordDelivery({
    required String owner,
    required String aiId,
    required String sourceKind,
    required String itemId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    if (sourceKind == 'scheduled') {
      return Ok(<String, Object?>{
        'counted': false,
        'reason': 'scheduled_not_counted',
      });
    }
    if (!countedSources.contains(sourceKind)) {
      return err(FailureCode.invalidArgument, 'Invalid proactive source kind');
    }
    final now = _clock.now().toUtc().toIso8601String();
    final row = (await tx.query(
      '''SELECT delivered_count,unanswered_streak,paused,pause_reason
FROM owner_noreply_items
WHERE owner_id=? AND ai_profile_id=? AND source_kind=? AND item_id=?''',
      [owner, profile, sourceKind, itemId],
    )).singleOrNull;
    if (row != null && row['paused'] == 1) {
      return Ok(<String, Object?>{
        'counted': false,
        'reason': 'item_paused',
        'paused': true,
        'pauseReason': row['pause_reason'],
      });
    }
    final streak = (row?['unanswered_streak'] as int? ?? 0) + 1;
    final delivered = (row?['delivered_count'] as int? ?? 0) + 1;
    final paused = streak >= pauseThreshold;
    await tx.execute(
      '''INSERT INTO owner_noreply_items
(owner_id,ai_profile_id,source_kind,item_id,delivered_count,unanswered_streak,
 paused,pause_reason,last_delivered_at,updated_at)
VALUES(?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id,source_kind,item_id) DO UPDATE SET
 delivered_count=excluded.delivered_count,
 unanswered_streak=excluded.unanswered_streak,
 paused=excluded.paused,
 pause_reason=excluded.pause_reason,
 last_delivered_at=excluded.last_delivered_at,
 updated_at=excluded.updated_at''',
      [
        owner,
        profile,
        sourceKind,
        itemId,
        delivered,
        streak,
        paused ? 1 : 0,
        paused ? 'two_unanswered' : null,
        now,
        now,
      ],
    );
    return Ok(<String, Object?>{
      'counted': true,
      'paused': paused,
      'pauseReason': paused ? 'two_unanswered' : null,
      'unansweredStreak': streak,
    });
  });

  Future<Result<Map<String, Object?>>> recordResponse({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    final pending = (await tx.query(
      '''SELECT COUNT(*) AS n FROM owner_noreply_items
WHERE owner_id=? AND ai_profile_id=? AND (unanswered_streak > 0 OR paused = 1)''',
      [owner, profile],
    )).single['n']! as int;
    final now = _clock.now().toUtc().toIso8601String();
    if (pending > 0) {
      await tx.execute(
        '''UPDATE owner_noreply_items
SET unanswered_streak=0,paused=0,pause_reason=NULL,last_response_at=?,updated_at=?
WHERE owner_id=? AND ai_profile_id=? AND (unanswered_streak > 0 OR paused = 1)''',
        [now, now, owner, profile],
      );
    }
    return Ok(<String, Object?>{'cleared': pending});
  });

  Future<Result<Map<String, Object?>>> resume({
    required String owner,
    required String aiId,
    required String sourceKind,
    required String itemId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    if (!countedSources.contains(sourceKind)) {
      return err(FailureCode.invalidArgument, 'Invalid proactive source kind');
    }
    final row = (await tx.query(
      '''SELECT 1 FROM owner_noreply_items
WHERE owner_id=? AND ai_profile_id=? AND source_kind=? AND item_id=?''',
      [owner, profile, sourceKind, itemId],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Proactive item not found');
    await tx.execute(
      '''UPDATE owner_noreply_items
SET unanswered_streak=0,paused=0,pause_reason=NULL,updated_at=?
WHERE owner_id=? AND ai_profile_id=? AND source_kind=? AND item_id=?''',
      [
        _clock.now().toUtc().toIso8601String(),
        owner,
        profile,
        sourceKind,
        itemId,
      ],
    );
    return Ok(<String, Object?>{'paused': false});
  });

  Map<String, Object?> _item(Map<String, Object?> row) => <String, Object?>{
    'sourceKind': row['source_kind'],
    'itemId': row['item_id'],
    'deliveredCount': row['delivered_count'],
    'unansweredStreak': row['unanswered_streak'],
    'paused': row['paused'] == 1,
    'pauseReason': row['pause_reason'],
    'lastDeliveredAt': row['last_delivered_at'],
    'lastResponseAt': row['last_response_at'],
  };

  Future<String?> _resolve(Tx tx, String owner, String aiId) async {
    final rows = await tx.query(
      '''SELECT p.id AS profile FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? OR p.account_id=?''',
      [owner, aiId, aiId],
    );
    if (rows.length != 1) return null;
    return rows.single['profile']! as String;
  }
}
