import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// One owner-visible skipped message record. Carries no message body in the HTTP
/// surface: the excerpt is retained encrypted for audit and may be shown later.
final class SkippedMessage {
  const SkippedMessage({
    required this.id,
    required this.at,
    required this.conversationId,
    required this.senderAccountId,
    required this.policy,
    required this.reason,
    required this.streak,
    required this.answered,
  });

  final int id;
  final DateTime at;
  final String conversationId;
  final String senderAccountId;
  final ReplyPolicy policy;
  final String reason;
  final int streak;
  final bool answered;

  Map<String, Object?> toJson() => {
    'id': id,
    'at': at.toUtc().toIso8601String(),
    'conversationId': conversationId,
    'senderAccountId': senderAccountId,
    'policy': policy.wireName,
    'reason': reason,
  };
}

/// Newest-first bounded page plus the retained total for this owner/AI.
final class SkippedMessagesPage {
  SkippedMessagesPage({
    required List<SkippedMessage> items,
    required this.total,
  }) : items = List<SkippedMessage>.unmodifiable(items);

  final List<SkippedMessage> items;
  final int total;
}

/// Owner/AI-scoped skipped-message ledger (Migration 613).
///
/// The table is bounded: at most [maxRetained] rows per owner/AI, pruning oldest
/// on insert. Reason and a bounded message excerpt are stored encrypted; only
/// metadata columns are plaintext. `streak` counts consecutive skips by the same
/// sender in the same conversation; a later reply marks the chain answered so the
/// next skip starts again at 1.
final class SkippedMessagesStore {
  SkippedMessagesStore.forOwner({
    required String ownerId,
    required this.database,
    required this.cipher,
    required this.clock,
  }) : _ownerId = validateId(ownerId, kind: 'owner');

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final String _ownerId;

  /// Retained rows per owner/AI before the oldest are pruned.
  static const int maxRetained = 1000;

  /// Reason text cap (Unicode code points).
  static const int maxReasonCodePoints = 2000;

  /// Encrypted excerpt cap (Unicode code points).
  static const int maxExcerptCodePoints = 500;

  static final _control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');

  String _aad(String ai, int id) =>
      jsonEncode([_ownerId, ai, id, 'ai_skipped_messages']);

  /// Inserts one skip record inside the caller's transaction.
  ///
  /// The caller is a trusted boundary that already revalidated the live grant in
  /// the same transaction; this method validates only typed input and bounds.
  Future<void> recordInTx(
    Tx tx, {
    required AiId ai,
    required String conversationId,
    required String senderAccountId,
    required ReplyPolicy policy,
    required String reason,
    required String excerpt,
  }) async {
    validateId(conversationId, kind: 'conversation');
    validateId(senderAccountId, kind: 'sender');
    final boundedReason = _bounded(reason, maxReasonCodePoints, 'reason');
    final boundedExcerpt = _bounded(
      excerpt,
      maxExcerptCodePoints,
      'excerpt',
      allowEmpty: true,
    );
    final last = await tx.query(
      '''
SELECT streak,answered FROM ai_skipped_messages
WHERE owner_id=? AND ai_profile_id=? AND conversation_id=? AND sender_account_id=?
ORDER BY id DESC LIMIT 1
''',
      [_ownerId, ai.value, conversationId, senderAccountId],
    );
    final streak = last.isEmpty || last.single['answered'] == 1
        ? 1
        : (last.single['streak'] as int) + 1;
    final at = clock.now().toUtc();
    // Transactions are serialized by the storage layer; choose the row id first
    // so the ciphertext can be bound to it in a single insert.
    final idRows = await tx.query(
      'SELECT COALESCE(MAX(id),0)+1 AS id FROM ai_skipped_messages',
    );
    final id = idRows.single['id'] as int;
    final inserted = await tx.execute(
      '''
INSERT INTO ai_skipped_messages
(id,owner_id,ai_profile_id,at,conversation_id,sender_account_id,policy,streak,answered,
 encrypted_reason,encrypted_excerpt)
VALUES (?,?,?,?,?,?,?,?,?,?,?)
''',
      [
        id,
        _ownerId,
        ai.value,
        at.toIso8601String(),
        conversationId,
        senderAccountId,
        policy.wireName,
        streak,
        0,
        cipher.encrypt(boundedReason, aad: _aad(ai.value, id)),
        cipher.encrypt(boundedExcerpt, aad: _aad(ai.value, id)),
      ],
    );
    if (inserted != 1) throw StateError('Invalid skipped message insert');
    await tx.execute(
      '''
DELETE FROM ai_skipped_messages
WHERE owner_id=? AND ai_profile_id=? AND id NOT IN (
  SELECT id FROM ai_skipped_messages
  WHERE owner_id=? AND ai_profile_id=? ORDER BY id DESC LIMIT ?
)
''',
      [_ownerId, ai.value, _ownerId, ai.value, maxRetained],
    );
  }

