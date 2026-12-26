/// R3/G4b host write-back transaction service.
///
/// Turns one real official-session turn into canonical messages, the
/// owner_reply_attempts pair, versioned artifacts and idempotent receipts in a
/// single caller-owned SQLite transaction. It lives in the composition root
/// because it deliberately spans the messages kernel, the attachment delivery
/// service and the R3/A1 reference service; no domain module gains a new
/// cross-module import edge.
///
/// The service never performs authentication/consent checks itself: the HTTP
/// module revalidates the live credential and active owner-AI grant inside the
/// same transaction before calling [commitInTransaction].
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/official_session.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../agent_execution/agent_execution_lease.dart';
import '../messages/attachments.dart';
import '../references/content_references.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';

/// Stable machine failure of the write-back route. It carries only a fixed
/// code, never message text, paths or credentials.
final class OwnerDirectTurnFailure implements Exception {
  const OwnerDirectTurnFailure(this.failure, [this.code]);

  final FailureCode failure;

  /// Route-level stable code (`conflict`, `artifact_version_conflict`, ...).
  final String? code;

  @override
  String toString() =>
      'OwnerDirectTurnFailure(${failure.name}${code == null ? '' : ':$code'})';
}

/// A committed write-back turn plus the canonical messages created by it.
final class OwnerDirectTurnCommit {
  const OwnerDirectTurnCommit({
    required this.turnReceipt,
    required this.createdMessages,
    required this.usedArtifactKeys,
  });

  final OfficialWritebackTurnReceipt turnReceipt;

  /// Only newly appended messages (never replayed rows), in append order; the
  /// route publishes their canonical events after the transaction commits.
  final List<StoredMessage> createdMessages;

  /// Operation keys whose staged artifact attachment rows were committed.
  final Set<String> usedArtifactKeys;
}

/// SQLite write-back workhorse for the bound owner↔AI private chat.
final class OwnerDirectTurnsService {
  OwnerDirectTurnsService({
    required Database database,
    required MessageTxAppender messages,
    required AttachmentService attachments,
    ContentReferenceService? references,
    AgentExecutionLease? executionLease,
    String executionHolderId = 'builtin-dsh',
  }) : _database = database,
       _messages = messages,
       _attachments = attachments,
       _references = references,
       _executionLease = executionLease,
       _executionHolderId = executionHolderId;

  final Database _database;
  final MessageTxAppender _messages;
  final AttachmentService _attachments;
  final ContentReferenceService? _references;

  /// R3/G7 PR2 execution-right fence for writeback submissions. Null keeps the
  /// pre-PR2 behaviour; when a lease is provisioned, result submission
  /// re-checks holder + generation and fails closed.
  final AgentExecutionLease? _executionLease;
  final String _executionHolderId;

  /// The HTTP module opens the same transactions through this handle.
  Database get database => _database;

  static const String _artifactStateAvailable = 'available';
  static const String _artifactStateUnavailable = 'unavailable';

  static const String _receiptSelect =
      'SELECT r.*, v.name AS v_name, v.mime AS v_mime, v.size AS v_size, '
      'v.sha256 AS v_sha256 '
      'FROM agent_writeback_receipts r '
      'LEFT JOIN agent_artifact_versions v ON v.operation_key = r.operation_key ';

  List<OfficialWritebackOperation> _operationsFor(
    OfficialWritebackRequest request,
  ) => officialWritebackOperationsForTurn(
    ownerAccountId: request.ownerAccountId,
    aiProfileId: request.aiProfileId,
    conversationId: request.conversationId,
    target: request.target.wire,
    targetId: request.targetId,
    turn: request.turn,
  );

  // ---------------------------------------------------------------------------
  // Staging (outside the write transaction)
  // ---------------------------------------------------------------------------

