import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// The three owner-facing recall tiers. `safe` is the product default and keeps
/// the existing behaviour: a negative is never injected.
enum RecallPreset {
  /// 稳妥：现状，负例绝不注入。
  safe,

  /// 均衡：召回明显更好，拒答率仍然高。
  balanced,

  /// 记忆优先：召回最高，但可能夹带不相关内容。
  memoryFirst;

  static RecallPreset? parse(String? value) {
    for (final preset in RecallPreset.values) {
      if (preset.name == value) return preset;
    }
    return null;
  }
}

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

  /// Owner-only read (and optional CAS write) of the per-AI switch and tier.
  Future<Result<Map<String, Object?>>> settings({
    required String owner,
    required String aiId,
    ({int expectedRevision, bool enabled, RecallPreset? preset})? write,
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
    final nextPreset =
        write.preset ??
        RecallPreset.parse(row?['preset'] as String?) ??
        RecallPreset.safe;
    final now = _clock.now().toUtc().toIso8601String();
    try {
      await tx.execute(
        '''
INSERT INTO owner_recall_authorization(owner_id,ai_profile_id,enabled,revision,updated_at,preset)
VALUES(?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
enabled=excluded.enabled,revision=excluded.revision,updated_at=excluded.updated_at,preset=excluded.preset''',
        [owner, profile, write.enabled ? 1 : 0, next, now, nextPreset.name],
      );
    } catch (_) {
      // A database that has not run migration 638 has no preset column. The
      // owner must get a clear, actionable error instead of a server crash,
      // and the tier must never be silently dropped.
      return err(
        FailureCode.unavailable,
        'Recall authorization schema is out of date; run pending migrations',
      );
    }
    await tx.execute(
      'INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
      [
        now,
        owner,
        'owner_recall_authorization.settings',
        'ai_profile',
        profile,
        '{"enabled":${write.enabled ? 'true' : 'false'},'
            '"preset":"${nextPreset.name}","revision":$next}',
      ],
    );
    return Ok(_render(next, await _row(tx, owner, profile)));
  });

  /// The stored tier for this owner+AI, or `safe` when there is no row.
  Future<RecallPreset> presetFor({
    required String owner,
    required String aiId,
  }) async {
    final profile = await _database.transaction(
      (tx) => _resolveProfile(tx, owner, aiId),
    );
    if (profile == null) return RecallPreset.safe;
    final row = await _database.transaction((tx) => _row(tx, owner, profile));
    return RecallPreset.parse(row?['preset'] as String?) ?? RecallPreset.safe;
  }

  /// True only when the owner has explicitly enabled recall for this AI.
  /// Anything else (no row, disabled, unknown or ambiguous AI) denies.
  ///
  /// The live grant, its recipient and its revision are re-checked separately
  /// by the recall service's own grant verifier, so a revoked or re-bound
  /// grant stops recall even when this switch is still on.
  Future<bool> isAuthorizedInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
  }) async {
    final profile = await _resolveProfile(tx, ownerAccountId, aiProfileId);
    if (profile == null || profile != aiProfileId) return false;
    final row = await _row(tx, ownerAccountId, profile);
    return row != null && row['enabled'] == 1;
  }

  Map<String, Object?> _render(int revision, Map<String, Object?>? row) => {
    'revision': revision,
    'enabled': row != null && row['enabled'] == 1,
    'preset':
        (RecallPreset.parse(row?['preset'] as String?) ?? RecallPreset.safe)
            .name,
    'defaults': row == null,
    'updatedAt': row?['updated_at'] as String?,
  };

  Future<Map<String, Object?>?> _row(Tx tx, String owner, String profile) async {
    try {
      return (await tx.query(
        'SELECT enabled,revision,updated_at,preset FROM owner_recall_authorization WHERE owner_id=? AND ai_profile_id=?',
        [owner, profile],
      )).singleOrNull;
    } catch (_) {
      // Pre-638 schema: the preset column does not exist yet, so the tier is
      // the product default. Reading still never writes a row.
      return (await tx.query(
        'SELECT enabled,revision,updated_at FROM owner_recall_authorization WHERE owner_id=? AND ai_profile_id=?',
        [owner, profile],
      )).singleOrNull;
    }
  }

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
