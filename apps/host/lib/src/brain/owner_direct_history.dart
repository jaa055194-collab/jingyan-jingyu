import 'dart:convert';

import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/delete_watermark.dart';

/// One complete published turn: the owner's accepted text and the AI reply that
/// was actually published for it.
final class OwnerDirectHistoryPair {
  const OwnerDirectHistoryPair({
    required this.userMessageId,
    required this.assistantMessageId,
    required this.userSeq,
    required this.assistantSeq,
    required this.user,
    required this.assistant,
    this.userSentAt,
    this.assistantSentAt,
  });

  final String userMessageId;
  final String assistantMessageId;
  final int userSeq;
  final int assistantSeq;
  final String user;
  final String assistant;

  /// Known UTC timestamps from the stored rows; null when a legacy row has no
  /// parseable `sent_at` (T1 renders those as time-unknown, never guessed).
  final DateTime? userSentAt;
  final DateTime? assistantSentAt;

  int get bytes => utf8.encode(user).length + utf8.encode(assistant).length;
}

/// Counts only; never contains message text.
final class OwnerDirectHistoryDiagnostics {
  const OwnerDirectHistoryDiagnostics({
    required this.candidates,
    required this.pairs,
    required this.skippedUnpaired,
    required this.skippedInvisible,
    required this.skippedUndecryptable,
    required this.omittedPairs,
    required this.bytes,
  });

  final int candidates;
  final int pairs;
  final int skippedUnpaired;
  final int skippedInvisible;
  final int skippedUndecryptable;
  final int omittedPairs;
  final int bytes;
}

final class OwnerDirectHistoryResult {
  const OwnerDirectHistoryResult(this.pairs, this.diagnostics);
  final List<OwnerDirectHistoryPair> pairs;
  final OwnerDirectHistoryDiagnostics diagnostics;
}

/// Loads recent complete turns of one canonical owner↔AI direct conversation.
///
/// Pairing is **only** by published reply record: `owner_reply_attempts`
/// (`status='completed'`, `reply_id` present) plus the AI reply's
/// `client_msg_id = request_id`. Adjacent-message guessing is never used, so
/// interleaved replies, proactive messages and unanswered owner texts cannot
/// cross-pair.
///
/// A pair is returned only when **both** sides are `kind='text'`, not recalled,
/// not edited, from the expected sender, below the caller's cutoff seq, not in
/// the excluded batch, and decryptable. Anything else skips the whole pair.
/// Over budget drops the **oldest complete pairs**; no text is ever truncated.
///
/// The caller passes plain ids so this loader stays inside the brain module.
final class OwnerDirectHistory {
  OwnerDirectHistory({required ColumnCipher cipher}) : _cipher = cipher;

  final ColumnCipher _cipher;

  /// Upper bound on scanned attempt rows; keeps the load bounded.
  static const int maxCandidates = 200;