  /// Stages the bytes for every artifact operation that has no receipt yet.
  ///
  /// Inline bytes and owner/source copies are decoded/verified and written to
  /// the AI account's media directory before the database transaction opens.
  /// Operations already committed by an earlier attempt are skipped entirely,
  /// so an ACK-lost replay never needs the original upload or copies bytes.
  /// Any failure discards every blob staged so far.
  Future<Map<String, DeliveredAttachment>> stageArtifacts(
    OfficialWritebackRequest request,
  ) async {
    final operations = _operationsFor(request);
    final staged = <String, DeliveredAttachment>{};
    try {
      final committedRows = await _database.query(
        'SELECT operation_key FROM agent_writeback_receipts '
        'WHERE owner_id = ? AND ai_id = ? AND conversation_id = ? '
        'AND turn_key = ?',
        [
          request.ownerAccountId,
          request.aiProfileId,
          request.conversationId,
          request.turn.turnKey,
        ],
      );
      final committed = <String>{
        for (final row in committedRows)
          if (row['operation_key'] is String) row['operation_key']! as String,
      };
      for (final operation in operations) {
        final artifact = operation.artifact;
        if (artifact == null) continue;
        if (committed.contains(operation.operationKey)) continue;
        staged[operation.operationKey] = await _stageArtifact(
          request,
          artifact,
        );
      }
      return staged;
    } on OwnerDirectTurnFailure {
      await _discardAll(staged);
      rethrow;
    } catch (_) {
      await _discardAll(staged);
      throw const OwnerDirectTurnFailure(FailureCode.internal);
    }
  }

  Future<DeliveredAttachment> _stageArtifact(
    OfficialWritebackRequest request,
    OfficialWritebackArtifact artifact,
  ) async {
    final inline = artifact.contentBase64;
    final sourceAttachment = artifact.attachmentId;
    // Exactly one byte source is required. Neither (or both) is malformed.
    if ((inline == null) == (sourceAttachment == null)) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
    if (inline != null) {
      final List<int> bytes;
      try {
        bytes = base64Decode(inline);
      } on FormatException {
        throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
      }
      if (bytes.isEmpty || bytes.length > officialWritebackMaxArtifactBytes) {
        throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
      }
      _verifyDeclared(
        artifact,
        digest: sha256.convert(bytes).toString(),
        size: bytes.length,
      );
      final result = await _attachments.stageDeliveredBytes(
        ownerAccountId: request.aiAccountId,
        conversationId: request.conversationId,
        mime: artifact.mime,
        bytes: bytes,
      );
      if (result.isErr) throw _fromFailure(result.failureOrNull!);
      return result.value;
    }
    final sourceId = sourceAttachment!;
    final rows = await _database.query(
      'SELECT owner_account_id, conversation_id, mime, size, sha256 '
      'FROM attachments WHERE id = ?',
      [sourceId],
    );
    if (rows.isEmpty) {
      throw const OwnerDirectTurnFailure(FailureCode.notFound);
    }
    final row = rows.single;
    final sourceMime = row['mime'];
    final sourceSize = row['size'];
    final sourceSha = row['sha256'];
    // An artifact may only copy an attachment owned by this owner and bound to
    // this conversation; a foreign/missing source is a uniform notFound.
    if (row['owner_account_id'] != request.ownerAccountId ||
        row['conversation_id'] != request.conversationId ||
        sourceMime is! String ||
        sourceSize is! int ||
        sourceSha is! String) {
      throw const OwnerDirectTurnFailure(FailureCode.notFound);
    }
    if (sourceMime.trim() != artifact.mime.trim()) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
    if (artifact.sha256 != null && artifact.sha256 != sourceSha) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
    if (artifact.size != null && artifact.size != sourceSize) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
    final result = await _attachments.stageDeliveredCopy(
      sourceOwnerAccountId: request.ownerAccountId,
      sourceAttachmentId: sourceId,
      targetOwnerAccountId: request.aiAccountId,
      conversationId: request.conversationId,
    );
    if (result.isErr) throw _fromFailure(result.failureOrNull!);
    return result.value;
  }

