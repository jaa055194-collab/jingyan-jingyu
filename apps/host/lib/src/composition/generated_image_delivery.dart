import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../messages/attachments.dart';
import '../messages/messages_module.dart';
import '../messages/sqlite_message_store.dart';
import '../models/image_generation_friend_grants.dart';
import '../social/owner_ai_direct_consent.dart';
import '../social/private_conversations.dart';
import '../storage/database.dart';

typedef _OwnerImageDelivery = ({
  ImageGenerationDeliveryAuthorization authorization,
  String conversationId,
});

/// Cross-domain composition for AC-12 generated-image delivery.
///
/// The owner attachment remains the original. Delivery copies those bounded
/// bytes into the AI sender's conversation library, then appends through the
/// ordinary message module so sync, blind indexing, and accepted observers see
/// a normal canonical image message. Every write path rechecks the owner grant,
/// exact direct conversation, friendship/block policy, and AI-sender attachment
/// in the final append transaction.
final class GeneratedImageDeliveryService {
  GeneratedImageDeliveryService({
    required Database database,
    required AttachmentService attachments,
    required PrivateConversations direct,
    required MessagesModule messages,
    required Clock clock,
  }) : _db = database,
       _attachments = attachments,
       _direct = direct,
       _messages = messages,
       _clock = clock;

  final Database _db;
  final AttachmentService _attachments;
  final PrivateConversations _direct;
  final MessagesModule _messages;
  final Clock _clock;

