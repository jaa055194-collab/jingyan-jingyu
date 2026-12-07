import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// Trusted composition policy for whether an AI account may be granted access
/// to one canonical friend. The models module deliberately does not import the
/// social implementation; hosts provide the friendship/block check.
typedef ImageGenerationFriendEligibility =
    Future<Result<void>> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String friendAccountId,
    });

/// Composition-owned resolver for the exact canonical AI↔friend direct pair.
typedef ImageGenerationFriendConversationResolver =
    Future<Result<Map<String, Object?>>> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiAccountId,
      required String friendAccountId,
      required Clock clock,
    });

/// Composition-owned delivery entry point. The HTTP layer supplies the
/// authenticated owner and never accepts an AI account or sender id from JSON.
typedef GeneratedImageDeliveryHandler =
    Future<Result<Map<String, Object?>>> Function({
      required String ownerId,
      required String aiProfileId,
      required String generationId,
      required String friendAccountId,
      required String conversationId,
      required String clientMsgId,
    });

/// The persisted owner decision for one (AI profile, friend account) pair.
/// Revoked rows remain readable as history; they never authorize a send.
final class ImageGenerationFriendGrant {
  const ImageGenerationFriendGrant({
    required this.ownerId,
    required this.aiProfileId,
    required this.friendAccountId,
    required this.grantedBy,
    required this.grantedAt,
    required this.revokedBy,
    required this.revokedAt,
  });

  final String ownerId;
  final String aiProfileId;
  final String friendAccountId;
  final String grantedBy;
  final String grantedAt;
  final String? revokedBy;
  final String? revokedAt;

  bool get active => revokedAt == null;

  Map<String, Object?> toJson() => {
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'friendAccountId': friendAccountId,
    'grantedBy': grantedBy,
    'grantedAt': grantedAt,
    'revokedBy': revokedBy,
    'revokedAt': revokedAt,
    'active': active,
  };

  static ImageGenerationFriendGrant fromRow(Map<String, Object?> row) =>
      ImageGenerationFriendGrant(
        ownerId: row['owner_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        friendAccountId: row['friend_account_id']! as String,
        grantedBy: row['granted_by']! as String,
        grantedAt: row['granted_at']! as String,
        revokedBy: row['revoked_by'] as String?,
        revokedAt: row['revoked_at'] as String?,
      );
}

/// Trusted generation/source identity used by the composition delivery path.
final class ImageGenerationDeliveryAuthorization {
  const ImageGenerationDeliveryAuthorization({
    required this.ownerId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.friendAccountId,
    required this.sourceAttachmentId,
  });