  void _verifyDeclared(
    OfficialWritebackArtifact artifact, {
    required String digest,
    required int size,
  }) {
    if (artifact.sha256 != null && artifact.sha256 != digest) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
    if (artifact.size != null && artifact.size != size) {
      throw const OwnerDirectTurnFailure(FailureCode.invalidArgument);
    }
  }

  OwnerDirectTurnFailure _fromFailure(Failure failure) =>
      OwnerDirectTurnFailure(failure.code);

  Future<void> _discardAll(Map<String, DeliveredAttachment> staged) async {
    for (final attachment in staged.values) {
      await attachment.discard();
    }
  }

  // ---------------------------------------------------------------------------
  // Commit (caller-owned transaction)
  // ---------------------------------------------------------------------------

  /// Commits one turn inside [tx]. Throws [OwnerDirectTurnFailure] for every
  /// expected rejection so the caller's transaction rolls back completely.
  ///
  /// [grantRevision] is the live owner-AI grant revision re-resolved in this
  /// transaction; it is recorded on the completed owner_reply_attempts row.
  Future<OwnerDirectTurnCommit> commitInTransaction(
    Tx tx, {
    required OfficialWritebackRequest request,
    required int grantRevision,
    required Map<String, DeliveredAttachment> staged,
  }) async {
    final operations = _operationsFor(request);

    // R3/G7 PR2: a writeback is the "result submission" re-check point. A
    // provisioned lease must still allow this holder; a frozen or stale lease
    // refuses before any receipt, message or version row is written.
    if (_executionLease != null) {
      try {
        await _executionLease.assertWritebackAllowedInTx(
          tx,
          request.ownerAccountId,
          request.aiProfileId,
          _executionHolderId,
        );
      } on AgentExecutionLeaseDenied {
        throw const OwnerDirectTurnFailure(
          FailureCode.conflict,
          'execution_lease_stale',
        );
      }
    }

    // 1. Existing receipts: same key + same digest is a replay; a different
    // digest is a conflict. Nothing is written before every key is checked.
    final existing = <String, Map<String, Object?>>{};
    for (final operation in operations) {
      final rows = await tx.query(
        '$_receiptSelect WHERE r.operation_key = ? AND r.owner_id = ? '
        'AND r.ai_id = ? AND r.conversation_id = ?',
        [
          operation.operationKey,
          request.ownerAccountId,
          request.aiProfileId,
          request.conversationId,
        ],
      );
      if (rows.isEmpty) continue;
      final row = rows.single;
      if (row['digest'] != operation.digest ||
          row['part'] != operation.part.wire ||
          row['turn_key'] != operation.turnKey ||
          row['stable_source_id'] != operation.stableSourceId) {
        throw const OwnerDirectTurnFailure(FailureCode.conflict, 'conflict');
      }
      existing[operation.operationKey] = row;
    }

    // 2. Artifact version rules for every pending artifact. v1 requires no
    // current version; vN requires current == N-1 == baseVersion. Two pending
    // artifacts may not target the same logical artifact in one turn.
    final pendingArtifacts = <String>{};
    for (final operation in operations) {
      final artifact = operation.artifact;
      if (artifact == null) continue;
      if (existing.containsKey(operation.operationKey)) continue;
      if (!pendingArtifacts.add(artifact.artifactId)) {
        throw const OwnerDirectTurnFailure(
          FailureCode.conflict,
          'artifact_version_conflict',
        );
      }
      final current = await _currentArtifactVersion(
        tx,
        request,
        artifact.artifactId,
      );
      if (artifact.version == 1) {
        if (current != null) {
          throw const OwnerDirectTurnFailure(
            FailureCode.conflict,
            'artifact_version_conflict',
          );
        }
      } else if (current != artifact.version - 1 ||
          artifact.baseVersion != current) {
        throw const OwnerDirectTurnFailure(
          FailureCode.conflict,
          'artifact_version_conflict',
        );
      }
      if (!staged.containsKey(operation.operationKey)) {
        // The module stages every pending artifact before this transaction.
        throw const OwnerDirectTurnFailure(FailureCode.internal);
      }
    }

    // 3. Write question → answer → artifacts in operation order.
    final receipts = <OfficialWritebackReceipt>[];
    final created = <StoredMessage>[];
    final usedArtifacts = <String>{};
    String? questionMessageId;
    String? answerMessageId;
    for (final operation in operations) {
      final existingRow = existing[operation.operationKey];
      if (existingRow != null) {
        if (operation.part == OfficialWritebackPart.question) {
          questionMessageId ??= existingRow['message_id'] as String;
        } else if (operation.part == OfficialWritebackPart.answer) {
          answerMessageId ??= existingRow['message_id'] as String;
        }
        receipts.add(await _receiptFromRow(tx, existingRow, duplicate: true));
        continue;
      }
      if (operation.part == OfficialWritebackPart.question) {
        final message = await _appendText(
          tx,
          request: request,
          operation: operation,
          senderId: request.ownerAccountId,
        );
        created.add(message);
        questionMessageId = message.messageId;
        await _insertReceipt(
          tx,
          request: request,
          operation: operation,
          message: message,
        );
        receipts.add(_receiptForMessage(request, operation, message));
      } else if (operation.part == OfficialWritebackPart.answer) {
        final message = await _appendText(
          tx,
          request: request,
          operation: operation,
          senderId: request.aiAccountId,
        );
        created.add(message);
        answerMessageId = message.messageId;
        await _insertReceipt(
          tx,
          request: request,
          operation: operation,
          message: message,
        );
        receipts.add(_receiptForMessage(request, operation, message));
      } else {
        final delivered = staged[operation.operationKey]!;
        if (delivered.ownerAccountId != request.aiAccountId ||
            delivered.conversationId != request.conversationId) {
          throw const OwnerDirectTurnFailure(FailureCode.internal);
        }
        await delivered.insertInTransaction(tx);
        final message = await _appendFile(
          tx,
          request: request,
          operation: operation,
          delivered: delivered,
        );
        created.add(message);
        final sourceMessageId =
            answerMessageId ?? questionMessageId ?? message.messageId;
        await _insertArtifactVersion(
          tx,
          request: request,
          operation: operation,
          delivered: delivered,
          fileMessage: message,
          sourceMessageId: sourceMessageId,
        );
        await _insertReceipt(
          tx,
          request: request,
          operation: operation,
          message: message,
          attachmentId: delivered.attachmentId,
        );
        usedArtifacts.add(operation.operationKey);
        receipts.add(
          await _receiptForNewArtifact(
            tx,
            request: request,
            operation: operation,
            message: message,
            delivered: delivered,
          ),
        );
      }
    }

    // 4. Pair the new question with the final answer for the G3b history
    // read path. A pre-existing completed row wins; this never overwrites an
    // ordinary private-chat Q&A. No owner_ai_direct_sources row is written.
    if (questionMessageId != null && answerMessageId != null) {
      await _insertReplyAttempt(
        tx,
        request: request,
        grantRevision: grantRevision,
        questionMessageId: questionMessageId,
        answerMessageId: answerMessageId,
      );
    }

    return OwnerDirectTurnCommit(
      turnReceipt: OfficialWritebackTurnReceipt(
        turnKey: request.turn.turnKey,
        conversationId: request.conversationId,
        receipts: List<OfficialWritebackReceipt>.unmodifiable(receipts),
        duplicate: existing.length == operations.length,
      ),
      createdMessages: List<StoredMessage>.unmodifiable(created),
      usedArtifactKeys: Set<String>.unmodifiable(usedArtifacts),
    );
  }

