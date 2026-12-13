import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'about_me.dart';

/// One turn's about-me context use: the bounded summary plus the exact
/// recipient incarnation and settings revision it was read under.
///
/// The summary is owner-saved profile text, never a source-message quote, so it
/// needs no source stamp. The switch and the recipient are still re-checked
/// before the model call and again inside the publish transaction.
final class OwnerAboutMeContextUse {
  const OwnerAboutMeContextUse({
    required this.revision,
    required this.summary,
    required this.providerId,
    required this.model,
    required this.baseUrl,
  });

  /// User-role segment kind for the owner's own B2 direct reply.
  static const kind = 'untrusted_owner_about_me';

  final int revision;
  final String summary;
  final String providerId;
  final String model;
  final String baseUrl;

  bool matchesRecipient(String providerId, String model, String baseUrl) =>
      providerId == this.providerId &&
      model == this.model &&
      baseUrl == this.baseUrl;
}

/// Per-owner, per-AI switch for injecting the saved ≤120-character "about me"
/// summary into that AI's ordinary private-chat S2 reply.
///
/// Default is **enabled** (a missing row means enabled, revision 0) and reading
/// never writes a row. The summary itself stays owned by [AboutMeService]; this
/// service only stores the switch and re-checks it and the live chat recipient
/// before the model call and inside the publish transaction.
///
/// The public entry points accept either the AI **profile** id or the AI
/// **account** id (the about-me routes are account-scoped) and resolve it to
/// exactly one owned profile, failing closed on zero or ambiguous matches.
final class OwnerAboutMeContext {
  OwnerAboutMeContext({
    required Database database,
    required Clock clock,
    required AboutMeService aboutMe,
  }) : _database = database,
       _clock = clock,
       _aboutMe = aboutMe;

  final Database _database;
  final Clock _clock;
  final AboutMeService _aboutMe;

  static const int maxSummaryBytes = 512;

  /// Owner-only read (and optional CAS write) of the per-AI switch.
  ///
  /// A read never creates a row: a never-touched AI returns the product default
  /// `enabled: true`, `revision: 0`, `defaults: true`.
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
        'Invalid about-me context revision',
      );
    }
    if (write.expectedRevision != revision) {
      return err(FailureCode.conflict, 'About-me context revision changed');
    }
    final next = revision + 1;
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO owner_about_me_context(owner_id,ai_profile_id,enabled,revision,updated_at)
VALUES(?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
enabled=excluded.enabled,revision=excluded.revision,updated_at=excluded.updated_at''',
      [owner, profile, write.enabled ? 1 : 0, next, now],
    );
    await tx.execute(
      'INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
      [
        now,
        owner,
        'owner_about_me_context.settings',
        'ai_profile',
        profile,
        '{"enabled":${write.enabled ? 'true' : 'false'},"revision":$next}',
      ],
    );
    return Ok(_render(next, await _row(tx, owner, profile)));
  });

  /// Reads the switch and, when it is on and a profile summary exists, returns
  /// the bounded turn use with the live chat recipient captured in the same
  /// transaction. Returns `null` when the switch is off, no summary exists or
  /// no live chat recipient can be resolved.
  Future<Result<OwnerAboutMeContextUse?>> forTurnInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required String aiAccountId,
  }) async {
    final profile = await _resolveProfile(tx, owner, aiId);
    if (profile == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final account = await _profileAccount(tx, profile);
    if (account != aiAccountId) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = await _row(tx, owner, profile);
    final enabled = row == null || row['enabled'] == 1;
    if (!enabled) return const Ok(null);
    final recipient = await _liveRecipient(tx, owner, profile);
    if (recipient == null) return const Ok(null);
    final summary = await _aboutMe.summaryForPromptInTransaction(
      tx,
      ownerAccountId: owner,
      aiAccountId: aiAccountId,
    );
    if (summary.isErr) return Err(summary.failureOrNull!);
    final text = summary.value;
    if (text == null || text.trim().isEmpty) return const Ok(null);
    return Ok(
      OwnerAboutMeContextUse(
        revision: row?['revision'] as int? ?? 0,
        summary: text,
        providerId: recipient.providerId,
        model: recipient.model,
        baseUrl: recipient.baseUrl,
      ),
    );
  }

  /// True when the switch is still on at the same revision and the live chat
  /// recipient still equals the captured one. Callers use it before the model
  /// call and again inside the publish transaction.
  Future<bool> isFreshInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required OwnerAboutMeContextUse use,
  }) async {
    final profile = await _resolveProfile(tx, owner, aiId);
    if (profile == null) return false;
    final row = await _row(tx, owner, profile);
    if (row != null && row['enabled'] != 1) return false;
    if ((row?['revision'] as int? ?? 0) != use.revision) return false;
    final recipient = await _liveRecipient(tx, owner, profile);
    return recipient != null &&
        recipient.providerId == use.providerId &&
        recipient.model == use.model &&
        recipient.baseUrl == use.baseUrl;
  }

  Map<String, Object?> _render(int revision, Map<String, Object?>? row) => {
    'revision': revision,
    'enabled': row == null || row['enabled'] == 1,
    'defaults': row == null,
    'updatedAt': row?['updated_at'] as String?,
  };

  Future<Map<String, Object?>?> _row(Tx tx, String owner, String profile) async =>
      (await tx.query(
        'SELECT enabled,revision,updated_at FROM owner_about_me_context WHERE owner_id=? AND ai_profile_id=?',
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

  Future<String?> _profileAccount(Tx tx, String profile) async =>
      (await tx.query('SELECT account_id FROM ai_profile WHERE id=?', [
        profile,
      ])).singleOrNull?['account_id'] as String?;

  /// The live chat recipient for this owner+AI: an explicit per-AI binding
  /// first, then the owner-wide account default. A provider that is disabled or
  /// lacks the `chat` capability is not a recipient.
  Future<({String providerId, String model, String baseUrl})?> _liveRecipient(
    Tx tx,
    String owner,
    String profile,
  ) async {
    final rows = await tx.query(
      '''
SELECT p.id AS provider_id, b.model AS model, p.base_url AS base_url
FROM model_bindings b
JOIN providers p ON p.owner_id=b.owner_id AND p.id=b.provider_id AND p.enabled=1
WHERE b.owner_id=? AND b.ai_profile_id=? AND b.capability='chat'
  AND EXISTS(SELECT 1 FROM json_each(p.capabilities) WHERE value='chat')
UNION ALL
SELECT p.id AS provider_id, d.model AS model, p.base_url AS base_url
FROM model_account_defaults d
JOIN providers p ON p.owner_id=d.owner_id AND p.id=d.provider_id AND p.enabled=1
WHERE d.owner_id=? AND d.capability='chat'
  AND EXISTS(SELECT 1 FROM json_each(p.capabilities) WHERE value='chat')''',
      [owner, profile, owner],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final providerId = row['provider_id'];
    final model = row['model'];
    final baseUrl = row['base_url'];
    if (providerId is! String || model is! String || baseUrl is! String) {
      return null;
    }
    return (providerId: providerId, model: model, baseUrl: baseUrl);
  }
}
