import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'creative_adapters.dart';
import 'reports/reports_models.dart';

class CreativeAuthorizationOwnershipException implements Exception {
  const CreativeAuthorizationOwnershipException();
}

/// One owned AI profile's current report/radio authorization. Absent rows mean
/// no grant; [radioEnabled] is false until explicitly enabled.
class CreativeAuthorizationSnapshot {
  const CreativeAuthorizationSnapshot({
    required this.aiProfileId,
    required this.displayName,
    required this.scopes,
    required this.radioEnabled,
  });

  final String aiProfileId;
  final String displayName;
  final Set<CreativeScope> scopes;
  final bool radioEnabled;
}

class SqliteCreativeAuthorizationStore implements CreativeAuthorizationPolicy {
  SqliteCreativeAuthorizationStore({required this.database, Clock? clock})
    : _clock = clock ?? const SystemClock();

  final Database database;
  final Clock _clock;

  Future<void> setAuthorization({
    required String ownerAccountId,
    required String aiProfileId,
    required Set<CreativeScope> scopes,
    required bool radioEnabled,
  }) async {
    // Capture mutable caller input before the transaction is queued or awaits.
    final scopeSnapshot = Set<CreativeScope>.of(scopes);
    await database.transaction((tx) async {
      final owned = await tx.query(
        '''
SELECT 1
FROM ai_profile p
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=?
''',
        [ownerAccountId, aiProfileId],
      );
      if (owned.isEmpty) throw const CreativeAuthorizationOwnershipException();
      await tx.execute(
        'DELETE FROM creative_authorizations WHERE owner_account_id=? AND ai_profile_id=?',
        [ownerAccountId, aiProfileId],
      );
      final grantedAt = _clock.now().toUtc().toIso8601String();
      for (final scope in scopeSnapshot) {
        await tx.execute(
          'INSERT INTO creative_authorizations(owner_account_id, ai_profile_id, scope, granted_at) VALUES(?,?,?,?)',
          [ownerAccountId, aiProfileId, scope.name, grantedAt],
        );
      }
      await tx.execute(
        '''
INSERT INTO creative_radio_authorizations(owner_account_id, ai_profile_id, enabled, updated_at)
VALUES(?,?,?,?)
ON CONFLICT(owner_account_id, ai_profile_id) DO UPDATE SET
 enabled=excluded.enabled, updated_at=excluded.updated_at
''',
        [ownerAccountId, aiProfileId, radioEnabled ? 1 : 0, grantedAt],
      );
    });
  }

  /// One visible profile's current state. A non-owner, removed AI/owner or
  /// unknown profile yields null so the HTTP layer can hide it as 404.
  Future<CreativeAuthorizationSnapshot?> readAuthorization({
    required String ownerAccountId,
    required String aiProfileId,
  }) async {
    final rows = await database.query(
      '$_visibleAuthorizationRows WHERE p.id=? ORDER BY g.scope',
      [ownerAccountId, aiProfileId],
    );
    return _snapshot(rows);
  }

  /// Every AI profile currently owned by [ownerAccountId], including profiles
  /// with no grant. No account from another owner is ever returned.
  Future<List<CreativeAuthorizationSnapshot>> listAuthorizations({
    required String ownerAccountId,
  }) async {
    final rows = await database.query(
      '$_visibleAuthorizationRows ORDER BY p.id, g.scope',
      [ownerAccountId],
    );
    final grouped = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      grouped.putIfAbsent(row['profile_id']! as String, () => []).add(row);
    }
    return List.unmodifiable([
      for (final group in grouped.values) _snapshot(group)!,
    ]);
  }

  CreativeAuthorizationSnapshot? _snapshot(List<Map<String, Object?>> rows) {
    if (rows.isEmpty) return null;
    final first = rows.first;
    final scopes = <CreativeScope>{};
    for (final row in rows) {
      final name = row['scope'];
      if (name is! String) continue;
      for (final scope in CreativeScope.values) {
        if (scope.name == name) scopes.add(scope);
      }
    }
    return CreativeAuthorizationSnapshot(
      aiProfileId: first['profile_id']! as String,
      displayName: first['display_name']! as String,
      scopes: Set.unmodifiable(scopes),
      radioEnabled: first['radio_enabled'] == 1,
    );
  }

  static const _visibleAuthorizationRows = '''
SELECT p.id AS profile_id,
       a.display_name AS display_name,
       g.scope AS scope,
       r.enabled AS radio_enabled
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
LEFT JOIN creative_authorizations g
  ON g.owner_account_id=o.operator_id AND g.ai_profile_id=p.id
LEFT JOIN creative_radio_authorizations r
  ON r.owner_account_id=o.operator_id AND r.ai_profile_id=p.id
''';

  @override
  Future<Set<CreativeScope>> scopesFor({
    required String ownerAccountId,
    required String aiProfileId,
  }) async {
    final rows = await database.query(
      '''
SELECT g.scope
FROM creative_authorizations g
JOIN ai_profile p ON p.id=g.ai_profile_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=?
''',
      [ownerAccountId, aiProfileId],
    );
    final scopes = <CreativeScope>{};
    for (final row in rows) {
      final name = row['scope'] as String;
      for (final scope in CreativeScope.values) {
        if (scope.name == name) scopes.add(scope);
      }
    }
    return scopes;
  }

  @override
  Future<bool> radioEnabledFor({
    required String ownerAccountId,
    required String aiProfileId,
  }) async {
    final rows = await database.query(
      '''
SELECT g.enabled
FROM creative_radio_authorizations g
JOIN ai_profile p ON p.id=g.ai_profile_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=?
''',
      [ownerAccountId, aiProfileId],
    );
    return rows.isNotEmpty && rows.single['enabled'] == 1;
  }
}