  Future<StoredMessage> _appendText(
    Tx tx, {
    required OfficialWritebackRequest request,
    required OfficialWritebackOperation operation,
    required String senderId,
  }) async {
    final appended = await _messages.appendInTransaction(
      tx,
      conversationId: request.conversationId,
      senderId: senderId,
      clientMsgId: operation.clientMsgId,
      kind: MessageKind.text,
      body: <String, Object?>{
        'text': operation.text!,
        'source': 'agent',
        'writebackKey': operation.operationKey,
        'turnKey': operation.turnKey,
        'sessionId': request.sessionId,
        'sessionGeneration': request.sessionGeneration,
        'authGeneration': request.authGeneration,
        'stableSourceId': operation.stableSourceId,
      },
      origin: MessageOrigin.agent,
    );
    return _expectNewMessage(appended);
  }

  Future<StoredMessage> _appendFile(
    Tx tx, {
    required OfficialWritebackRequest request,
    required OfficialWritebackOperation operation,
    required DeliveredAttachment delivered,
  }) async {
    final artifact = operation.artifact!;
    final appended = await _messages.appendInTransaction(
      tx,
      conversationId: request.conversationId,
      senderId: request.aiAccountId,
      clientMsgId: operation.clientMsgId,
      kind: MessageKind.file,
      body: <String, Object?>{
        'attachmentId': delivered.attachmentId,
        'name': artifact.name,
        'mime': delivered.mime,
        'size': delivered.size,
        'sha256': delivered.sha256,
        'artifactId': artifact.artifactId,
        'version': artifact.version,
        if (artifact.baseVersion != null) 'baseVersion': artifact.baseVersion,
        'source': 'agent',
        'writebackKey': operation.operationKey,
        'turnKey': operation.turnKey,
        'sessionId': request.sessionId,
        'sessionGeneration': request.sessionGeneration,
        'authGeneration': request.authGeneration,
        'stableSourceId': operation.stableSourceId,
      },
      origin: MessageOrigin.agent,
    );
    return _expectNewMessage(appended);
  }