  Future<OwnerDirectHistoryResult> loadInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int beforeSeq,
    required Set<String> excludeMessageIds,
    int maxPairs = 8,
    int maxBytes = 2048,
  }) async {
    final attempts = await tx.query(
      '''
SELECT source_message_id, reply_id, request_id
FROM owner_reply_attempts
WHERE owner_account_id=? AND ai_profile_id=? AND ai_account_id=?
  AND conversation_id=? AND status='completed' AND reply_id IS NOT NULL
ORDER BY rowid DESC
LIMIT ?''',
      [
        ownerAccountId,
        aiProfileId,
        aiAccountId,
        conversationId,
        maxCandidates,
      ],
    );
    var skippedUnpaired = 0;
    var skippedInvisible = 0;
    var skippedUndecryptable = 0;
    // 636: deleted messages never come back through a restored backup either.
    final deleted = await deleteWatermarkTombstonedIdsInTx(
      tx,
      ownerId: ownerAccountId,
      kind: DeleteWatermarkKind.message,
    );
    final pairs = <OwnerDirectHistoryPair>[];
    for (final attempt in attempts) {
      final sourceId = attempt['source_message_id'];
      final replyId = attempt['reply_id'];
      final requestId = attempt['request_id'];
      if (sourceId is! String || replyId is! String || requestId is! String) {
        skippedUnpaired++;
        continue;
      }
      if (deleted.contains(sourceId) || deleted.contains(replyId)) {
        skippedInvisible++;
        continue;
      }
      if (excludeMessageIds.contains(sourceId) ||
          excludeMessageIds.contains(replyId)) {
        skippedUnpaired++;
        continue;
      }
      final user = await _side(
        tx,
        conversationId: conversationId,
        messageId: sourceId,
        senderId: ownerAccountId,
        beforeSeq: beforeSeq,
      );
      final assistant = await _side(
        tx,
        conversationId: conversationId,
        messageId: replyId,
        senderId: aiAccountId,
        beforeSeq: beforeSeq,
        expectedClientMsgId: requestId,
      );
      if (user == null || assistant == null) {
        if (identical(user, _missing) || identical(assistant, _missing)) {
          skippedUnpaired++;
        } else {
          skippedInvisible++;
        }
        continue;
      }
      final userText = _text(user.body, user.messageId);
      final assistantText = _text(assistant.body, assistant.messageId);
      if (userText == null || assistantText == null) {
        skippedUndecryptable++;
        continue;
      }
      pairs.add(
        OwnerDirectHistoryPair(
          userMessageId: user.messageId,
          assistantMessageId: assistant.messageId,
          userSeq: user.seq,
          assistantSeq: assistant.seq,
          user: userText,
          assistant: assistantText,
          userSentAt: user.sentAt,
          assistantSentAt: assistant.sentAt,
        ),
      );
    }
    // Oldest → newest, then drop the oldest complete pairs until the byte
    // budget fits. Text is never truncated.
    pairs.sort((a, b) => a.userSeq.compareTo(b.userSeq));
    var bytes = 0;
    for (final pair in pairs) {
      bytes += pair.bytes;
    }
    var omitted = 0;
    while (pairs.isNotEmpty && (bytes > maxBytes || pairs.length > maxPairs)) {
      bytes -= pairs.removeAt(0).bytes;
      omitted++;
    }
    return OwnerDirectHistoryResult(
      List<OwnerDirectHistoryPair>.unmodifiable(pairs),
      OwnerDirectHistoryDiagnostics(
        candidates: attempts.length,
        pairs: pairs.length,
        skippedUnpaired: skippedUnpaired,
        skippedInvisible: skippedInvisible,
        skippedUndecryptable: skippedUndecryptable,
        omittedPairs: omitted,
        bytes: bytes,
      ),
    );
  }

  /// Re-checks that one already-selected pair is still visible and unchanged.
  /// Used by the pre-send and publish fences.
  Future<bool> pairStillVisibleInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String conversationId,
    required OwnerDirectHistoryPair pair,
  }) async {
    final user = await _side(
      tx,
      conversationId: conversationId,
      messageId: pair.userMessageId,
      senderId: ownerAccountId,
      beforeSeq: 1 << 62,
    );
    final assistant = await _side(
      tx,
      conversationId: conversationId,
      messageId: pair.assistantMessageId,
      senderId: aiAccountId,
      beforeSeq: 1 << 62,
    );
    if (user == null ||
        assistant == null ||
        identical(user, _missing) ||
        identical(assistant, _missing)) {
      return false;
    }
    return _text(user.body, user.messageId) == pair.user &&
        _text(assistant.body, assistant.messageId) == pair.assistant;
  }

  Future<_Side?> _side(
    Tx tx, {
    required String conversationId,
    required String messageId,
    required String senderId,
    required int beforeSeq,
    String? expectedClientMsgId,
  }) async {
    final rows = await tx.query(
      '''
SELECT message_id, seq, sender_id, kind, body, client_msg_id, recalled_at, sent_at
FROM messages WHERE message_id=? AND conversation_id=?''',
      [messageId, conversationId],
    );
    if (rows.length != 1) return _missing;
    final row = rows.single;
    if (row['sender_id'] != senderId ||
        row['kind'] != 'text' ||
        row['recalled_at'] != null) {
      return null;
    }
    final seq = row['seq'];
    if (seq is! int || seq >= beforeSeq) return null;
    if (expectedClientMsgId != null &&
        row['client_msg_id'] != expectedClientMsgId) {
      return null;
    }
    final edited = await tx.query(
      'SELECT 1 FROM message_edits WHERE message_id=? LIMIT 1',
      [messageId],
    );
    if (edited.isNotEmpty) return null;
    final body = row['body'];
    if (body is! String) return null;
    final rawSentAt = row['sent_at'];
    final sentAt = rawSentAt is String
        ? DateTime.tryParse(rawSentAt)?.toUtc()
        : null;
    return _Side(messageId, seq, body, sentAt);
  }

  String? _text(String sealed, String messageId) {
    final plain = _cipher.decrypt(sealed, aad: 'messages:body:$messageId');
    if (plain.isErr) return null;
    try {
      final decoded = jsonDecode(plain.value);
      if (decoded is! Map) return null;
      final text = decoded['text'];
      if (text is! String || text.isEmpty) return null;
      return text;
    } on FormatException {
      return null;
    }
  }
}

final class _Side {
  const _Side(this.messageId, this.seq, this.body, this.sentAt);
  final String messageId;
  final int seq;
  final String body;
  final DateTime? sentAt;
}

/// Sentinel: the paired message row does not exist at all.
const _Side _missing = _Side('', -1, '', null);
