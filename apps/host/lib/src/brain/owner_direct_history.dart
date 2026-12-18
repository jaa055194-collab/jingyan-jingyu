import 'dart:convert';

import '../references/content_references.dart';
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

/// One content object referenced by a message of a complete history turn.
///
/// `accessible` is the R3/A1 unified decision (`decideSourceInTransaction`);
/// unavailable objects keep only safe metadata and a machine reason code. No
/// storage path, byte content or denied text is ever included.
final class OwnerDirectHistoryArtifact {
  const OwnerDirectHistoryArtifact({
    required this.messageId,
    required this.role,
    required this.attachmentId,
    required this.refId,
    required this.kind,
    required this.mime,
    required this.accessible,
    required this.reason,
    this.artifactId,
    this.size,
    this.fileName,
    this.version,
  });

  final String messageId;

  /// `user` or `assistant`.
  final String role;
  final String attachmentId;
  final String refId;

  /// Logical artifact ID. Ordinary message attachment references keep the
  /// attachment ID; G4b write-back artifacts carry the real logical ID.
  final String? artifactId;

  /// Logical artifact version. Ordinary attachments are version
  /// [ResolvedContentRef.contentVersion].
  final int? version;

  /// Attachment kind when readable from metadata, else the message kind wire.
  final String kind;

  /// Non-empty media type; `application/octet-stream` when unreadable.
  final String mime;
  final int? size;
  final String? fileName;
  final bool accessible;
  final String reason;

  Map<String, Object?> toJson() => {
    'messageId': messageId,
    'role': role,
    'attachmentId': attachmentId,
    'artifactId': artifactId ?? attachmentId,
    'refId': refId,
    'version': version ?? ResolvedContentRef.contentVersion,
    'kind': kind,
    'mime': mime,
    if (size != null) 'size': size,
    if (fileName != null) 'fileName': fileName,
    'state': accessible ? 'available' : 'unavailable',
    'reason': reason,
  };
}

/// One complete, valid owner/AI turn for full-history seeding/display.
final class OwnerDirectHistoryTurn {
  const OwnerDirectHistoryTurn({
    required this.userMessageId,
    required this.assistantMessageId,
    required this.userSeq,
    required this.assistantSeq,
    required this.userRevision,
    required this.assistantRevision,
    required this.userText,
    required this.assistantText,
    required this.userSenderId,
    required this.assistantSenderId,
    required this.requestId,
    required this.artifacts,
    this.userSentAt,
    this.assistantSentAt,
  });

  final String userMessageId;
  final String assistantMessageId;
  final int userSeq;
  final int assistantSeq;
  final int userRevision;
  final int assistantRevision;
  final String userText;
  final String assistantText;
  final String userSenderId;
  final String assistantSenderId;
  final String requestId;
  final List<OwnerDirectHistoryArtifact> artifacts;

  /// Null when a legacy row has no parseable timestamp (never guessed).
  final DateTime? userSentAt;
  final DateTime? assistantSentAt;

  /// Turn ordering key: the larger of the two message seqs. Unique per turn.
  int get turnSeq => userSeq > assistantSeq ? userSeq : assistantSeq;

  Map<String, Object?> toJson() => {
    'turnSeq': turnSeq,
    'userMessageId': userMessageId,
    'assistantMessageId': assistantMessageId,
    'userSeq': userSeq,
    'assistantSeq': assistantSeq,
    'userRevision': userRevision,
    'assistantRevision': assistantRevision,
    'userText': userText,
    'assistantText': assistantText,
    'userSentAt': userSentAt?.toUtc().toIso8601String(),
    'assistantSentAt': assistantSentAt?.toUtc().toIso8601String(),
    'userSenderId': userSenderId,
    'assistantSenderId': assistantSenderId,
    'requestId': requestId,
    'artifacts': [for (final artifact in artifacts) artifact.toJson()],
  };
}

/// One newest-first page of complete turns, returned oldest → newest.
final class OwnerDirectHistoryPage {
  const OwnerDirectHistoryPage({
    required this.turns,
    required this.hasMore,
    this.nextBeforeSeq,
  });