  StoredMessage _expectNewMessage(Result<AppendResult> appended) {
    if (appended.isErr) {
      final failure = appended.failureOrNull!;
      throw OwnerDirectTurnFailure(
        failure.code == FailureCode.invalidArgument ||
                failure.code == FailureCode.conflict
            ? failure.code
            : FailureCode.internal,
        failure.code == FailureCode.conflict ? 'conflict' : null,
      );
    }
    if (appended.value.duplicate) {
      // A receipt is the authority for an existing operation. A message with
      // the same clientMsgId but no receipt would be an unverifiable partial
      // state, so fail closed rather than claim success or duplicate it.
      throw const OwnerDirectTurnFailure(FailureCode.conflict, 'conflict');
    }
    return appended.value.message;
  }

  Future<void> _insertReceipt(
    Tx tx, {
    required OfficialWritebackRequest request,
    required OfficialWritebackOperation operation,
    required StoredMessage message,
    String? attachmentId,
  }) async {
    await tx.execute(
      '''
INSERT INTO agent_writeback_receipts(
  operation_key, owner_id, ai_id, conversation_id, part, turn_key,
  stable_source_id, session_id, session_generation, auth_generation,
  digest, message_id, message_seq, artifact_id, artifact_version,
  attachment_id, created_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''',
      [
        operation.operationKey,
        request.ownerAccountId,
        request.aiProfileId,
        request.conversationId,
        operation.part.wire,
        operation.turnKey,
        operation.stableSourceId,
        request.sessionId,
        request.sessionGeneration,
        request.authGeneration,
        operation.digest,
        message.messageId,
        message.seq,
        operation.artifact?.artifactId,
        operation.artifact?.version,
        attachmentId,
        message.sentAt.toUtc().toIso8601String(),
      ],
    );
  }

