import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// Owner meme library: default off, per AI, with frequency control.
///
/// A meme can be a proactive candidate only when it is enabled, its own
/// cooldown window has elapsed, the per-AI daily cap is not reached and the
/// noreply per-item pause (migration 635, when present) has not paused it.
/// Scheduled deliveries are never counted as unanswered; this service records
/// only explicit meme uses.
final class OwnerMemeLibrary {
  OwnerMemeLibrary({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  static const int defaultCooldownMinutes = 720;
  static const int dailyCap = 2;

  Future<Result<Map<String, Object?>>> list({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    return Ok(await _projection(tx, owner, profile));
  });

  Future<Result<Map<String, Object?>>> candidates({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    final projection = await _projection(tx, owner, profile);
    final items = (projection['items']! as List).cast<Map<String, Object?>>();
    return Ok(<String, Object?>{
      'available': true,
      'dailyCap': dailyCap,
      'dailyUses': projection['dailyUses'],
      'candidates': <Map<String, Object?>>[
        for (final item in items)
          if (item['eligible'] == true) item,
      ],
      'items': items,
    });
  });

  Future<Result<Map<String, Object?>>> setEnabled({
    required String owner,
    required String aiId,
    required String memeId,
    required int expectedRevision,
    required bool enabled,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    final row = (await tx.query(
      'SELECT revision FROM owner_meme_library'
      ' WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [memeId, owner, profile],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Meme not found');
    if (row['revision'] != expectedRevision) {
      return err(FailureCode.conflict, 'Meme revision changed');
    }
    await tx.execute(
      'UPDATE owner_meme_library SET enabled=?,revision=revision+1,updated_at=?'
      ' WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [
        enabled ? 1 : 0,
        _clock.now().toUtc().toIso8601String(),
        memeId,
        owner,
        profile,
      ],
    );
    return Ok(<String, Object?>{
      'memeId': memeId,
      'enabled': enabled,
      'revision': expectedRevision + 1,
    });
  });

  Future<Result<Map<String, Object?>>> recordUse({
    required String owner,
    required String aiId,
    required String memeId,
  }) => _database.transaction((tx) async {
    final profile = await _resolve(tx, owner, aiId);
    if (profile == null) return err(FailureCode.notFound, 'AI not found');
    final row = (await tx.query(
      'SELECT enabled FROM owner_meme_library'
      ' WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [memeId, owner, profile],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Meme not found');
    if (row['enabled'] != 1) {
      return err(FailureCode.conflict, 'Meme is not enabled');
    }
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      'UPDATE owner_meme_library SET last_used_at=?,updated_at=?'
      ' WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [now, now, memeId, owner, profile],
    );
    await tx.execute(
      'INSERT INTO owner_meme_uses(id,owner_id,ai_profile_id,meme_id,used_at)'
      ' VALUES(?,?,?,?,?)',
      ['$memeId-$now', owner, profile, memeId, now],
    );
    return Ok(<String, Object?>{'memeId': memeId, 'usedAt': now});
  });

  Future<Map<String, Object?>> _projection(
    Tx tx,
    String owner,
    String profile,
  ) async {
    final now = _clock.now().toUtc();
    final dayStart = DateTime.utc(now.year, now.month, now.day);
    final uses = (await tx.query(
      'SELECT COUNT(*) AS n FROM owner_meme_uses'
      ' WHERE owner_id=? AND ai_profile_id=? AND used_at >= ?',
      [owner, profile, dayStart.toIso8601String()],
    )).single['n']! as int;
    final paused = await _pausedItems(tx, owner, profile);
    final rows = await tx.query(
      '''SELECT id,trigger_terms,semantic_description,response_template,source_at,
enabled,revision,cooldown_minutes,last_used_at FROM owner_meme_library
WHERE owner_id=? AND ai_profile_id=? ORDER BY id''',
      [owner, profile],
    );
    final capReached = uses >= dailyCap;
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['id']! as String;
      final enabled = row['enabled'] == 1;
      final cooldown = row['cooldown_minutes']! as int;
      final lastUsed = row['last_used_at'] as String?;
      String reason = 'eligible';
      String? nextEligibleAt;
      if (!enabled) {
        reason = 'disabled';
      } else if (paused.contains(id)) {
        reason = 'paused_unanswered';
      } else if (lastUsed != null) {
        final next = DateTime.parse(lastUsed).toUtc().add(
          Duration(minutes: cooldown),
        );
        if (next.isAfter(now)) {
          reason = 'cooldown';
          nextEligibleAt = next.toIso8601String();
        }
      }
      if (reason == 'eligible' && capReached) {
        reason = 'daily_cap_reached';
        nextEligibleAt = dayStart.add(const Duration(days: 1)).toIso8601String();
      }
      items.add(<String, Object?>{
        'memeId': id,
        'triggerTerms': row['trigger_terms'],
        'semanticDescription': row['semantic_description'],
        'responseTemplate': row['response_template'],
        'sourceAt': row['source_at'],
        'enabled': enabled,
        'revision': row['revision'],
        'cooldownMinutes': cooldown,
        'lastUsedAt': lastUsed,
        'nextEligibleAt': nextEligibleAt,
        'reason': reason,
        'eligible': reason == 'eligible',
      });
    }
    return <String, Object?>{
      'available': true,
      'dailyCap': dailyCap,
      'dailyUses': uses,
      'items': items,
    };
  }

  Future<Set<String>> _pausedItems(Tx tx, String owner, String profile) async {
    final installed = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_noreply_items'",
    )).isNotEmpty;
    if (!installed) return const <String>{};
    final rows = await tx.query(
      'SELECT item_id FROM owner_noreply_items'
      ' WHERE owner_id=? AND ai_profile_id=? AND paused=1',
      [owner, profile],
    );
    return {for (final row in rows) row['item_id']! as String};
  }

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
