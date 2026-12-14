import 'package:jingyu_core/jingyu_core.dart';

import '../../social/owner_ai_direct_consent.dart';
import '../../storage/database.dart';

/// Per-owner, per-AI switch that authorises the recall purposes for this AI.
///
/// Default is **disabled**: a missing row means denied, and reading never
/// writes a row. Turning it on is an explicit owner action with its own
/// disclosure; every other purpose keeps its own independent authorisation.
final class OwnerRecallAuthorization {
  OwnerRecallAuthorization({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  /// Owner-only read (and optional CAS write) of the per-AI switch.
  Future<Result<Map<String, Object?>>> settings({
    required String owner,
    required String aiId,
    ({int expectedRevision, bool enabled})? write,
  }) => _database.transaction((tx) async {
    final profile = await _resolveProfile(tx, owner, aiId);
    if (profile == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = await _row(tx, owner, profile);
    final revision = row?['revision'] as int? ?? 0;
    if (write == null) {
      return Ok(_render(revision, row));
    }
    if (write.expectedRevision < 0) {
      return err(
        FailureCode.invalidArgument,
        'Invalid recall authorization revision',
      );
    }
    if (write.expectedRevision != revision) {
      return err(FailureCode.conflict, 'Recall authorization revision changed');
    }
    final next = revision + 1;
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO owner_recall_authorization(owner_id,ai_profile_id,enabled,revision,updated_at)
VALUES(?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
enabled=excluded.enabled,revision=excluded.revision,updated_at=excluded.updated_at''',
      [owner, profile, write.enabled ? 1 : 0, next, now],
    );
    await tx.execute(
      'INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
      [
        now,
        owner,
        'owner_recall_authorization.settings',
        'ai_profile',
        profile,
        '{"enabled":${write.enabled ? 'true' : 'false'},"revision":$next}',
      ],
    );
    return Ok(_render(next, await _row(tx, owner, profile)));
  });

  /// True only when the switch is on for this owner+AI **and** the live grant
  /// still matches the request's captured identity and revision. Anything else
  /// (no row, disabled, revoked or re-bound grant) denies the recall.
  Future<bool> isAuthorizedInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
  }) async {
    final profile = await _resolveProfile(tx, ownerAccountId, aiProfileId);
    if (profile == null || profile != aiProfileId) return false;
    final row = await _row(tx, ownerAccountId, profile);
    if (row == null || row['enabled'] != 1) return false;
    final grant = await OwnerAiDirectConsent.resolveInTx(
      tx,
      ownerAccountId: ownerAccountId,
      conversationId: conversationId,
    );
    return grant != null &&
        grant.aiProfileId == aiProfileId &&
        grant.aiAccountId == aiAccountId &&
        grant.revision == grantRevision;
  }

  Map<String, Object?> _render(int revision, Map<String, Object?>? row) => {
    'revision': revision,
    'enabled': row != null && row['enabled'] == 1,
    'defaults': row == null,
    'updatedAt': row?['updated_at'] as String?,
  };

  Future<Map<String, Object?>?> _row(Tx tx, String owner, String profile) async =>
      (await tx.query(
        'SELECT enabled,revision,updated_at FROM owner_recall_authorization WHERE owner_id=? AND ai_profile_id=?',
        [owner, profile],
      )).singleOrNull;

  /// Resolves an AI profile id or AI account id to exactly one owned, enabled
  /// profile of the current human operator. Zero or ambiguous matches fail
  /// closed.
  Future<String?> _resolveProfile(Tx tx, String owner, String aiId) async {
    final rows = await tx.query(
      '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? OR p.account_id=?''',
      [owner, aiId, aiId],
    );
    if (rows.length != 1) return null;
    return rows.single['id'] as String;
  }
}