  Future<void> _insertArtifactVersion(
    Tx tx, {
    required OfficialWritebackRequest request,
    required OfficialWritebackOperation operation,
    required DeliveredAttachment delivered,
    required StoredMessage fileMessage,
    required String sourceMessageId,
  }) async {
    final artifact = operation.artifact!;
    await tx.execute(
      '''
INSERT INTO agent_artifact_versions(
  owner_id, ai_id, conversation_id, artifact_id, version, base_version,
  name, mime, attachment_id, sha256, size, message_id, source_turn_id,
  source_message_id, operation_key, created_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
''',
      [
        request.ownerAccountId,
        request.aiProfileId,
        request.conversationId,
        artifact.artifactId,
        artifact.version,
        artifact.baseVersion,
        artifact.name,
        delivered.mime,
        delivered.attachmentId,
        delivered.sha256,
        delivered.size,
        fileMessage.messageId,
        operation.turnKey,
        sourceMessageId,
        operation.operationKey,
        fileMessage.sentAt.toUtc().toIso8601String(),
      ],
    );
  }

  Future<void> _insertReplyAttempt(
    Tx tx, {
    required OfficialWritebackRequest request,
    required int grantRevision,
    required String questionMessageId,
    required String answerMessageId,
  }) async {
    final questionRows = await tx.query(
      'SELECT sender_id, kind FROM messages '
      'WHERE message_id = ? AND conversation_id = ?',
      [questionMessageId, request.conversationId],
    );
    final answerRows = await tx.query(
      'SELECT sender_id, kind, client_msg_id FROM messages '
      'WHERE message_id = ? AND conversation_id = ?',
      [answerMessageId, request.conversationId],
    );
    if (questionRows.length != 1 || answerRows.length != 1) return;
    final question = questionRows.single;
    final answer = answerRows.single;
    if (question['sender_id'] != request.ownerAccountId ||
        question['kind'] != MessageKind.text.wire ||
        answer['sender_id'] != request.aiAccountId ||
        answer['kind'] != MessageKind.text.wire) {
      return;
    }
    final requestId = answer['client_msg_id'];
    if (requestId is! String || requestId.isEmpty) return;
    await tx.execute(
      '''
INSERT INTO owner_reply_attempts(
  source_message_id, ai_profile_id, owner_account_id, ai_account_id,
  conversation_id, grant_revision, request_id, status, reply_id
) VALUES (?, ?, ?, ?, ?, ?, ?, 'completed', ?)
ON CONFLICT(source_message_id, ai_profile_id) DO NOTHING
''',
      [
        questionMessageId,
        request.aiProfileId,
        request.ownerAccountId,
        request.aiAccountId,
        request.conversationId,
        grantRevision,
        requestId,
        answerMessageId,
      ],
    );
  }

  Future<int?> _currentArtifactVersion(
    Tx tx,
    OfficialWritebackRequest request,
    String artifactId,
  ) async {
    final rows = await tx.query(
      'SELECT MAX(version) AS version FROM agent_artifact_versions '
      'WHERE owner_id = ? AND ai_id = ? AND conversation_id = ? '
      'AND artifact_id = ?',
      [
        request.ownerAccountId,
        request.aiProfileId,
        request.conversationId,
        artifactId,
      ],
    );
    final value = rows.single['version'];
    return value is int ? value : null;
  }

  Future<String> _artifactStateInTx(
    Tx tx, {
    required String principal,
    required String messageId,
  }) async {
    final refs = _references;
    if (refs == null) return _artifactStateUnavailable;
    try {
      final decision = await refs.decideSourceInTransaction(
        tx,
        principal: principal,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: ContentReferenceService.messageAttachmentSlot,
        purpose: 'history',
      );
      return decision.visible
          ? _artifactStateAvailable
          : _artifactStateUnavailable;
    } catch (_) {
      // The receipt still exists; a failed visibility probe fails closed.
      return _artifactStateUnavailable;
    }
  }

  OfficialWritebackReceipt _receiptForMessage(
    OfficialWritebackRequest request,
    OfficialWritebackOperation operation,
    StoredMessage message,
  ) => OfficialWritebackReceipt(
    operationKey: operation.operationKey,
    part: operation.part,
    messageId: message.messageId,
    conversationId: request.conversationId,
    seq: message.seq,
    stableSourceId: operation.stableSourceId,
    turnKey: operation.turnKey,
    digest: operation.digest,
    sentAt: message.sentAt.toUtc().toIso8601String(),
  );

