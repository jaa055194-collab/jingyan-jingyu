import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../references/content_references.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';
import 'message_dispatch.dart';
import 'message_store.dart';

/// Final same-transaction authorization for a message claiming generated-image
/// provenance. Composition supplies the policy so M03 does not import M05/M04.
typedef GeneratedImageAppendGuard =
    Future<Result<void>> Function(
      Tx tx, {
      required String generationId,
      required String senderId,
      required String conversationId,
      required String attachmentId,
    });

/// Persistent message kernel. The caller owns database/cipher lifetimes.
///
/// MessageStore has no Principal argument: authorization and conversation
/// membership checks belong to the MembershipCheck/service boundary. This
/// repository deliberately provides no user isolation or permission decisions.
class SqliteMessageStore implements MessageStore, MessageTxAppender {
  SqliteMessageStore({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    GeneratedImageAppendGuard? generatedImageGuard,
    this.followUps,
    ContentReferenceService? references,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId,
       _generatedImageGuard = generatedImageGuard,
       _references = references;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;
  final GeneratedImageAppendGuard? _generatedImageGuard;

  /// M1 transactional follow-up registrar. When set, every append carrying an
  /// origin and every edit/recall registers its per-destination dispatch jobs
  /// inside the same transaction. Composition attaches the accepted-message
  /// dispatcher; leaving it null preserves the pre-M1 no-follow-up behavior.
  MessageFollowUps<Tx>? followUps;

  /// R3/N2 read-coverage hook: runs inside [ack]'s transaction so deliveries of
  /// this device covered by the acknowledged seq gain their first read time
  /// atomically with the ACK.
  MessageAckFollowUps<Tx>? ackFollowUps;

  /// R3/A1 reference index. When wired by the composition root, append, edit
  /// and recall maintain the message's attachment reference in the same
  /// transaction as the message row itself.
  final ContentReferenceService? _references;

  /// 旧宿主只写 message_acks；首次需要账号合并位点时按 device 表归属回填一次。
  bool _legacyAccountReadsChecked = false;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  static const _generatedProvenanceMarkers = {
    'generationId',
    'generated',
    'generatedLabel',
  };
  static const _generatedImageBodyFields = {
    'attachmentId',
    ..._generatedProvenanceMarkers,
  };

  /// Generated provenance is a trusted, closed shape. Any claimed provenance
  /// must pass the injected grant policy in this same transaction, before an
  /// existing idempotency row can be returned.
  Future<Result<({String generationId, String attachmentId})?>>
  _authorizeGeneratedBody(
    Tx tx, {
    required MessageKind kind,
    required String senderId,
    required String conversationId,
    required Map<String, Object?> body,
  }) async {
    final claimsGenerated = body.keys.any(_generatedProvenanceMarkers.contains);
    if (!claimsGenerated) return const Ok(null);
    if (kind != MessageKind.image ||
        body.length != _generatedImageBodyFields.length ||
        body.keys.any((key) => !_generatedImageBodyFields.contains(key)) ||
        body['generated'] != true ||
        body['generatedLabel'] != '生成') {
      return err(FailureCode.invalidArgument, 'Invalid generated provenance');
    }
    final generationId = body['generationId'];
    final attachmentId = body['attachmentId'];
    if (generationId is! String || attachmentId is! String) {
      return err(FailureCode.invalidArgument, 'Invalid generated provenance');
    }
    try {
      validateId(generationId, kind: 'generation');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid generated provenance');
    }
    final guard = _generatedImageGuard;
    if (guard == null) {
      return err(FailureCode.forbidden, 'Generated image send unavailable');
    }
    final allowed = await guard(
      tx,
      generationId: generationId,
      senderId: senderId,
      conversationId: conversationId,
      attachmentId: attachmentId,
    );
    if (allowed.isErr) return Err(allowed.failureOrNull!);
    return Ok((generationId: generationId, attachmentId: attachmentId));
  }

  bool _matchesGeneratedBody(
    StoredMessage message,
    ({String generationId, String attachmentId}) expected,
  ) =>
      message.kind == MessageKind.image &&
      message.body['generationId'] == expected.generationId &&
      message.body['generated'] == true &&
      message.body['generatedLabel'] == '生成' &&
      message.body['attachmentId'] is String;

  @override
  Future<Result<AppendResult>> append({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  }) async {
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      return err(
        FailureCode.invalidArgument,
        'clientMsgId length must be 1–64',
      );
    }
    // A failed transaction (including commit) must escape: returning an error
    // inside the callback would commit any preceding sequence allocation.
    return _database.transaction(
      (tx) => appendInTransaction(
        tx,
        conversationId: conversationId,
        senderId: senderId,
        clientMsgId: clientMsgId,
        kind: kind,
        body: body,
      ),
    );
  }

  /// Appends using an active caller-owned transaction, without opening another
  /// transaction or making outer Database calls. Authorization remains the
  /// caller's responsibility; this helper makes no permission decisions.
  ///
  /// The result is provisional until the caller commits. An Err does not roll
  /// back earlier caller writes: throw from the transaction callback when those
  /// writes must also be reverted. Storage/cipher exceptions propagate and must
  /// not be swallowed if the caller requires the entire transaction to roll back.
  @override
  Future<Result<AppendResult>> appendInTransaction(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
    String? origin,
  }) async {
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      return err(
        FailureCode.invalidArgument,
        'clientMsgId length must be 1–64',
      );
    }
    final generated = await _authorizeGeneratedBody(
      tx,
      kind: kind,
      senderId: senderId,
      conversationId: conversationId,
      body: body,
    );
    if (generated.isErr) return Err(generated.failureOrNull!);
    final existing = await tx.query(
      '''
SELECT * FROM messages
WHERE conversation_id = ? AND sender_id = ? AND client_msg_id = ?
''',
      [conversationId, senderId, clientMsgId],
    );
    if (existing.isNotEmpty) {
      final stored = _read(existing.single);
      if (stored.isErr) return Err(stored.failureOrNull!);
      final expected = generated.value;
      if (expected != null && !_matchesGeneratedBody(stored.value, expected)) {
        return err(
          FailureCode.conflict,
          'Generated delivery idempotency mismatch',
        );
      }
      return Ok(AppendResult(stored.value, duplicate: true));
    }
    final String encoded;
    try {
      encoded = jsonEncode(body);
    } on JsonUnsupportedObjectError {
      return err<AppendResult>(
        FailureCode.invalidArgument,
        'Body must be a JSON object',
      );
    }
    final id = _newId();
    final sealed = _cipher.encrypt(encoded, aad: 'messages:body:$id');
    final seq = await headSeqInTransaction(tx, conversationId) + 1;
    final sentAt = clock.now().toUtc();
    await tx.execute(
      '''
INSERT INTO message_heads(conversation_id, seq) VALUES (?, ?)
ON CONFLICT(conversation_id) DO UPDATE SET seq = excluded.seq
''',
      [conversationId, seq],
    );
    await tx.execute(
      '''
INSERT INTO messages(message_id, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?)
''',
      [
        id,
        conversationId,
        seq,
        senderId,
        clientMsgId,
        kind.wire,
        sealed,
        sentAt.toIso8601String(),
      ],
    );
    // R3 M1: register per-destination follow-ups in this same transaction.
    // Throwing here rolls the message and its sequence allocation back.
    final registrar = followUps;
    if (registrar != null && origin != null) {
      await registrar.enqueueInTransaction(tx, id, origin, 0);
    }
    // Decode the serialized snapshot, so later mutations of nested caller
    // maps cannot change the returned message relative to persistent data.
    final decodedBody = Map<String, Object?>.unmodifiable(
      jsonDecode(encoded) as Map<String, dynamic>,
    );
    final refs = _references;
    if (refs != null) {
      await refs.reindexMessageInTransaction(
        tx,
        messageId: id,
        conversationId: conversationId,
        seq: seq,
        senderId: senderId,
        kindWire: kind.wire,
        body: decodedBody,
        revision: 0,
        sentAt: sentAt,
      );
    }
    return Ok(
      AppendResult(
        StoredMessage(
          conversationId: conversationId,
          seq: seq,
          messageId: id,
          senderId: senderId,
          clientMsgId: clientMsgId,
          kind: kind,
          body: decodedBody,
          sentAt: sentAt,
        ),
        duplicate: false,
      ),
    );
  }

  Result<StoredMessage> _read(Map<String, Object?> row) {
    final id = row['message_id'] as String;
    final decoded = _cipher.decrypt(
      row['body'] as String,
      aad: 'messages:body:$id',
    );
    if (decoded.isErr) {
      return err(FailureCode.internal, 'Stored message body cannot be decoded');
    }
    try {
      final body = jsonDecode(decoded.value);
      if (body is! Map<String, dynamic>) {
        return err(
          FailureCode.internal,
          'Stored message body is not an object',
        );
      }
      final kind = MessageKind.tryParse(row['kind'] as String);
      if (kind == null) {
        return err(FailureCode.internal, 'Stored message kind is invalid');
      }
      return Ok(
        StoredMessage(
          conversationId: row['conversation_id'] as String,
          seq: row['seq'] as int,
          messageId: id,
          senderId: row['sender_id'] as String,
          clientMsgId: row['client_msg_id'] as String,
          kind: kind,
          body: Map<String, Object?>.unmodifiable(body),
          sentAt: DateTime.parse(row['sent_at'] as String).toUtc(),
          revision: (row['revision'] as int?) ?? 0,
        ),
      );
    } on FormatException {
      return err(FailureCode.internal, 'Stored message encoding is invalid');
    }
  }

  /// Recovery-only lookup by the canonical send idempotency key.
  ///
  /// Used by the durable dispatch queue to promote an intent whose HTTP request
  /// crashed between append and promotion. Authorization belongs to the caller.
  Future<Result<StoredMessage>> readByClientMsgId({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
  }) async {
    final rows = await _database.query(
      '''
SELECT * FROM messages
WHERE conversation_id = ? AND sender_id = ? AND client_msg_id = ?
''',
      [conversationId, senderId, clientMsgId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'message not found');
    }
    return _read(rows.single);
  }

  @override
  Future<Result<SyncPage>> since({
    required String conversationId,
    required int afterSeq,
    int limit = 200,
  }) async {
    if (afterSeq < 0 || limit <= 0 || limit > 1000) {
      return err(FailureCode.invalidArgument, 'Invalid sequence or page limit');
    }
    final rows = await _database.query(
      '''
SELECT * FROM messages WHERE conversation_id = ? AND seq > ? ORDER BY seq LIMIT ?
''',
      [conversationId, afterSeq, limit + 1],
    );
    final messages = <StoredMessage>[];
    for (final row in rows.take(limit)) {
      final result = _read(row);
      if (result.isErr) return Err(result.failureOrNull!);
      messages.add(result.value);
    }
    return Ok(SyncPage(messages, hasMore: rows.length > limit));
  }

  @override
  Future<int> ack({
    required String conversationId,
    required String deviceId,
    required int seq,
    String? accountId,
  }) async {
    final deviceSeq = await _database.transaction((tx) async {
      if (accountId != null) await _backfillLegacyAccountReads(tx);
      final head = await headSeqInTransaction(tx, conversationId);
      final clamped = seq.clamp(0, head);
      await tx.execute(
        '''
INSERT INTO message_acks(conversation_id, device_id, seq) VALUES (?, ?, ?)
ON CONFLICT(conversation_id, device_id) DO UPDATE SET seq = MAX(message_acks.seq, excluded.seq)
''',
        [conversationId, deviceId, clamped],
      );
      final deviceSeq =
          (await tx.query(
                '''
SELECT seq FROM message_acks WHERE conversation_id = ? AND device_id = ?
''',
                [conversationId, deviceId],
              )).single['seq']
              as int;
      if (accountId != null) {
        // 账号合并上界单调前进：所有设备的已读最大值只增不减，设备撤销或
        // 乱序/重放 ACK 都不能把它拉低。
        await tx.execute(
          '''
INSERT INTO message_account_reads(conversation_id, account_id, seq) VALUES (?, ?, ?)
ON CONFLICT(conversation_id, account_id) DO UPDATE SET seq = MAX(message_account_reads.seq, excluded.seq)
''',
          [conversationId, accountId, clamped],
        );
      }
      // R3/N2: register the first read time of deliveries covered by this ACK
      // in the same transaction. Evidence is best effort and never fails the
      // ACK itself.
      final hook = ackFollowUps;
      if (hook != null && accountId != null) {
        try {
          await hook.onAckInTransaction(
            tx,
            accountId: accountId,
            deviceId: deviceId,
            conversationId: conversationId,
            seq: clamped,
            at: clock.now().toUtc(),
          );
        } catch (_) {
          // Keep the ACK committed even if timeline bookkeeping fails.
        }
      }
      return deviceSeq;
    });
    if (accountId != null) _legacyAccountReadsChecked = true;
    return deviceSeq;
  }

  @override
  Future<int> accountReadSeq({
    required String conversationId,
    required String accountId,
  }) async {
    if (!_legacyAccountReadsChecked) {
      await _database.transaction(_backfillLegacyAccountReads);
      _legacyAccountReadsChecked = true;
    }
    final rows = await _database.query(
      'SELECT seq FROM message_account_reads '
      'WHERE conversation_id = ? AND account_id = ?',
      [conversationId, accountId],
    );
    return rows.isEmpty ? 0 : rows.single['seq'] as int;
  }

  /// 把升级前只写 `message_acks` 的设备记录按 `device.account_id` 归并到
  /// 账号合并表。缩减迁移集的测试库可能没有 device 表：此时只创建/保留账号
  /// 表即可。幂等（ON CONFLICT 取最大值），事务回滚后可安全重试。
  Future<void> _backfillLegacyAccountReads(Tx tx) async {
    final tables = await tx.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('device', 'message_account_reads')",
    );
    final names = {for (final row in tables) row['name'] as String?};
    if (!names.contains('device') || !names.contains('message_account_reads')) {
      return;
    }
    await tx.execute('''
INSERT INTO message_account_reads(conversation_id, account_id, seq)
SELECT a.conversation_id, d.account_id, MAX(a.seq)
FROM message_acks a JOIN device d ON d.id = a.device_id
GROUP BY a.conversation_id, d.account_id
ON CONFLICT(conversation_id, account_id) DO UPDATE SET seq = MAX(message_account_reads.seq, excluded.seq)
''');
  }

  /// Reads the head within a caller-owned membership transaction, so joining
  /// a conversation and establishing its history boundary are atomic.
  Future<int> headSeqInTransaction(Tx tx, String conversationId) async {
    final rows = await tx.query(
      'SELECT seq FROM message_heads WHERE conversation_id = ?',
      [conversationId],
    );
    return rows.isEmpty ? 0 : rows.single['seq'] as int;
  }

  @override
  Future<int> headSeq(String conversationId) =>
      _database.transaction((tx) => headSeqInTransaction(tx, conversationId));

  @override
  Future<Result<StoredMessage>> read({
    required String conversationId,
    required String messageId,
  }) async {
    final rows = await _database.query(
      '''
SELECT * FROM messages WHERE conversation_id = ? AND message_id = ?
''',
      [conversationId, messageId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'message not found');
    return _read(rows.single);
  }

  @override
  Future<Result<RecallResult>> recall({
    required String conversationId,
    required String messageId,
    required String senderId,
    int? expectedRefRevision,
  }) => _database.transaction((tx) async {
    final rows = await tx.query(
      '''
SELECT * FROM messages
WHERE conversation_id = ? AND message_id = ?
''',
      [conversationId, messageId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'message not found');
    final row = rows.single;
    if (row['sender_id'] != senderId) {
      return err(FailureCode.forbidden, 'only the sender can recall');
    }
    if (row['recalled_at'] != null) {
      return err(FailureCode.invalidArgument, 'already recalled');
    }
    final sentAt = DateTime.parse(row['sent_at'] as String).toUtc();
    if (clock.now().toUtc().difference(sentAt) > const Duration(hours: 24)) {
      return err(FailureCode.forbidden, 'recall window expired');
    }
    if (expectedRefRevision != null) {
      final refs = _references;
      if (refs != null) {
        final guard = await refs.assertRefRevisionInTransaction(
          tx,
          sourceKind: ContentRefKind.message,
          sourceId: messageId,
          slot: ContentReferenceService.messageAttachmentSlot,
          expectedRevision: expectedRefRevision,
        );
        if (guard.isErr) {
          return err<RecallResult>(
            FailureCode.conflict,
            guard.failureOrNull!.message,
          );
        }
      }
    }
    // P1-03：撤回原地更新正文并保留 seq，会话修订号单调前进，然后返回新的
    // 占位行；另一端靠修订号增量合并，撤回保持终态。
    final revision = await _nextRevisionInTx(tx, conversationId);
    final sealed = _cipher.encrypt(
      jsonEncode({'recalled': true}),
      aad: 'messages:body:$messageId',
    );
    await tx.execute(
      '''
UPDATE messages SET body = ?, recalled_at = ?, revision = ?
WHERE conversation_id = ? AND message_id = ?
''',
      [
        sealed,
        clock.now().toUtc().toIso8601String(),
        revision,
        conversationId,
        messageId,
      ],
    );
    final recalled = _read({...row, 'body': sealed, 'revision': revision});
    if (recalled.isErr) return Err<RecallResult>(recalled.failureOrNull!);
    // R3 M1: the recall revision, its index removal and its revision event are
    // registered in the same transaction as the tombstone.
    if (followUps case final MessageRevisionFollowUps<Tx> revisions) {
      await revisions.enqueueRevisionInTransaction(
        tx,
        recalled.value,
        operation: MessageOperation.recall,
      );
    }
    final refs = _references;
    if (refs != null) {
      await refs.reindexMessageInTransaction(
        tx,
        messageId: messageId,
        conversationId: conversationId,
        seq: row['seq'] as int,
        senderId: senderId,
        kindWire: row['kind'] as String,
        body: recalled.value.body,
        revision: revision,
        sentAt: sentAt,
        recalled: true,
      );
    }
    return Ok(RecallResult(recalled.value));
  });

  @override
  Future<Result<EditResult>> edit({
    required String conversationId,
    required String messageId,
    required String senderId,
    required Map<String, Object?> body,
  }) => _database.transaction((tx) async {
    final rows = await tx.query(
      'SELECT * FROM messages WHERE conversation_id = ? AND message_id = ?',
      [conversationId, messageId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'message not found');
    final row = rows.single;
    if (row['sender_id'] != senderId) {
      return err(FailureCode.forbidden, 'only the sender can edit');
    }
    if (row['recalled_at'] != null) {
      return err(
        FailureCode.invalidArgument,
        'recalled message cannot be edited',
      );
    }
    final String encoded;
    try {
      encoded = jsonEncode(body);
    } on JsonUnsupportedObjectError {
      return err<EditResult>(
        FailureCode.invalidArgument,
        'Body must be a JSON object',
      );
    }
    final previous = _read(row);
    if (previous.isErr) return Err<EditResult>(previous.failureOrNull!);
    final editId = _newId();
    final editedAt = clock.now().toUtc();
    await tx.execute(
      '''
INSERT INTO message_edits(edit_id, message_id, conversation_id, editor_id, body, edited_at)
VALUES (?, ?, ?, ?, ?, ?)
''',
      [
        editId,
        messageId,
        conversationId,
        senderId,
        _cipher.encrypt(
          jsonEncode(previous.value.body),
          aad: 'message_edits:body:$editId',
        ),
        editedAt.toIso8601String(),
      ],
    );
    final revision = await _nextRevisionInTx(tx, conversationId);
    await tx.execute(
      'UPDATE messages SET body = ?, revision = ? '
      'WHERE conversation_id = ? AND message_id = ?',
      [
        _cipher.encrypt(encoded, aad: 'messages:body:$messageId'),
        revision,
        conversationId,
        messageId,
      ],
    );
    final updatedBody = Map<String, Object?>.unmodifiable(
      jsonDecode(encoded) as Map<String, dynamic>,
    );
    final updated = StoredMessage(
      conversationId: previous.value.conversationId,
      seq: previous.value.seq,
      messageId: previous.value.messageId,
      senderId: previous.value.senderId,
      clientMsgId: previous.value.clientMsgId,
      kind: previous.value.kind,
      body: updatedBody,
      sentAt: previous.value.sentAt,
      revision: revision,
    );
    // R3 M1: reindex and revision event are registered with the edit itself.
    if (followUps case final MessageRevisionFollowUps<Tx> revisions) {
      await revisions.enqueueRevisionInTransaction(
        tx,
        updated,
        operation: MessageOperation.edit,
      );
    }
    final refs = _references;
    if (refs != null) {
      await refs.reindexMessageInTransaction(
        tx,
        messageId: messageId,
        conversationId: conversationId,
        seq: previous.value.seq,
        senderId: senderId,
        kindWire: previous.value.kind.wire,
        body: updatedBody,
        revision: revision,
        sentAt: previous.value.sentAt,
      );
    }
    return Ok(EditResult(updated, editId));
  });

  /// 分配会话内单调修订号（P1-03）。写入与消息修订在同一事务内，提交前不可见。
  Future<int> _nextRevisionInTx(Tx tx, String conversationId) async {
    await tx.execute(
      'INSERT OR IGNORE INTO conversation_revisions(conversation_id, revision) '
      'VALUES (?, 0)',
      [conversationId],
    );
    await tx.execute(
      'UPDATE conversation_revisions SET revision = revision + 1 '
      'WHERE conversation_id = ?',
      [conversationId],
    );
    final rows = await tx.query(
      'SELECT revision FROM conversation_revisions WHERE conversation_id = ?',
      [conversationId],
    );
    return rows.single['revision']! as int;
  }

  @override
  Future<Result<RevisionPage>> changesSince({
    required String conversationId,
    required int afterRevision,
    int limit = 200,
    int minSeq = 1,
  }) async {
    if (afterRevision < 0 ||
        limit <= 0 ||
        limit > 1000 ||
        minSeq < 1) {
      return err(FailureCode.invalidArgument, 'Invalid revision or page limit');
    }
    // 历史下界过滤在 LIMIT 之前：下界之外的修订不能占满 1000 条配额，否则
    // 可见修订会被无限饿死（客户端游标停在旧值，每次重拉同一批不可见行）。
    final rows = await _database.query(
      '''
SELECT * FROM messages
WHERE conversation_id = ? AND revision > ? AND seq >= ?
ORDER BY revision, seq LIMIT ?
''',
      [conversationId, afterRevision, minSeq, limit + 1],
    );
    final messages = <StoredMessage>[];
    for (final row in rows.take(limit)) {
      final result = _read(row);
      if (result.isErr) return Err(result.failureOrNull!);
      messages.add(result.value);
    }
    return Ok(RevisionPage(messages, hasMore: rows.length > limit));
  }

  @override
  Future<int> revision(String conversationId) async {
    final rows = await _database.query(
      'SELECT revision FROM conversation_revisions WHERE conversation_id = ?',
      [conversationId],
    );
    return rows.isEmpty ? 0 : rows.single['revision']! as int;
  }

  @override
  Future<Result<List<EditVersion>>> editHistory({
    required String conversationId,
    required String messageId,
  }) async {
    final rows = await _database.query(
      '''
SELECT edit_id, message_id, editor_id, body, edited_at FROM message_edits
WHERE conversation_id = ? AND message_id = ?
ORDER BY rowid
''',
      [conversationId, messageId],
    );
    final versions = <EditVersion>[];
    for (final row in rows) {
      final editId = row['edit_id'] as String;
      final decoded = _cipher.decrypt(
        row['body'] as String,
        aad: 'message_edits:body:$editId',
      );
      if (decoded.isErr) {
        return err(FailureCode.internal, 'Stored edit body cannot be decoded');
      }
      try {
        final body = jsonDecode(decoded.value);
        if (body is! Map<String, dynamic>) {
          return err(FailureCode.internal, 'Stored edit body is not an object');
        }
        versions.add(
          EditVersion(
            editId: editId,
            messageId: row['message_id'] as String,
            editorId: row['editor_id'] as String,
            body: Map<String, Object?>.unmodifiable(body),
            editedAt: DateTime.parse(row['edited_at'] as String).toUtc(),
          ),
        );
      } on FormatException {
        return err(FailureCode.internal, 'Stored edit encoding is invalid');
      }
    }
    return Ok(List<EditVersion>.unmodifiable(versions));
  }
}