  final String ownerId;
  final String aiProfileId;
  final String aiAccountId;
  final String friendAccountId;
  final String sourceAttachmentId;
}

/// Owner-scoped grant authority. The authenticated owner is the grantor; no
/// owner, AI account, or grantor id is accepted from request JSON.
final class ImageGenerationFriendGrantService {
  ImageGenerationFriendGrantService.forOwner({
    required String ownerId,
    required Database db,
    required Clock clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner'),
       _db = db,
       _clock = clock;

  final String _ownerId;
  final Database _db;
  final Clock _clock;

  static const _select = '''
SELECT owner_id,ai_profile_id,friend_account_id,granted_by,granted_at,
       revoked_by,revoked_at
FROM image_generation_friend_grants''';

  Future<Result<({String aiAccountId})>> _ownedActiveAiInTx(
    Tx tx,
    AiId ai,
  ) async {
    final rows = await tx.query(
      '''
SELECT a.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE p.id=?''',
      [_ownerId, ai.value],
    );
    return rows.isEmpty
        ? err(FailureCode.notFound, 'AI identity not found')
        : Ok((aiAccountId: rows.single['id']! as String));
  }

  Future<Result<List<ImageGenerationFriendGrant>>> list(AiId ai) =>
      _db.transaction((tx) async {
        final owned = await _ownedActiveAiInTx(tx, ai);
        if (owned.isErr) return Err(owned.failureOrNull!);
        final rows = await tx.query(
          '$_select WHERE owner_id=? AND ai_profile_id=? '
          'ORDER BY friend_account_id',
          [_ownerId, ai.value],
        );
        return Ok(rows.map(ImageGenerationFriendGrant.fromRow).toList());
      });

  /// Records the owner's grant. Repeating an active grant is idempotent and
  /// preserves its original grantor/timestamp. Granting after revocation starts
  /// a fresh active period; the grant row stores the latest decision and the
  /// audit log retains each grant/revoke mutation.
  Future<Result<ImageGenerationFriendGrant>> grant(
    AiId ai,
    AccountId friend, {
    required ImageGenerationFriendEligibility eligibility,
  }) => _db.transaction((tx) async {
    final owned = await _ownedActiveAiInTx(tx, ai);
    if (owned.isErr) return Err(owned.failureOrNull!);
    if (friend.value == owned.value.aiAccountId || friend.value == _ownerId) {
      return err(FailureCode.invalidArgument, 'Invalid grant target');
    }
    final allowed = await eligibility(
      tx,
      ownerAccountId: _ownerId,
      aiAccountId: owned.value.aiAccountId,
      friendAccountId: friend.value,
    );
    if (allowed.isErr) return Err(allowed.failureOrNull!);

    final existing = await tx.query(
      '$_select WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?',
      [_ownerId, ai.value, friend.value],
    );
    if (existing.isNotEmpty) {
      final current = ImageGenerationFriendGrant.fromRow(existing.single);
      if (current.active) return Ok(current);
    }
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO image_generation_friend_grants
(owner_id,ai_profile_id,friend_account_id,granted_by,granted_at,revoked_by,revoked_at)
VALUES(?,?,?,?,?,NULL,NULL)
ON CONFLICT(owner_id,ai_profile_id,friend_account_id) DO UPDATE SET
 granted_by=excluded.granted_by,granted_at=excluded.granted_at,
 revoked_by=NULL,revoked_at=NULL''',
      [_ownerId, ai.value, friend.value, _ownerId, now],
    );
    return Ok(
      ImageGenerationFriendGrant(
        ownerId: _ownerId,
        aiProfileId: ai.value,
        friendAccountId: friend.value,
        grantedBy: _ownerId,
        grantedAt: now,
        revokedBy: null,
        revokedAt: null,
      ),
    );
  });

  /// Revokes an existing grant and records who/when. Repeating a revocation is
  /// idempotent; revoking a pair that never existed is unavailable, not a
  /// fabricated revoked-history row.
  Future<Result<ImageGenerationFriendGrant>> revoke(
    AiId ai,
    AccountId friend,
  ) => _db.transaction((tx) async {
    final owned = await _ownedActiveAiInTx(tx, ai);
    if (owned.isErr) return Err(owned.failureOrNull!);
    final rows = await tx.query(
      '$_select WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?',
      [_ownerId, ai.value, friend.value],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Grant not found');
    final current = ImageGenerationFriendGrant.fromRow(rows.single);
    if (!current.active) return Ok(current);
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''UPDATE image_generation_friend_grants
SET revoked_by=?,revoked_at=?
WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?''',
      [_ownerId, now, _ownerId, ai.value, friend.value],
    );
    return Ok(
      ImageGenerationFriendGrant(
        ownerId: current.ownerId,
        aiProfileId: current.aiProfileId,
        friendAccountId: current.friendAccountId,
        grantedBy: current.grantedBy,
        grantedAt: current.grantedAt,
        revokedBy: _ownerId,
        revokedAt: now,
      ),
    );
  });

  /// Resolves or creates the exact canonical AI↔friend direct pair only after
  /// the owner has granted the pair and current friendship policy allows it.
  /// The resolver runs in this same transaction, making open/reopen idempotent.
  Future<Result<Map<String, Object?>>> openFriendConversation(
    AiId ai,
    AccountId friend, {
    required ImageGenerationFriendEligibility eligibility,
    required ImageGenerationFriendConversationResolver resolver,
  }) => _db.transaction((tx) async {
    final owned = await _ownedActiveAiInTx(tx, ai);
    if (owned.isErr) return Err(owned.failureOrNull!);
    if (friend.value == owned.value.aiAccountId || friend.value == _ownerId) {
      return err(FailureCode.invalidArgument, 'Invalid grant target');
    }
    final allowed = await eligibility(
      tx,
      ownerAccountId: _ownerId,
      aiAccountId: owned.value.aiAccountId,
      friendAccountId: friend.value,
    );
    if (allowed.isErr) return Err(allowed.failureOrNull!);
    final active = await tx.query(
      '''SELECT 1 FROM image_generation_friend_grants
WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?
 AND revoked_at IS NULL''',
      [_ownerId, ai.value, friend.value],
    );
    if (active.isEmpty) {
      return err(FailureCode.forbidden, 'Friend image grant unavailable');
    }
    return resolver(
      tx,
      ownerAccountId: _ownerId,
      aiAccountId: owned.value.aiAccountId,
      friendAccountId: friend.value,
      clock: _clock,
    );
  });

  /// Authorizes one owner-triggered delivery before any attachment is copied.
  static Future<Result<ImageGenerationDeliveryAuthorization>>
  authorizeDeliveryInTransaction(
    Tx tx, {
    required String ownerId,
    required AiId aiProfileId,
    required String generationId,
    required String friendAccountId,
  }) async {
    final rows = await tx.query(
      '''
SELECT g.owner_id,g.ai_profile_id,g.ai_account_id,g.attachment_id
FROM image_generations g
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_id
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE g.id=? AND g.owner_id=? AND g.ai_profile_id=?
 AND g.status='completed' AND g.attachment_id IS NOT NULL''',
      [generationId, ownerId, aiProfileId.value],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'Generation not found');
    }
    final row = rows.single;
    // The existing on_user_request owner↔own-AI path needs its explicit direct
    // consent (checked by composition), not a synthetic per-friend grant.
    if (friendAccountId != ownerId) {
      final active = await tx.query(
        '''SELECT 1 FROM image_generation_friend_grants
WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?
 AND revoked_at IS NULL''',
        [ownerId, aiProfileId.value, friendAccountId],
      );
      if (active.isEmpty) {
        return err(FailureCode.forbidden, 'Friend image grant unavailable');
      }
    }
    return Ok(
      ImageGenerationDeliveryAuthorization(
        ownerId: ownerId,
        aiProfileId: aiProfileId.value,
        aiAccountId: row['ai_account_id']! as String,
        friendAccountId: friendAccountId,
        sourceAttachmentId: row['attachment_id']! as String,
      ),
    );
  }