  Future<OfficialWritebackReceipt> _receiptForNewArtifact(
    Tx tx, {
    required OfficialWritebackRequest request,
    required OfficialWritebackOperation operation,
    required StoredMessage message,
    required DeliveredAttachment delivered,
  }) async {
    final artifact = operation.artifact!;
    final state = await _artifactStateInTx(
      tx,
      principal: request.ownerAccountId,
      messageId: message.messageId,
    );
    return OfficialWritebackReceipt(
      operationKey: operation.operationKey,
      part: operation.part,
      messageId: message.messageId,
      conversationId: request.conversationId,
      seq: message.seq,
      stableSourceId: operation.stableSourceId,
      turnKey: operation.turnKey,
      digest: operation.digest,
      sentAt: message.sentAt.toUtc().toIso8601String(),
      artifactId: artifact.artifactId,
      artifactVersion: artifact.version,
      attachmentId: delivered.attachmentId,
      name: artifact.name,
      mime: delivered.mime,
      size: delivered.size,
      sha256: delivered.sha256,
      artifactState: state,
    );
  }

  Future<OfficialWritebackReceipt> _receiptFromRow(
    Tx tx,
    Map<String, Object?> row, {
    required bool duplicate,
  }) async {
    final part = OfficialWritebackPart.parse(row['part']);
    final messageId = row['message_id']! as String;
    String? artifactState;
    if (part == OfficialWritebackPart.artifact) {
      artifactState = await _artifactStateInTx(
        tx,
        principal: row['owner_id']! as String,
        messageId: messageId,
      );
    }
    return OfficialWritebackReceipt(
      operationKey: row['operation_key']! as String,
      part: part,
      messageId: messageId,
      conversationId: row['conversation_id']! as String,
      seq: row['message_seq']! as int,
      stableSourceId: row['stable_source_id']! as String,
      turnKey: row['turn_key']! as String,
      digest: row['digest']! as String,
      sentAt: row['created_at']! as String,
      artifactId: row['artifact_id'] as String?,
      artifactVersion: row['artifact_version'] as int?,
      attachmentId: row['attachment_id'] as String?,
      name: row['v_name'] as String?,
      mime: row['v_mime'] as String?,
      size: row['v_size'] as int?,
      sha256: row['v_sha256'] as String?,
      artifactState: artifactState,
      duplicate: duplicate,
    );
  }

  // ---------------------------------------------------------------------------
  // Receipt read-back (caller-owned transaction)
  // ---------------------------------------------------------------------------

  /// All committed receipts of one stable turn key, oldest append first.
  Future<List<OfficialWritebackReceipt>> receiptsForTurnInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required String turnKey,
  }) async {
    final rows = await tx.query(
      '$_receiptSelect WHERE r.owner_id = ? AND r.ai_id = ? '
      'AND r.conversation_id = ? AND r.turn_key = ? '
      'ORDER BY r.message_seq ASC, r.rowid ASC',
      [ownerAccountId, aiProfileId, conversationId, turnKey],
    );
    final receipts = <OfficialWritebackReceipt>[];
    for (final row in rows) {
      receipts.add(await _receiptFromRow(tx, row, duplicate: false));
    }
    return List<OfficialWritebackReceipt>.unmodifiable(receipts);
  }

  /// One committed receipt by stable operation key, or null when unknown.
  Future<OfficialWritebackReceipt?> receiptForOperationInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required String operationKey,
  }) async {
    final rows = await tx.query(
      '$_receiptSelect WHERE r.operation_key = ? AND r.owner_id = ? '
      'AND r.ai_id = ? AND r.conversation_id = ?',
      [operationKey, ownerAccountId, aiProfileId, conversationId],
    );
    if (rows.isEmpty) return null;
    return _receiptFromRow(tx, rows.single, duplicate: false);
  }
}
