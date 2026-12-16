import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import '../storage/image_vision_ports.dart';
import '../storage/message_append_port.dart';

/// Trusted incoming append adapter. Tagged conversations are reauthorized in
/// the same transaction that commits the message and its source consent stamp.
/// Untagged conversations retain the ordinary message-store behavior; their
/// membership authorization remains at the existing service boundary.
class OwnerAiDirectIncoming {
  OwnerAiDirectIncoming({
    required Database database,
    required MessageTxAppender messages,
    ImageSourceStamper? imageStamper,
  }) : _database = database,
       _messages = messages,
       _imageStamper = imageStamper;

  final Database _database;
  final MessageTxAppender _messages;
  final ImageSourceStamper? _imageStamper;

  Future<Result<AppendResult>> append({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  }) => _database.transaction((tx) async {
    final tag = await OwnerAiDirectConsent.tagInTx(tx, conversationId);
    OwnerAiDirectGrant? grant;
    if (tag != null) {
      // Both kinds share message keys. Recheck ambiguity in this final write Tx,
      // even if the earlier membership precheck saw only the direct chat.
      final collision = await tx.query(
        'SELECT 1 FROM social_conversations WHERE id=?',
        [conversationId],
      );
      if (collision.isNotEmpty) {
        return err(FailureCode.notFound, 'Conversation not available');
      }
      grant = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: tag['owner_account_id'] as String,
        conversationId: conversationId,
      );
      if (grant == null ||
          (senderId != grant.ownerAccountId && senderId != grant.aiAccountId)) {
        return err(FailureCode.notFound, 'Conversation not available');
      }
    }

    // Never call append() here: it would open a nested Database transaction.
    final result = await _messages.appendInTransaction(
      tx,
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: kind,
      body: body,
      // Ordinary HTTP sends are the human origin; the follow-up jobs are
      // registered inside this consent-checked transaction (R3 M1).
      origin: MessageOrigin.human,
    );
    if (result.isErr || result.value.duplicate || grant == null) return result;

    // Derive every stamp field from canonical accepted message/grant, not from
    // untrusted metadata. Retries never insert or repair a missing old stamp.
    final message = result.value.message;
    final text = message.body['text'];
    if (message.senderId == grant.ownerAccountId &&
        message.kind == MessageKind.text &&
        message.body.length == 1 &&
        text is String &&
        text.trim().isNotEmpty) {
      await tx.execute(
        '''INSERT INTO owner_ai_direct_sources
(source_message_id,owner_account_id,ai_profile_id,ai_account_id,conversation_id,grant_revision)
VALUES(?,?,?,?,?,?)''',
        [
          message.messageId,
          grant.ownerAccountId,
          grant.aiProfileId,
          grant.aiAccountId,
          message.conversationId,
          grant.revision,
        ],
      );
    }
    // 图片理解使用完全独立的接受戳，与文本来源戳互不推定；接受路径不为
    // 未授权的图片写任何派生，且盖章失败绝不回滚消息本身。
    final stamper = _imageStamper;
    if (stamper != null &&
        message.senderId == grant.ownerAccountId &&
        message.kind == MessageKind.image) {
      try {
        await stamper(
          tx: tx,
          sourceMessageId: message.messageId,
          ownerAccountId: grant.ownerAccountId,
          aiProfileId: grant.aiProfileId,
          aiAccountId: grant.aiAccountId,
          conversationId: message.conversationId,
          grantRevision: grant.revision,
          body: message.body,
        );
      } catch (_) {
        // 无戳=无视觉资格；消息仍是正常聊天消息。
      }
    }
    return result;
  });
}
