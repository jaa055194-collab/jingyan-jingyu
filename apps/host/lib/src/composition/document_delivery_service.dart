/// R3/D2 separate send-to-conversation delivery.
///
/// Every send targets one exact immutable document version and needs its own
/// owner approval, built with the shared G4b [buildOfficialWritebackPreview]
/// and [OfficialPreviewApproval] contract (2-minute TTL, owner-only `once` /
/// `deny`, single use, bound to target + artifact version + sha256/size + the
/// live owner-AI grant revision). Approval records are durable in
/// `document_delivery_approvals`; the delivery itself reuses the G4b operation
/// key, `agent_artifact_versions` and `agent_writeback_receipts` conventions so
/// replay/restart never writes a second message, version or receipt.
///
/// First share into a conversation may be ANY committed version (a v2 created
/// privately is shared without backfilling v1); later shares must be strictly
/// newer. Nothing is written unless the owner approved that exact binding.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/official_session.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../agent_execution/agent_execution_lease.dart';
import '../documents/document_persistence.dart';
import '../messages/attachments.dart';
import '../references/content_references.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';

/// Session id used in the shared G4b preview/operation keys for D2 shares.
/// It is a constant binding label, not a DSH session: the owner-AI grant
/// revision is carried as the session/auth generation.
const String documentDeliverySessionId = 'document-library';

const String _targetPrivateShare = 'private_share';
const String _targetGroup = 'group';
const String _stateAvailable = 'available';
const String _stateUnavailable = 'unavailable';

/// Stable machine failure of a delivery route; never carries content or paths.
final class DocumentDeliveryFailure implements Exception {
  const DocumentDeliveryFailure(this.failure, [this.code]);

  final FailureCode failure;

  /// Stable conflict/denial code (`approval_expired`, `approval_required`,
  /// `approval_denied`, `stale`, `artifact_version_conflict`, ...).
  final String? code;

  @override
  String toString() => 'DocumentDeliveryFailure($failure, $code)';
}