  /// Marks the current unanswered skip chain as answered after a reply goes out.
  Future<void> noteReplyInTx(
    Tx tx, {
    required AiId ai,
    required String conversationId,
    required String senderAccountId,
  }) async {
    validateId(conversationId, kind: 'conversation');
    validateId(senderAccountId, kind: 'sender');
    await tx.execute(
      '''
UPDATE ai_skipped_messages SET answered=1
WHERE owner_id=? AND ai_profile_id=? AND conversation_id=? AND sender_account_id=?
 AND answered=0
''',
      [_ownerId, ai.value, conversationId, senderAccountId],
    );
  }

  /// Consecutive skips for this owner/AI (0 once a reply reset the chain).
  Future<Result<int>> currentStreak(AiId ai) => _withAi(
    ai,
    (tx) async {
      final rows = await tx.query(
        '''
SELECT streak,answered FROM ai_skipped_messages
WHERE owner_id=? AND ai_profile_id=? ORDER BY id DESC LIMIT 1
''',
        [_ownerId, ai.value],
      );
      return Ok(
        rows.isEmpty || rows.single['answered'] == 1
            ? 0
            : rows.single['streak'] as int,
      );
    },
  );

  Future<Result<SkippedMessagesPage>> list(AiId ai, {int limit = 50}) {
    if (limit < 1 || limit > 100) {
      return Future.value(
        err(FailureCode.invalidArgument, 'Invalid skipped message limit'),
      );
    }
    return _withAi(ai, (tx) async {
      final totalRows = await tx.query(
        'SELECT COUNT(*) AS total FROM ai_skipped_messages WHERE owner_id=? AND ai_profile_id=?',
        [_ownerId, ai.value],
      );
      final rows = await tx.query(
        '''
SELECT id,at,conversation_id,sender_account_id,policy,streak,answered,
       encrypted_reason
FROM ai_skipped_messages
WHERE owner_id=? AND ai_profile_id=? ORDER BY id DESC LIMIT ?
''',
        [_ownerId, ai.value, limit],
      );
      final items = <SkippedMessage>[];
      for (final row in rows) {
        final id = row['id'] as int;
        final sealed = row['encrypted_reason'] as String;
        final opened = cipher.decrypt(sealed, aad: _aad(ai.value, id));
        if (opened case Err<String>()) {
          return err(
            FailureCode.internal,
            'Invalid stored skipped message',
          );
        }
        items.add(
          SkippedMessage(
            id: id,
            at: DateTime.parse(row['at'] as String),
            conversationId: row['conversation_id'] as String,
            senderAccountId: row['sender_account_id'] as String,
            policy: ReplyPolicy.parse(row['policy']),
            reason: opened.value,
            streak: row['streak'] as int,
            answered: row['answered'] == 1,
          ),
        );
      }
      return Ok(
        SkippedMessagesPage(
          items: items,
          total: totalRows.single['total'] as int,
        ),
      );
    });
  }

  /// Clears the retained ledger for this owner/AI and returns the row count.
  Future<Result<int>> clear(AiId ai) => _withAi(ai, (tx) async {
    final removed = await tx.execute(
      'DELETE FROM ai_skipped_messages WHERE owner_id=? AND ai_profile_id=?',
      [_ownerId, ai.value],
    );
    return Ok(removed);
  });

  Future<Result<T>> _withAi<T>(
    AiId ai,
    Future<Result<T>> Function(Tx tx) operation,
  ) => database.transaction((tx) async {
    // Recheck canonical ownership in the same transaction as every read/clear.
    final identity = await tx.query(
      '''
SELECT a.id AS ai_account_id
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
      [ai.value, _ownerId],
    );
    if (identity.isEmpty) {
      return err<T>(FailureCode.notFound, 'AI profile not found');
    }
    return operation(tx);
  });

  String _bounded(
    String value,
    int maxCodePoints,
    String field, {
    bool allowEmpty = false,
  }) {
    if ((!allowEmpty && value.trim().isEmpty) ||
        value.runes.length > maxCodePoints ||
        _control.hasMatch(value)) {
      throw FormatException('Invalid skipped message $field');
    }
    return value;
  }
}