  final List<OwnerDirectHistoryTurn> turns;
  final bool hasMore;

  /// Exclusive `beforeSeq` cursor for the next older page (the oldest
  /// returned turn's [OwnerDirectHistoryTurn.turnSeq]).
  final int? nextBeforeSeq;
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
///
/// The same pairing rules also back the read-only full-history page
/// ([loadPageInTx]) used by the G3b seed source. That path has no short-context
/// pair/byte budget; it pages newest-first with a fixed snapshot cutoff and
/// resolves message artifact references through the R3/A1 unified decision.
final class OwnerDirectHistory {
  OwnerDirectHistory({
    required ColumnCipher cipher,
    ContentReferenceService? references,
  }) : _cipher = cipher,
       _references = references;

  final ColumnCipher _cipher;
  final ContentReferenceService? _references;

  /// Upper bound on scanned attempt rows; keeps the load bounded.
  static const int maxCandidates = 200;

  /// Maximum rows scanned by one full-history page while skipping tombstoned
  /// or undecryptable candidates. Keeps one page bounded.
  static const int maxPageScan = 2000;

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

  /// Loads one page of the full displayable history for one owner↔AI direct
  /// conversation (G3b seed source).
  ///
  /// The same pairing and validity rules as [loadInTx] apply (completed
  /// attempts, reply `client_msg_id = request_id`, expected senders, both
  /// `kind='text'`, unrecalled, unedited, not tombstoned, decryptable), but
  /// there is no short-context pair/byte budget. Rows are scanned newest-first
  /// by [OwnerDirectHistoryTurn.turnSeq] and returned oldest → newest within
  /// the page.
  ///
  /// [beforeSeq] is an exclusive upper bound on `turnSeq` (the next older page
  /// cursor from [OwnerDirectHistoryPage.nextBeforeSeq]). [cutoffSeq] is an
  /// inclusive snapshot bound: a turn is included only when both of its
  /// messages have `seq <= cutoffSeq`; callers pass the page-1 snapshot value
  /// on later pages so the snapshot stays frozen.
  ///
  /// Artifacts are message attachment references resolved by the R3/A1 unified
  /// decision inside this transaction: visible ones are `available`; denied or
  /// unverifiable ones stay in the list as `unavailable` with only safe
  /// metadata and a machine reason. No storage path or denied body is exposed.
  Future<OwnerDirectHistoryPage> loadPageInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    int? beforeSeq,
    int? cutoffSeq,
    int limit = 50,
  }) async {
    if (limit < 1 || limit > 100) {
      throw ArgumentError.value(limit, 'limit', 'must be 1..100');
    }
    final upper = beforeSeq ?? (1 << 62);
    final cutoff = cutoffSeq ?? (1 << 62);
    if (upper < 0 || cutoff < 0) {
      throw ArgumentError('sequence bounds must be non-negative');
    }
    final tombstoned = await deleteWatermarkTombstonedIdsInTx(
      tx,
      ownerId: ownerAccountId,
      kind: DeleteWatermarkKind.message,
    );
    final batch = limit + 1 > 64 ? limit + 1 : 64;
    final selected = <OwnerDirectHistoryTurn>[];
    var hasMore = false;
    var truncatedByScan = false;
    var scanned = 0;
    var currentUpper = upper;
    while (true) {
      final rows = await tx.query(
        '''
SELECT a.source_message_id AS user_id, a.reply_id AS reply_id,
       a.request_id AS request_id,
       u.seq AS user_seq, r.seq AS reply_seq,
       u.revision AS user_revision, r.revision AS reply_revision,
       u.kind AS user_kind, r.kind AS reply_kind,
       u.body AS user_body, r.body AS reply_body,
       u.sent_at AS user_sent_at, r.sent_at AS reply_sent_at
FROM owner_reply_attempts a
JOIN messages u ON u.message_id = a.source_message_id
  AND u.conversation_id = a.conversation_id
JOIN messages r ON r.message_id = a.reply_id
  AND r.conversation_id = a.conversation_id
WHERE a.owner_account_id = ? AND a.ai_profile_id = ?
  AND a.ai_account_id = ? AND a.conversation_id = ?
  AND a.status = 'completed' AND a.reply_id IS NOT NULL
  AND u.sender_id = ? AND r.sender_id = ?
  AND u.kind = 'text' AND r.kind = 'text'
  AND u.recalled_at IS NULL AND r.recalled_at IS NULL
  AND r.client_msg_id = a.request_id
  AND NOT EXISTS (
    SELECT 1 FROM message_edits e WHERE e.message_id = u.message_id)
  AND NOT EXISTS (
    SELECT 1 FROM message_edits e WHERE e.message_id = r.message_id)
  AND u.seq < ? AND r.seq < ?
  AND u.seq <= ? AND r.seq <= ?
ORDER BY MAX(u.seq, r.seq) DESC
LIMIT ?''',
        [
          ownerAccountId,
          aiProfileId,
          aiAccountId,
          conversationId,
          ownerAccountId,
          aiAccountId,
          currentUpper,
          currentUpper,
          cutoff,
          cutoff,
          batch,
        ],
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        scanned++;
        final userSeq = row['user_seq']! as int;
        final replySeq = row['reply_seq']! as int;
        final turnSeq = userSeq > replySeq ? userSeq : replySeq;
        // Descending by turnSeq: resume strictly below the last inspected row
        // even when it was skipped, so no candidate is missed or repeated.
        currentUpper = turnSeq;
        final userId = row['user_id']! as String;
        final replyId = row['reply_id']! as String;
        if (tombstoned.contains(userId) || tombstoned.contains(replyId)) {
          continue;
        }
        final turn = await _pageTurn(
          tx,
          row,
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
          aiAccountId: aiAccountId,
          conversationId: conversationId,
        );
        if (turn == null) continue;
        selected.add(turn);
        if (selected.length > limit) {
          hasMore = true;
          break;
        }
      }
      if (hasMore) break;
      if (scanned >= maxPageScan) {
        // Do not claim exhaustion while older candidates may remain.
        truncatedByScan = true;
        break;
      }
      if (rows.length < batch) break;
    }
    final overLimit = selected.length > limit;
    final kept = overLimit ? selected.sublist(0, limit) : selected;
    final pageHasMore = overLimit || hasMore || truncatedByScan;
    final nextBeforeSeq = pageHasMore
        ? (kept.isEmpty ? currentUpper : kept.last.turnSeq)
        : null;
    return OwnerDirectHistoryPage(
      turns: List<OwnerDirectHistoryTurn>.unmodifiable(kept.reversed),
      hasMore: pageHasMore,
      nextBeforeSeq: nextBeforeSeq,
    );
  }

  Future<OwnerDirectHistoryTurn?> _pageTurn(
    Tx tx,
    Map<String, Object?> row, {
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
  }) async {
    final userId = row['user_id']! as String;
    final replyId = row['reply_id']! as String;
    final userBody = _body(row['user_body'], userId);
    final replyBody = _body(row['reply_body'], replyId);
    if (userBody == null || replyBody == null) return null;
    final userText = _textOf(userBody);
    final replyText = _textOf(replyBody);
    if (userText == null || replyText == null) return null;
    final artifacts = <OwnerDirectHistoryArtifact>[];
    await _appendArtifacts(
      tx,
      messageId: userId,
      role: 'user',
      messageKind: row['user_kind']! as String,
      body: userBody,
      ownerAccountId: ownerAccountId,
      sink: artifacts,
    );
    await _appendArtifacts(
      tx,
      messageId: replyId,
      role: 'assistant',
      messageKind: row['reply_kind']! as String,
      body: replyBody,
      ownerAccountId: ownerAccountId,
      sink: artifacts,
    );
    // G4b: versioned write-back artifacts are linked to the paired question or
    // final answer via agent_artifact_versions.source_message_id. Their file
    // messages are separate canonical rows; expose the logical artifact ID and
    // real version instead of the attachment ID.
    await _appendVersionArtifacts(
      tx,
      questionMessageId: userId,
      answerMessageId: replyId,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      conversationId: conversationId,
      sink: artifacts,
    );
    return OwnerDirectHistoryTurn(
      userMessageId: userId,
      assistantMessageId: replyId,
      userSeq: row['user_seq']! as int,
      assistantSeq: row['reply_seq']! as int,
      userRevision: row['user_revision']! as int,
      assistantRevision: row['reply_revision']! as int,
      userText: userText,
      assistantText: replyText,
      userSenderId: ownerAccountId,
      assistantSenderId: aiAccountId,
      requestId: row['request_id']! as String,
      userSentAt: _sentAt(row['user_sent_at']),
      assistantSentAt: _sentAt(row['reply_sent_at']),
      artifacts: List<OwnerDirectHistoryArtifact>.unmodifiable(artifacts),
    );
  }

  Future<void> _appendArtifacts(
    Tx tx, {
    required String messageId,
    required String role,
    required String messageKind,
    required Map<String, Object?> body,
    required String ownerAccountId,
    required List<OwnerDirectHistoryArtifact> sink,
  }) async {
    final raw = body['attachmentId'];
    if (raw is! String || raw.isEmpty) return;
    final attachmentId = raw;
    if (_containsArtifact(sink, messageId, attachmentId)) return;
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      ContentReferenceService.messageAttachmentSlot,
    );
    final rawName = body['name'];
    final fileName = rawName is String && rawName.isNotEmpty ? rawName : null;
    // Safe metadata only: used for an unavailable artifact's kind/mime/size.
    // Content bytes are never read here; the unified decision gates access.
    String? kind;
    String? mime;
    int? size;
    final rows = await tx.query(
      'SELECT kind, mime, size FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (rows.length == 1) {
      final row = rows.single;
      final storedKind = row['kind'];
      final storedMime = row['mime'];
      final storedSize = row['size'];
      if (storedKind is String && storedKind.isNotEmpty) kind = storedKind;
      if (storedMime is String) mime = storedMime;
      if (storedSize is int && storedSize >= 0) size = storedSize;
    }
    var accessible = false;
    var reason = 'unverified';
    final refs = _references;
    if (refs != null) {
      final decision = await refs.decideSourceInTransaction(
        tx,
        principal: ownerAccountId,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: ContentReferenceService.messageAttachmentSlot,
        purpose: 'history',
      );
      accessible = decision.visible;
      reason = decision.visible ? 'visible' : decision.reason;
      final resolved = decision.resolved;
      if (resolved != null) {
        kind = resolved.kind;
        mime = resolved.mime;
        size = resolved.size;
      }
    }
    sink.add(
      OwnerDirectHistoryArtifact(
        messageId: messageId,
        role: role,
        attachmentId: attachmentId,
        // Ordinary message attachment references keep the historical
        // attachment ID / content version identity.
        artifactId: attachmentId,
        version: ResolvedContentRef.contentVersion,
        refId: refId,
        kind: kind ?? messageKind,
        // Non-empty by contract: consumers treat `mime` as a required string
        // and an unreadable row must not fabricate a specific media type.
        mime: mime ?? 'application/octet-stream',
        size: size,
        fileName: fileName,
        accessible: accessible,
        reason: reason,
      ),
    );
  }

  bool _containsArtifact(
    List<OwnerDirectHistoryArtifact> sink,
    String messageId,
    String attachmentId,
  ) {
    for (final artifact in sink) {
      if (artifact.messageId == messageId &&
          artifact.attachmentId == attachmentId) {
        return true;
      }
    }
    return false;
  }

  /// Adds G4b versioned write-back artifacts to a paired turn.
  ///
  /// Rows are linked to the question or final answer through
  /// `agent_artifact_versions.source_message_id`; the delivered file message
  /// (the separate AI `kind=file` row) is the artifact's canonical message ID.
  /// Access still goes through the R3/A1 unified decision so a recalled or
  /// foreign attachment stays in the list as `unavailable` with safe metadata
  /// and a machine reason only.
  Future<void> _appendVersionArtifacts(
    Tx tx, {
    required String questionMessageId,
    required String answerMessageId,
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required List<OwnerDirectHistoryArtifact> sink,
  }) async {
    final rows = await tx.query(
      '''
SELECT artifact_id, version, attachment_id, name, message_id
FROM agent_artifact_versions
WHERE owner_id = ? AND ai_id = ? AND conversation_id = ?
  AND source_message_id IN (?, ?)
ORDER BY version ASC, rowid ASC
''',
      [
        ownerAccountId,
        aiProfileId,
        conversationId,
        questionMessageId,
        answerMessageId,
      ],
    );
    for (final row in rows) {
      final artifactId = row['artifact_id'];
      final attachmentId = row['attachment_id'];
      final fileMessageId = row['message_id'];
      final version = row['version'];
      if (artifactId is! String ||
          attachmentId is! String ||
          fileMessageId is! String ||
          version is! int) {
        continue;
      }
      if (_containsArtifact(sink, fileMessageId, attachmentId)) continue;
      final messageRows = await tx.query(
        'SELECT sender_id, kind FROM messages '
        'WHERE message_id = ? AND conversation_id = ?',
        [fileMessageId, conversationId],
      );
      if (messageRows.length != 1) continue;
      final message = messageRows.single;
      if (message['sender_id'] != aiAccountId) continue;
      final messageKind = message['kind'] is String
          ? message['kind']! as String
          : 'file';
      // Safe metadata only, for unavailable entries. The unified decision gates
      // the actual content; no bytes or paths are read here.
      String? kind;
      String? mime;
      int? size;
      final attachmentRows = await tx.query(
        'SELECT kind, mime, size FROM attachments WHERE id = ?',
        [attachmentId],
      );
      if (attachmentRows.length == 1) {
        final attachment = attachmentRows.single;
        if (attachment['kind'] is String &&
            (attachment['kind']! as String).isNotEmpty) {
          kind = attachment['kind']! as String;
        }
        if (attachment['mime'] is String) {
          mime = attachment['mime']! as String;
        }
        if (attachment['size'] is int && (attachment['size']! as int) >= 0) {
          size = attachment['size']! as int;
        }
      }
      var accessible = false;
      var reason = 'unverified';
      final refs = _references;
      if (refs != null) {
        final decision = await refs.decideSourceInTransaction(
          tx,
          principal: ownerAccountId,
          sourceKind: ContentRefKind.message,
          sourceId: fileMessageId,
          slot: ContentReferenceService.messageAttachmentSlot,
          purpose: 'history',
        );
        final resolved = decision.resolved;
        final expectedAttachment = resolved?.attachmentId == attachmentId;
        accessible = decision.visible && expectedAttachment;
        reason = decision.visible
            ? (expectedAttachment ? 'visible' : 'slot_changed')
            : decision.reason;
        if (accessible && resolved != null) {
          kind = resolved.kind;
          mime = resolved.mime;
          size = resolved.size;
        }
      }
      final rawName = row['name'];
      final fileName = rawName is String && rawName.isNotEmpty
          ? rawName
          : null;
      sink.add(
        OwnerDirectHistoryArtifact(
          messageId: fileMessageId,
          role: 'assistant',
          attachmentId: attachmentId,
          artifactId: artifactId,
          version: version,
          refId: ContentReferenceService.refIdFor(
            ContentRefKind.message,
            fileMessageId,
            ContentReferenceService.messageAttachmentSlot,
          ),
          kind: kind ?? messageKind,
          // Non-empty by contract, same fallback as text-message references.
          mime: mime ?? 'application/octet-stream',
          size: size,
          fileName: fileName,
          accessible: accessible,
          reason: reason,
        ),
      );
    }
  }

  DateTime? _sentAt(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

  Map<String, Object?>? _body(Object? sealed, String messageId) {
    if (sealed is! String) return null;
    final plain = _cipher.decrypt(sealed, aad: 'messages:body:$messageId');
    if (plain.isErr) return null;
    try {
      final decoded = jsonDecode(plain.value);
      if (decoded is! Map) return null;
      return decoded.cast<String, Object?>();
    } on FormatException {
      return null;
    }
  }

  String? _textOf(Map<String, Object?> body) {
    final text = body['text'];
    return text is String && text.isNotEmpty ? text : null;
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