/// Live owner-AI identity resolved inside the same transaction that reads or
/// writes delivery state.
final class DocumentDeliveryGrant {
  const DocumentDeliveryGrant({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.grantRevision,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final int grantRevision;
}

/// Revalidates the live credential + active owner-AI grant inside [tx].
typedef DocumentDeliveryAuthorizer =
    Future<DocumentDeliveryGrant> Function(Tx tx);

/// Durable approval + G4b-compatible delivery workhorse.
final class DocumentDeliveryService {
  DocumentDeliveryService({
    required Database database,
    required HostDocumentPersistence documents,
    required AttachmentService attachments,
    required MessageTxAppender messages,
    required ContentReferenceService references,
    MessageEventPublisher? publisher,
    AgentExecutionLease? executionLease,
    String executionHolderId = 'builtin-dsh',
  }) : _database = database,
       _documents = documents,
       _attachments = attachments,
       _messages = messages,
       _references = references,
       _executionLease = executionLease,
       _executionHolderId = executionHolderId,
       _publisher = publisher;

  final Database _database;
  final HostDocumentPersistence _documents;
  final AttachmentService _attachments;
  final MessageTxAppender _messages;
  final ContentReferenceService _references;
  final MessageEventPublisher? _publisher;

  /// R3/G7 PR2 execution-right fence for writeback submissions. Null keeps the
  /// pre-PR2 behaviour; when a lease is provisioned, result submission
  /// re-checks holder + generation and fails closed.
  final AgentExecutionLease? _executionLease;
  final String _executionHolderId;

  Database get database => _database;

  // ---------------------------------------------------------------------------
  // Approval request / decision
  // ---------------------------------------------------------------------------

  /// Creates (or returns) the pending owner approval for sending [artifactId]
  /// version [version] to [targetConversationId]. No message is sent.
  Future<Map<String, Object?>> requestApproval({
    required DocumentDeliveryAuthorizer authorize,
    required String artifactId,
    required int version,
    required String targetConversationId,
    required int nowMs,
  }) async {
    final result = await _database.transaction((tx) async {
      final grant = await authorize(tx);
      final record = await _versionInTx(tx, grant, artifactId, version);
      if (record == null) {
        throw const DocumentDeliveryFailure(FailureCode.notFound);
      }
      final targetKind = await _targetKindInTx(tx, grant, targetConversationId);
      if (targetKind == null) {
        throw const DocumentDeliveryFailure(FailureCode.notFound);
      }
      final preview = _preview(grant, record, targetConversationId, targetKind, nowMs);
      final rows = await tx.query(
        'SELECT * FROM document_delivery_approvals WHERE preview_key = ?',
        [preview.previewKey],
      );
      if (rows.isNotEmpty) {
        var row = rows.single;
        if (row['used_at_ms'] == null && (row['expires_at_ms']! as int) < nowMs) {
          // A pending OR approved-but-unused approval that ran out of time is
          // renewed in place: expiry never consumes the binding. A denied or
          // already-delivered approval stays final for this exact binding.
          final renewed = requestOfficialPreviewApproval(
            preview: preview,
            approvalId: row['approval_id']! as String,
            ownerAccountId: grant.ownerAccountId,
            nowMs: nowMs,
          );
          await tx.execute(
            'UPDATE document_delivery_approvals SET created_at_ms = ?, '
            'expires_at_ms = ?, auth_revision = ?, decision = NULL, '
            'decided_by = NULL, decided_at_ms = NULL '
            'WHERE approval_id = ? AND used_at_ms IS NULL',
            [
              renewed.createdAtMs,
              renewed.expiresAtMs,
              grant.grantRevision,
              renewed.approvalId,
            ],
          );
          row = (await tx.query(
            'SELECT * FROM document_delivery_approvals WHERE approval_id = ?',
            [renewed.approvalId],
          )).single;
        }
        return _approvalViewInTx(tx, row, preview, record, nowMs);
      }
      final approvalId = _approvalIdFor(preview.previewKey);
      final approval = requestOfficialPreviewApproval(
        preview: preview,
        approvalId: approvalId,
        ownerAccountId: grant.ownerAccountId,
        nowMs: nowMs,
      );
      await tx.execute(
        'INSERT INTO document_delivery_approvals('
        'approval_id,owner_id,ai_id,artifact_id,version,target_conversation_id,'
        'target_kind,session_id,turn_key,auth_revision,preview_key,'
        'content_digest,created_at_ms,expires_at_ms'
        ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        [
          approval.approvalId,
          grant.ownerAccountId,
          grant.aiProfileId,
          artifactId,
          version,
          targetConversationId,
          targetKind,
          documentDeliverySessionId,
          _turnKey(record),
          grant.grantRevision,
          preview.previewKey,
          preview.contentDigest,
          approval.createdAtMs,
          approval.expiresAtMs,
        ],
      );
      final row = (await tx.query(
        'SELECT * FROM document_delivery_approvals WHERE approval_id = ?',
        [approvalId],
      )).single;
      return _approvalViewInTx(tx, row, preview, record, nowMs);
    });
    return result;
  }

  /// Reads one approval without changing it.
  Future<Map<String, Object?>> readApproval({
    required DocumentDeliveryAuthorizer authorize,
    required String artifactId,
    required String approvalId,
    required int nowMs,
  }) => _database.transaction((tx) async {
    final grant = await authorize(tx);
    final row = await _approvalRowInTx(tx, grant, artifactId, approvalId);
    if (row == null) throw const DocumentDeliveryFailure(FailureCode.notFound);
    final record = await _versionInTx(
      tx,
      grant,
      artifactId,
      row['version']! as int,
    );
    if (record == null) throw const DocumentDeliveryFailure(FailureCode.notFound);
    final targetKind = row['target_kind']! as String;
    final preview = _preview(
      grant,
      record,
      row['target_conversation_id']! as String,
      targetKind,
      nowMs,
    );
    return _approvalViewInTx(tx, row, preview, record, nowMs);
  });

  /// Applies the owner's `once` / `deny` decision. The send itself is a
  /// separate [deliver] call, so a lost response never duplicates a message.
  Future<Map<String, Object?>> decideApproval({
    required DocumentDeliveryAuthorizer authorize,
    required String artifactId,
    required String approvalId,
    required String decision,
    required int nowMs,
  }) async {
    if (decision != 'once' && decision != 'deny') {
      throw const DocumentDeliveryFailure(FailureCode.invalidArgument);
    }
    return _database.transaction((tx) async {
      final grant = await authorize(tx);
      final row = await _approvalRowInTx(tx, grant, artifactId, approvalId);
      if (row == null) throw const DocumentDeliveryFailure(FailureCode.notFound);
      final approval = _approvalFromRow(row);
      final record = await _versionInTx(
        tx,
        grant,
        artifactId,
        row['version']! as int,
      );
      if (record == null) {
        throw const DocumentDeliveryFailure(FailureCode.notFound);
      }
      final targetKind = await _targetKindInTx(
        tx,
        grant,
        approval.targetId,
      );
      final preview = targetKind == null
          ? null
          : _preview(grant, record, approval.targetId, targetKind, nowMs);
      if (preview == null ||
          preview.previewKey != approval.previewKey ||
          preview.contentDigest != approval.contentDigest) {
        throw const DocumentDeliveryFailure(FailureCode.conflict, 'stale');
      }
      try {
        decideOfficialPreviewApproval(
          approval,
          actorId: grant.ownerAccountId,
          decision: decision,
          nowMs: nowMs,
        );
      } on FormatException catch (error) {
        throw DocumentDeliveryFailure(
          FailureCode.conflict,
          _decisionError(error),
        );
      }
      if (approval.decision == null) {
        await tx.execute(
          'UPDATE document_delivery_approvals SET decision = ?, decided_by = ?, '
          'decided_at_ms = ? WHERE approval_id = ? AND decision IS NULL',
          [decision, grant.ownerAccountId, nowMs, approval.approvalId],
        );
      }
      final refreshed = (await tx.query(
        'SELECT * FROM document_delivery_approvals WHERE approval_id = ?',
        [approval.approvalId],
      )).single;
      return _approvalViewInTx(tx, refreshed, preview, record, nowMs);
    });
  }

  // ---------------------------------------------------------------------------
  // Delivery (only after an approved, unexpired, unused exact binding)
  // ---------------------------------------------------------------------------

  /// Sends the approved document version to the bound target conversation as
  /// an AI `kind=file` message. Returns `{receipt, duplicate}`.
  Future<Map<String, Object?>> deliver({
    required DocumentDeliveryAuthorizer authorize,
    required String artifactId,
    required String approvalId,
    required int nowMs,
  }) async {
    // Preflight: resolve the exact binding, check the approval and return an
    // existing receipt without copying bytes when this delivery already exists.
    final preflight = await _database.transaction((tx) async {
      final grant = await authorize(tx);
      final row = await _approvalRowInTx(tx, grant, artifactId, approvalId);
      if (row == null) throw const DocumentDeliveryFailure(FailureCode.notFound);
      final record = await _versionInTx(
        tx,
        grant,
        artifactId,
        row['version']! as int,
      );
      if (record == null) {
        throw const DocumentDeliveryFailure(FailureCode.notFound);
      }
      final targetConversationId = row['target_conversation_id']! as String;
      final targetKind = row['target_kind']! as String;
      // The target is revalidated at send time too: losing membership or the
      // owner-AI grant after approval makes the binding stale.
      final liveKind = await _targetKindInTx(tx, grant, targetConversationId);
      if (liveKind == null || liveKind != targetKind) {
        throw const DocumentDeliveryFailure(FailureCode.conflict, 'stale');
      }
      final request = _writebackRequest(
        grant,
        record,
        targetConversationId,
        targetKind,
      );
      final operation = _artifactOperation(request);
      final existing = await _existingReceiptInTx(
        tx,
        operation: operation,
        ownerId: grant.ownerAccountId,
        aiProfileId: grant.aiProfileId,
        conversationId: targetConversationId,
      );
      if (existing != null) {
        final receipt = await _receiptForRow(
          tx,
          existing,
          duplicate: true,
          ownerId: grant.ownerAccountId,
          fallback: record,
        );
        return (
          existing: receipt,
          record: record,
          grant: grant,
          approval: null as OfficialPreviewApproval?,
          operation: operation,
          targetConversationId: targetConversationId,
          targetKind: targetKind,
        );
      }
      final preview = _preview(
        grant,
        record,
        targetConversationId,
        targetKind,
        nowMs,
      );
      final approval = _approvalFromRow(row);
      if (approval.failedReason(preview, nowMs) != null) {
        throw DocumentDeliveryFailure(
          FailureCode.conflict,
          approval.failedReason(preview, nowMs),
        );
      }
      return (
        existing: null as OfficialWritebackReceipt?,
        record: record,
        grant: grant,
        approval: approval,
        operation: operation,
        targetConversationId: targetConversationId,
        targetKind: targetKind,
      );
    });
    if (preflight.existing != null) {
      return {
        'receipt': preflight.existing!.toJson(),
        'duplicate': true,
      };
    }
    final record = preflight.record;
    final staged = await _attachments.stageDeliveredLibraryCopy(
      sourceOwnerAccountId: preflight.grant.ownerAccountId,
      sourceAttachmentId: record.storageKey,
      targetOwnerAccountId: preflight.grant.aiAccountId,
      conversationId: preflight.targetConversationId,
    );
    if (staged.isErr) {
      throw DocumentDeliveryFailure(staged.failureOrNull!.code);
    }
    final DeliveredAttachment delivered = staged.value;
    try {
      final committed = await _database.transaction((tx) async {
        final grant = await authorize(tx);
        if (grant.ownerAccountId != preflight.grant.ownerAccountId ||
            grant.aiProfileId != preflight.grant.aiProfileId ||
            grant.aiAccountId != preflight.grant.aiAccountId) {
          throw const DocumentDeliveryFailure(FailureCode.notFound);
        }
        // R3/G7 PR2: a writeback is the "result submission" re-check point. A
        // provisioned lease must still allow this holder; a frozen or stale
        // lease refuses before any message or receipt is written.
        if (_executionLease != null) {
          try {
            await _executionLease.assertWritebackAllowedInTx(
              tx,
              grant.ownerAccountId,
              grant.aiProfileId,
              _executionHolderId,
            );
          } on AgentExecutionLeaseDenied {
            throw const DocumentDeliveryFailure(
              FailureCode.conflict,
              'execution_lease_stale',
            );
          }
        }
        final targetConversationId = preflight.targetConversationId;
        final liveKind = await _targetKindInTx(tx, grant, targetConversationId);
        if (liveKind == null || liveKind != preflight.targetKind) {
          throw const DocumentDeliveryFailure(FailureCode.conflict, 'stale');
        }
        final request = _writebackRequest(
          grant,
          record,
          targetConversationId,
          preflight.targetKind,
        );
        final operation = _artifactOperation(request);
        final existing = await _existingReceiptInTx(
          tx,
          operation: operation,
          ownerId: grant.ownerAccountId,
          aiProfileId: grant.aiProfileId,
          conversationId: targetConversationId,
        );
        if (existing != null) {
          return (
            receipt: await _receiptForRow(
              tx,
              existing,
              duplicate: true,
              ownerId: grant.ownerAccountId,
              fallback: record,
            ),
            created: null as StoredMessage?,
          );
        }
        final row = await _approvalRowInTx(tx, grant, artifactId, approvalId);
        if (row == null) throw const DocumentDeliveryFailure(FailureCode.notFound);
        if (row['used_at_ms'] != null) {
          throw const DocumentDeliveryFailure(FailureCode.conflict, 'approval_used');
        }
        final preview = _preview(
          grant,
          record,
          targetConversationId,
          preflight.targetKind,
          nowMs,
        );
        final approval = _approvalFromRow(row);
        final reason = approval.failedReason(preview, nowMs);
        if (reason != null) {
          throw DocumentDeliveryFailure(FailureCode.conflict, reason);
        }
        // First share into a conversation may be ANY committed version (v2
        // without backfilling v1); every later share must be strictly newer.
        final currentRows = await tx.query(
          'SELECT MAX(version) AS v FROM agent_artifact_versions '
          'WHERE owner_id = ? AND ai_id = ? AND conversation_id = ? '
          'AND artifact_id = ?',
          [grant.ownerAccountId, grant.aiProfileId, targetConversationId, artifactId],
        );
        final current = currentRows.single['v'];
        if (current is int && record.version <= current) {
          throw const DocumentDeliveryFailure(
            FailureCode.conflict,
            'artifact_version_conflict',
          );
        }
        await delivered.insertInTransaction(tx);
        final appended = await _messages.appendInTransaction(
          tx,
          conversationId: targetConversationId,
          senderId: grant.aiAccountId,
          clientMsgId: operation.clientMsgId,
          kind: MessageKind.file,
          body: <String, Object?>{
            'attachmentId': delivered.attachmentId,
            'name': record.name,
            'mime': record.mime,
            'size': record.size,
            'sha256': delivered.sha256,
            'artifactId': record.artifactId,
            'version': record.version,
            if (record.baseVersion != null) 'baseVersion': record.baseVersion,
            'source': 'agent',
            'writebackKey': operation.operationKey,
            'turnKey': operation.turnKey,
            'sessionId': documentDeliverySessionId,
            'sessionGeneration': grant.grantRevision,
            'authGeneration': grant.grantRevision,
            'stableSourceId': operation.stableSourceId,
          },
          origin: MessageOrigin.agent,
        );
        if (appended.isErr || appended.value.duplicate) {
          // A message with this deterministic clientMsgId but no receipt is an
          // unverifiable partial state: fail closed instead of duplicating.
          throw const DocumentDeliveryFailure(FailureCode.conflict, 'conflict');
        }
        final message = appended.value.message;
        final sentAt = message.sentAt.toUtc().toIso8601String();
        await tx.execute(
          'INSERT INTO agent_artifact_versions('
          'owner_id,ai_id,conversation_id,artifact_id,version,base_version,'
          'name,mime,attachment_id,sha256,size,message_id,source_turn_id,'
          'source_message_id,operation_key,created_at'
          ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            grant.ownerAccountId,
            grant.aiProfileId,
            targetConversationId,
            record.artifactId,
            record.version,
            record.baseVersion,
            record.name,
            record.mime,
            delivered.attachmentId,
            delivered.sha256,
            delivered.size,
            message.messageId,
            operation.turnKey,
            message.messageId,
            operation.operationKey,
            sentAt,
          ],
        );
        await tx.execute(
          'INSERT INTO agent_writeback_receipts('
          'operation_key,owner_id,ai_id,conversation_id,part,turn_key,'
          'stable_source_id,session_id,session_generation,auth_generation,'
          'digest,message_id,message_seq,artifact_id,artifact_version,'
          'attachment_id,created_at'
          ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            operation.operationKey,
            grant.ownerAccountId,
            grant.aiProfileId,
            targetConversationId,
            OfficialWritebackPart.artifact.wire,
            operation.turnKey,
            operation.stableSourceId,
            documentDeliverySessionId,
            grant.grantRevision,
            grant.grantRevision,
            operation.digest,
            message.messageId,
            message.seq,
            record.artifactId,
            record.version,
            delivered.attachmentId,
            sentAt,
          ],
        );
        final used = await tx.execute(
          'UPDATE document_delivery_approvals SET used_at_ms = ?, '
          'delivered_operation_key = ? WHERE approval_id = ? '
          'AND used_at_ms IS NULL',
          [nowMs, operation.operationKey, approvalId],
        );
        if (used != 1) {
          throw const DocumentDeliveryFailure(FailureCode.conflict, 'approval_used');
        }
        final state = await _artifactStateInTx(
          tx,
          principal: grant.ownerAccountId,
          messageId: message.messageId,
        );
        final receipt = OfficialWritebackReceipt(
          operationKey: operation.operationKey,
          part: OfficialWritebackPart.artifact,
          messageId: message.messageId,
          conversationId: targetConversationId,
          seq: message.seq,
          stableSourceId: operation.stableSourceId,
          turnKey: operation.turnKey,
          digest: operation.digest,
          sentAt: sentAt,
          artifactId: record.artifactId,
          artifactVersion: record.version,
          attachmentId: delivered.attachmentId,
          name: record.name,
          mime: record.mime,
          size: delivered.size,
          sha256: delivered.sha256,
          artifactState: state,
          duplicate: false,
        );
        return (receipt: receipt, created: message);
      });
      final created = committed.created;
      if (created != null) {
        final eventPublisher = _publisher;
        if (eventPublisher != null) {
          try {
            eventPublisher.publishMessageEvent(created.toPayload());
          } catch (_) {
            // Canonical rows are durable; real-time delivery is best effort.
          }
        }
      } else {
        // The transaction found an existing receipt: this staged copy was never
        // inserted, so remove the orphan blob.
        await delivered.discard();
      }
      return {
        'receipt': committed.receipt.toJson(),
        'duplicate': committed.receipt.duplicate,
      };
    } on DocumentDeliveryFailure {
      await delivered.discard();
      rethrow;
    } catch (_) {
      await delivered.discard();
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // G4b-compatible request / preview helpers
  // ---------------------------------------------------------------------------

  OfficialWritebackTarget _targetEnum(String kind) => kind == _targetGroup
      ? OfficialWritebackTarget.group
      : OfficialWritebackTarget.privateShare;

  String _turnKey(DocumentArtifactVersion record) =>
      'docshare:${record.artifactId}@${record.version}';

  OfficialWritebackArtifact _artifactFor(DocumentArtifactVersion record) =>
      OfficialWritebackArtifact(
        artifactId: record.artifactId,
        version: record.version,
        baseVersion: record.baseVersion,
        name: record.name,
        mime: record.mime,
        sha256: record.sha256,
        size: record.size,
      );

  OfficialWritebackRequest _writebackRequest(
    DocumentDeliveryGrant grant,
    DocumentArtifactVersion record,
    String targetConversationId,
    String targetKind,
  ) => OfficialWritebackRequest(
    ownerAccountId: grant.ownerAccountId,
    aiProfileId: grant.aiProfileId,
    aiAccountId: grant.aiAccountId,
    conversationId: targetConversationId,
    sessionId: documentDeliverySessionId,
    // The live owner-AI grant revision is the binding "generation": a rebind
    // or revoke changes the preview key and invalidates older approvals.
    sessionGeneration: grant.grantRevision,
    authGeneration: grant.grantRevision,
    target: _targetEnum(targetKind),
    targetId: targetConversationId,
    turn: OfficialWritebackTurn(
      turnKey: _turnKey(record),
      artifacts: [_artifactFor(record)],
    ),
  );

  OfficialWritebackPreview _preview(
    DocumentDeliveryGrant grant,
    DocumentArtifactVersion record,
    String targetConversationId,
    String targetKind,
    int nowMs,
  ) => buildOfficialWritebackPreview(
    request: _writebackRequest(grant, record, targetConversationId, targetKind),
    nowMs: nowMs,
  );

  OfficialWritebackOperation _artifactOperation(OfficialWritebackRequest request) {
    final operations = officialWritebackOperationsForTurn(
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      conversationId: request.conversationId,
      target: request.target.wire,
      targetId: request.targetId,
      turn: request.turn,
    );
    return operations.singleWhere(
      (operation) => operation.part == OfficialWritebackPart.artifact,
    );
  }

  String _approvalIdFor(String previewKey) =>
      'docsend_${sha256.convert(utf8.encode('v1|$previewKey')).toString().substring(0, 24)}';

  String _decisionError(FormatException error) {
    final message = error.message;
    if (message.contains('approval_expired')) return 'approval_expired';
    if (message.contains('approval_already_decided')) {
      return 'approval_already_decided';
    }
    return 'invalid_approval';
  }

  // ---------------------------------------------------------------------------
  // SQL helpers (caller owns the transaction)
  // ---------------------------------------------------------------------------

  Future<DocumentArtifactVersion?> _versionInTx(
    Tx tx,
    DocumentDeliveryGrant grant,
    String artifactId,
    int version,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM document_artifact_versions WHERE owner_id = ? '
      'AND ai_id = ? AND artifact_id = ? AND version = ?',
      [grant.ownerAccountId, grant.aiProfileId, artifactId, version],
    );
    return rows.isEmpty ? null : _documents.versionFromRow(rows.single);
  }

  Future<Map<String, Object?>?> _approvalRowInTx(
    Tx tx,
    DocumentDeliveryGrant grant,
    String artifactId,
    String approvalId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM document_delivery_approvals WHERE approval_id = ? '
      'AND owner_id = ? AND ai_id = ? AND artifact_id = ?',
      [approvalId, grant.ownerAccountId, grant.aiProfileId, artifactId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  /// Resolves whether the AI may post in [conversationId] and returns the
  /// preview target kind, or null for a missing/unauthorized target. Only a
  /// group or an owner↔AI direct conversation can be a share target.
  Future<String?> _targetKindInTx(
    Tx tx,
    DocumentDeliveryGrant grant,
    String conversationId,
  ) async {
    if (conversationId.isEmpty || conversationId.length > 128) return null;
    final group = await tx.query(
      'SELECT 1 FROM social_conversations WHERE id = ?',
      [conversationId],
    );
    if (group.isNotEmpty) {
      final member = await tx.query(
        'SELECT 1 FROM social_members WHERE conversation_id = ? AND account_id = ?',
        [conversationId, grant.aiAccountId],
      );
      return member.isEmpty ? null : _targetGroup;
    }
    final direct = await tx.query(
      'SELECT 1 FROM direct_conversations WHERE id = ?',
      [conversationId],
    );
    if (direct.isEmpty) return null;
    // Posting as the AI in an owner-AI direct conversation requires the live
    // active grant for THIS owner/AI (matching the route authorization).
    final grantRow = await tx.query(
      'SELECT 1 FROM owner_ai_direct_grants WHERE owner_account_id = ? '
      'AND ai_profile_id = ? AND ai_account_id = ? AND conversation_id = ? '
      'AND enabled = 1',
      [
        grant.ownerAccountId,
        grant.aiProfileId,
        grant.aiAccountId,
        conversationId,
      ],
    );
    if (grantRow.isEmpty) return null;
    return _targetPrivateShare;
  }

  static const String _receiptSelect =
      'SELECT r.*, v.name AS v_name, v.mime AS v_mime, v.size AS v_size, '
      'v.sha256 AS v_sha256 '
      'FROM agent_writeback_receipts r '
      'LEFT JOIN agent_artifact_versions v ON v.operation_key = r.operation_key ';

  Future<Map<String, Object?>?> _existingReceiptInTx(
    Tx tx, {
    required OfficialWritebackOperation operation,
    required String ownerId,
    required String aiProfileId,
    required String conversationId,
  }) async {
    final rows = await tx.query(
      '$_receiptSelect WHERE r.operation_key = ? AND r.owner_id = ? '
      'AND r.ai_id = ? AND r.conversation_id = ?',
      [operation.operationKey, ownerId, aiProfileId, conversationId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<OfficialWritebackReceipt> _receiptForRow(
    Tx tx,
    Map<String, Object?> row, {
    required bool duplicate,
    required String ownerId,
    required DocumentArtifactVersion fallback,
  }) async {
    final messageId = row['message_id']! as String;
    final state = await _artifactStateInTx(
      tx,
      principal: ownerId,
      messageId: messageId,
    );
    final name = row['v_name'];
    final mime = row['v_mime'];
    final size = row['v_size'];
    final sha256 = row['v_sha256'];
    return OfficialWritebackReceipt(
      operationKey: row['operation_key']! as String,
      part: OfficialWritebackPart.parse(row['part']),
      messageId: messageId,
      conversationId: row['conversation_id']! as String,
      seq: row['message_seq']! as int,
      stableSourceId: row['stable_source_id']! as String,
      turnKey: row['turn_key']! as String,
      digest: row['digest']! as String,
      sentAt: row['created_at']! as String,
      artifactId: (row['artifact_id'] as String?) ?? fallback.artifactId,
      artifactVersion: (row['artifact_version'] as int?) ?? fallback.version,
      attachmentId: row['attachment_id'] as String?,
      name: name is String ? name : fallback.name,
      mime: mime is String ? mime : fallback.mime,
      size: size is int ? size : fallback.size,
      sha256: sha256 is String ? sha256 : fallback.sha256,
      artifactState: state,
      duplicate: duplicate,
    );
  }

  Future<String> _artifactStateInTx(
    Tx tx, {
    required String principal,
    required String messageId,
  }) async {
    try {
      final decision = await _references.decideSourceInTransaction(
        tx,
        principal: principal,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: ContentReferenceService.messageAttachmentSlot,
        purpose: 'history',
      );
      return decision.visible ? _stateAvailable : _stateUnavailable;
    } catch (_) {
      // The receipt still exists; a failed visibility probe fails closed.
      return _stateUnavailable;
    }
  }

  OfficialPreviewApproval _approvalFromRow(Map<String, Object?> row) {
    final approval = OfficialPreviewApproval(
      approvalId: row['approval_id']! as String,
      previewKey: row['preview_key']! as String,
      target: row['target_kind']! as String,
      targetId: row['target_conversation_id']! as String,
      contentDigest: row['content_digest']! as String,
      requestedBy: row['owner_id']! as String,
      createdAtMs: row['created_at_ms']! as int,
      expiresAtMs: row['expires_at_ms']! as int,
      decision: row['decision'] as String?,
      decidedBy: row['decided_by'] as String?,
      decidedAtMs: row['decided_at_ms'] as int?,
      usedAtMs: row['used_at_ms'] as int?,
    );
    return approval;
  }

  Future<Map<String, Object?>> _approvalViewInTx(
    Tx tx,
    Map<String, Object?> row,
    OfficialWritebackPreview preview,
    DocumentArtifactVersion record,
    int nowMs,
  ) async {
    final approval = _approvalFromRow(row);
    final usedAtMs = approval.usedAtMs;
    final String status;
    if (usedAtMs != null) {
      status = 'used';
    } else if (approval.decision == 'deny') {
      status = 'denied';
    } else if (approval.decision == 'once') {
      status = nowMs <= approval.expiresAtMs ? 'approved' : 'expired';
    } else {
      status = nowMs <= approval.expiresAtMs ? 'pending' : 'expired';
    }
    Map<String, Object?>? delivery;
    final operationKey = row['delivered_operation_key'];
    if (operationKey is String) {
      final receiptRows = await tx.query(
        'SELECT r.*, v.name AS v_name, v.mime AS v_mime, v.size AS v_size, '
        'v.sha256 AS v_sha256 FROM agent_writeback_receipts r '
        'LEFT JOIN agent_artifact_versions v ON v.operation_key = r.operation_key '
        'WHERE r.operation_key = ?',
        [operationKey],
      );
      if (receiptRows.isNotEmpty) {
        final receipt = await _receiptForRow(
          tx,
          receiptRows.single,
          duplicate: true,
          ownerId: approval.requestedBy,
          fallback: record,
        );
        delivery = receipt.toJson();
      }
    }
    return {
      'approvalId': approval.approvalId,
      'artifactId': record.artifactId,
      'version': record.version,
      'sha256': record.sha256,
      'size': record.size,
      'name': record.name,
      'mime': record.mime,
      'targetConversationId': approval.targetId,
      'target': approval.target,
      'previewKey': approval.previewKey,
      'contentDigest': approval.contentDigest,
      'status': status,
      'decision': approval.decision,
      'createdAtMs': approval.createdAtMs,
      'expiresAtMs': approval.expiresAtMs,
      'decidedAtMs': ?approval.decidedAtMs,
      'usedAtMs': ?usedAtMs,
      'preview': preview.toJson(),
      'delivery': ?delivery,
    };
  }
}

extension on OfficialPreviewApproval {
  /// Machine reason this approval cannot authorize a delivery right now, or
  /// null when it is a valid, unused, unexpired `once` approval for [preview].
  String? failedReason(OfficialWritebackPreview preview, int nowMs) {
    if (officialPreviewApprovalValid(this, preview: preview, nowMs: nowMs)) {
      return null;
    }
    if (usedAtMs != null) return 'approval_used';
    if (decision == 'deny') return 'approval_denied';
    if (nowMs > expiresAtMs) return 'approval_expired';
    if (decision == null) return 'approval_required';
    return 'stale';
  }
}
