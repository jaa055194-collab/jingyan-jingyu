import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

typedef OwnerDirectSource = ({
  String messageId,
  String conversationId,
  String senderId,
  int seq,
});

typedef OwnerDirectBinding = ({String owner, AiId profile});

typedef OwnerSocialLevelLookup =
    Future<String?> Function({
      required AccountId owner,
      required AiId ai,
    });

/// Owns direct-group reply admission. The composition root only adapts a stored
/// message into [OwnerDirectSource]; identity and visibility stay in this service.
final class OwnerDirectAdmission {
  const OwnerDirectAdmission({
    required this.database,
    required this.socialLevel,
  });

  final Database database;
  final OwnerSocialLevelLookup socialLevel;

  Future<OwnerDirectBinding?> resolve(
    OwnerDirectSource incoming,
    String target,
  ) async {
    final rows = await database.query(
      '''
SELECT o.operator_id AS owner,p.id AS profile FROM messages m
JOIN account human ON human.id=m.sender_id AND human.kind='human' AND human.disabled=0
JOIN social_conversations g ON g.id=m.conversation_id
JOIN social_members source ON source.conversation_id=g.id AND source.account_id=human.id AND source.first_visible_seq<=m.seq
JOIN account ai ON ai.id=? AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
JOIN ai_profile p ON p.account_id=ai.id
JOIN social_members member ON member.conversation_id=g.id AND member.account_id=ai.id AND member.first_visible_seq<=m.seq
WHERE m.message_id=? AND m.conversation_id=? AND m.sender_id=? AND m.seq=? AND m.kind='text' AND m.recalled_at IS NULL
AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
AND NOT EXISTS(SELECT 1 FROM direct_conversations d WHERE d.id=g.id)
''',
      [
        target,
        incoming.messageId,
        incoming.conversationId,
        incoming.senderId,
        incoming.seq,
      ],
    );
    if (rows.length != 1) return null;
    final owner = rows.single['owner'] as String,
        profile = AiId.parse(rows.single['profile'] as String);
    final level = await socialLevel(owner: AccountId.parse(owner), ai: profile);
    if (level == null || level == 'L0') return null;
    return (owner: owner, profile: profile);
  }
}