  /// Final same-transaction check used by canonical persistence. It cannot be
  /// bypassed by calling the message store directly: the sender must be the
  /// generation's AI account. A friend needs an active owner grant; the owner
  /// target instead requires exact direct consent in the composition guard.
  static Future<Result<ImageGenerationDeliveryAuthorization>>
  authorizeGeneratedMessageInTransaction(
    Tx tx, {
    required String generationId,
    required String senderId,
    required String friendAccountId,
  }) async {
    final rows = await tx.query(
      '''
SELECT g.owner_id,g.ai_profile_id,g.attachment_id FROM image_generations g
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_id
JOIN account owner ON owner.id=o.operator_id
 AND owner.kind='human' AND owner.disabled=0
WHERE g.id=? AND g.status='completed' AND g.attachment_id IS NOT NULL
 AND g.ai_account_id=?''',
      [generationId, senderId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.forbidden, 'Generated image send unavailable');
    }
    final generation = rows.single;
    final authorization = ImageGenerationDeliveryAuthorization(
      ownerId: generation['owner_id']! as String,
      aiProfileId: generation['ai_profile_id']! as String,
      aiAccountId: senderId,
      friendAccountId: friendAccountId,
      sourceAttachmentId: generation['attachment_id']! as String,
    );
    if (generation['owner_id'] == friendAccountId) return Ok(authorization);
    final active = await tx.query(
      '''SELECT 1 FROM image_generation_friend_grants
WHERE owner_id=? AND ai_profile_id=? AND friend_account_id=?
 AND revoked_at IS NULL''',
      [generation['owner_id'], generation['ai_profile_id'], friendAccountId],
    );
    return active.isEmpty
        ? err(FailureCode.forbidden, 'Generated image send unavailable')
        : Ok(authorization);
  }
}