  static Future<Result<void>> _authorizeDirectConversation(
    Tx tx, {
    required PrivateConversations direct,
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String friendAccountId,
    required String conversationId,
  }) async {
    final peer = await direct.peerInTransaction(
      tx,
      accountId: aiAccountId,
      conversationId: conversationId,
    );
    if (peer == null || peer != friendAccountId) {
      return err(FailureCode.forbidden, 'Direct conversation unavailable');
    }
    if (!await direct.canPostInTransaction(tx, aiAccountId, conversationId)) {
      return err(FailureCode.forbidden, 'Direct conversation unavailable');
    }
    if (friendAccountId == ownerId) {
      final consent = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: ownerId,
        conversationId: conversationId,
      );
      if (consent == null ||
          consent.aiProfileId != aiProfileId ||
          consent.aiAccountId != aiAccountId) {
        return err(FailureCode.forbidden, 'Owner AI consent unavailable');
      }
    }
    return const Ok(null);
  }

  static final _conversationRandom = Random.secure();

  static String _newConversationId() => base64Url
      .encode(List.generate(18, (_) => _conversationRandom.nextInt(256)))
      .replaceAll('=', '');

  /// Exact AI↔friend direct-pair resolver called inside the grant transaction.
  /// It never substitutes the owner as a member and never opens a group/moment.
  static Future<Result<Map<String, Object?>>>
  resolveFriendConversationInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String friendAccountId,
    required Clock clock,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(aiAccountId, kind: 'account');
      validateId(friendAccountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid conversation identity');
    }
    if (aiAccountId == friendAccountId || friendAccountId == ownerAccountId) {
      return err(FailureCode.invalidArgument, 'Invalid conversation identity');
    }
    final pair = aiAccountId.compareTo(friendAccountId) < 0
        ? [aiAccountId, friendAccountId]
        : [friendAccountId, aiAccountId];
    final now = clock.now().toUtc().millisecondsSinceEpoch;
    await tx.execute(
      '''INSERT INTO direct_conversations(id,account_low,account_high,created_at)
VALUES(?,?,?,?) ON CONFLICT(account_low,account_high) DO NOTHING''',
      [_newConversationId(), ...pair, now],
    );
    final rows = await tx.query(
      'SELECT * FROM direct_conversations WHERE account_low=? AND account_high=?',
      pair,
    );
    if (rows.length != 1) {
      return err(FailureCode.notFound, 'Direct conversation not found');
    }
    final row = rows.single;
    return Ok({
      'conversationId': row['id'],
      'kind': 'direct',
      'accountLow': row['account_low'],
      'accountHigh': row['account_high'],
      'createdAt': DateTime.fromMillisecondsSinceEpoch(
        row['created_at']! as int,
        isUtc: true,
      ).toIso8601String(),
    });
  }

  /// Guard installed on the production [SqliteMessageStore]. It deliberately
  /// lives in composition so M03 remains independent of M04/M05.
  static GeneratedImageAppendGuard guard({
    required Database database,
    required PrivateConversations direct,
    required AttachmentService attachments,
    required Clock clock,
  }) =>
      (
        Tx tx, {
        required String generationId,
        required String senderId,
        required String conversationId,
        required String attachmentId,
      }) async {
        final peer = await direct.peerInTransaction(
          tx,
          accountId: senderId,
          conversationId: conversationId,
        );
        if (peer == null) {
          return err(FailureCode.forbidden, 'Direct conversation unavailable');
        }
        if (!await direct.canPostInTransaction(tx, senderId, conversationId)) {
          return err(FailureCode.forbidden, 'Direct conversation unavailable');
        }
        final grant =
            await ImageGenerationFriendGrantService.authorizeGeneratedMessageInTransaction(
              tx,
              generationId: generationId,
              senderId: senderId,
              friendAccountId: peer,
            );
        if (grant.isErr) return Err(grant.failureOrNull!);
        final auth = grant.value;
        final directAccess = await _authorizeDirectConversation(
          tx,
          direct: direct,
          ownerId: auth.ownerId,
          aiProfileId: auth.aiProfileId,
          aiAccountId: auth.aiAccountId,
          friendAccountId: peer,
          conversationId: conversationId,
        );
        if (directAccess.isErr) return Err(directAccess.failureOrNull!);
        return attachments.assertSendableInTransaction(
          tx,
          ownerAccountId: senderId,
          attachmentId: attachmentId,
          conversationId: conversationId,
        );
      };

  /// Sends one completed generation to one granted friend's exact direct chat.
  Future<Result<Map<String, Object?>>> deliver({
    required String ownerId,
    required String aiProfileId,
    required String generationId,
    required String friendAccountId,
    required String conversationId,
    required String clientMsgId,
  }) async {
    final AiId ai;
    try {
      validateId(ownerId, kind: 'owner');
      ai = AiId.parse(aiProfileId);
      validateId(generationId, kind: 'generation');
      validateId(friendAccountId, kind: 'account');
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid generated delivery');
    }
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      return err(FailureCode.invalidArgument, 'Invalid generated delivery');
    }

    final prepared = await _db.transaction((tx) async {
      final authorization =
          await ImageGenerationFriendGrantService.authorizeDeliveryInTransaction(
            tx,
            ownerId: ownerId,
            aiProfileId: ai,
            generationId: generationId,
            friendAccountId: friendAccountId,
          );
      if (authorization.isErr) {
        return Err<ImageGenerationDeliveryAuthorization>(
          authorization.failureOrNull!,
        );
      }
      final auth = authorization.value;
      final directAccess = await _authorizeDirectConversation(
        tx,
        direct: _direct,
        ownerId: ownerId,
        aiProfileId: ai.value,
        aiAccountId: auth.aiAccountId,
        friendAccountId: friendAccountId,
        conversationId: conversationId,
      );
      if (directAccess.isErr) {
        return Err<ImageGenerationDeliveryAuthorization>(
          directAccess.failureOrNull!,
        );
      }
      return Ok(auth);
    });
    if (prepared.isErr) return Err(prepared.failureOrNull!);
    final auth = prepared.value;

    final copied = await _attachments.copyImageToConversation(
      ownerAccountId: ownerId,
      sourceAttachmentId: auth.sourceAttachmentId,
      recipientAccountId: auth.aiAccountId,
      conversationId: conversationId,
    );
    if (copied.isErr) return Err(copied.failureOrNull!);
    final copyId = copied.value['id'];
    if (copyId is! String) {
      return err(FailureCode.internal, 'Generated image copy unavailable');
    }

    final sent = await _messages.appendGeneratedImage(
      conversationId: conversationId,
      senderId: auth.aiAccountId,
      clientMsgId: clientMsgId,
      generationId: generationId,
      attachmentId: copyId,
    );
    var keepCopy = sent.isOk && sent.value['duplicate'] == false;
    if (sent.isOk && sent.value['duplicate'] == true) {
      final message = sent.value['message'];
      final body = message is Map ? message['body'] : null;
      keepCopy = body is Map && body['attachmentId'] == copyId;
    }
    if (!keepCopy) {
      try {
        await _attachments.deleteAttachment(
          ownerAccountId: auth.aiAccountId,
          attachmentId: copyId,
        );
      } catch (_) {
        // The canonical append failed or reused another attachment; orphan
        // cleanup is best effort and never changes the send result.
      }
    }
    return sent;
  }

  /// 生产者向主人本人私聊投递。无需好友授权，但同一预检事务必须找到唯一的
  /// AI↔owner 直聊、enabled 授权行，并重新解析当前 consent；最终 append 仍会
  /// 通过既有 generatedImageGuard 再校验一次，撤销竞态不会留下可见消息。
  Future<Result<Map<String, Object?>>> deliverToOwner({
    required String ownerId,
    required String aiProfileId,
    required String generationId,
    required String clientMsgId,
  }) async {
    final AiId ai;
    try {
      validateId(ownerId, kind: 'owner');
      ai = AiId.parse(aiProfileId);
      validateId(generationId, kind: 'generation');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid generated delivery');
    }
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      return err(FailureCode.invalidArgument, 'Invalid generated delivery');
    }

    final prepared = await _db.transaction((tx) async {
      final authorized =
          await ImageGenerationFriendGrantService.authorizeDeliveryInTransaction(
            tx,
            ownerId: ownerId,
            aiProfileId: ai,
            generationId: generationId,
            friendAccountId: ownerId,
          );
      if (authorized.isErr) {
        return Err<_OwnerImageDelivery>(authorized.failureOrNull!);
      }
      final auth = authorized.value;
      final grants = await tx.query(
        '''SELECT conversation_id FROM owner_ai_direct_grants
WHERE owner_account_id=? AND ai_profile_id=? AND ai_account_id=? AND enabled=1''',
        [ownerId, ai.value, auth.aiAccountId],
      );
      if (grants.length != 1) {
        return err<_OwnerImageDelivery>(
          FailureCode.forbidden,
          'Owner AI consent unavailable',
        );
      }
      final conversationId = grants.single['conversation_id']! as String;
      final directAccess = await _authorizeDirectConversation(
        tx,
        direct: _direct,
        ownerId: ownerId,
        aiProfileId: ai.value,
        aiAccountId: auth.aiAccountId,
        friendAccountId: ownerId,
        conversationId: conversationId,
      );
      if (directAccess.isErr) {
        return Err<_OwnerImageDelivery>(directAccess.failureOrNull!);
      }
      return Ok((authorization: auth, conversationId: conversationId));
    });
    if (prepared.isErr) return Err(prepared.failureOrNull!);
    final auth = prepared.value.authorization;
    final conversationId = prepared.value.conversationId;

    final copied = await _attachments.copyImageToConversation(
      ownerAccountId: ownerId,
      sourceAttachmentId: auth.sourceAttachmentId,
      recipientAccountId: auth.aiAccountId,
      conversationId: conversationId,
    );
    if (copied.isErr) return Err(copied.failureOrNull!);
    final copyId = copied.value['id'];
    if (copyId is! String) {
      return err(FailureCode.internal, 'Generated image copy unavailable');
    }

    final sent = await _messages.appendGeneratedImage(
      conversationId: conversationId,
      senderId: auth.aiAccountId,
      clientMsgId: clientMsgId,
      generationId: generationId,
      attachmentId: copyId,
    );
    var keepCopy = sent.isOk && sent.value['duplicate'] == false;
    if (sent.isOk && sent.value['duplicate'] == true) {
      final message = sent.value['message'];
      final body = message is Map ? message['body'] : null;
      keepCopy = body is Map && body['attachmentId'] == copyId;
    }
    if (!keepCopy) {
      try {
        await _attachments.deleteAttachment(
          ownerAccountId: auth.aiAccountId,
          attachmentId: copyId,
        );
      } catch (_) {
        // 与好友投递一致：append 失败或复用旧副本时，清理不覆盖原结果。
      }
    }
    if (sent.isErr) return Err(sent.failureOrNull!);
    return Ok({'conversationId': conversationId, ...sent.value});
  }

  /// Exposed clock for the host composer's optional audit timestamp without
  /// duplicating a second clock source.
  DateTime now() => _clock.now().toUtc();
}
