/// Shared group-media authority lookup (R3/A1).
///
/// Group file and album rows are visible to a current, active member of a
/// group conversation (never a direct conversation) whose join time is not
/// after the row's registration time when `history_visibility='joined'`.
/// Both group media services and the unified reference resolver call this
/// helper so authorization evidence cannot drift between list, read, and
/// reference resolution.
library;

import '../storage/database.dart';

/// Resolved membership evidence for one viewer in one group conversation.
class GroupMediaAccess {
  const GroupMediaAccess({
    required this.ownerId,
    required this.historyVisibility,
    required this.joinedAtMs,
  });

  final String ownerId;
  final String historyVisibility;
  final int joinedAtMs;

  /// `history_visibility='joined'` 时，早于成员加入时刻创建的内容不可见；
  /// 其它可见性返回 null（不设下限）。返回定宽 UTC ISO 字符串供 SQL 字典序比较。
  String? historyFloorIso() {
    if (historyVisibility != 'joined') return null;
    return DateTime.fromMillisecondsSinceEpoch(
      joinedAtMs,
      isUtc: true,
    ).toIso8601String();
  }

  bool hidesIso(String createdAt) {
    if (historyVisibility != 'joined') return false;
    final parsed = DateTime.tryParse(createdAt);
    if (parsed == null) return true;
    return parsed.millisecondsSinceEpoch < joinedAtMs;
  }
}

/// Current membership evidence, or null when the viewer may not read any
/// group-media row in [conversationId].
Future<GroupMediaAccess?> groupMediaAccess(
  Tx tx,
  String actorId,
  String conversationId,
) async {
  final rows = await tx.query(
    '''SELECT m.joined_at, c.owner_account_id, c.history_visibility
      FROM social_conversations c
      JOIN social_members m ON m.conversation_id = c.id
      JOIN account a ON a.id = m.account_id
      WHERE c.id = ? AND a.id = ? AND a.disabled = 0
        AND NOT EXISTS (SELECT 1 FROM direct_conversations d WHERE d.id = c.id)
        AND (a.kind = 'human' OR (a.kind = 'ai' AND EXISTS (
          SELECT 1 FROM ai_operator mapping
          JOIN account operator ON operator.id = mapping.operator_id
          WHERE mapping.ai_id = a.id
            AND operator.kind = 'human' AND operator.disabled = 0
        )))''',
    [conversationId, actorId],
  );
  if (rows.isEmpty) return null;
  final row = rows.single;
  return GroupMediaAccess(
    ownerId: row['owner_account_id'] as String,
    historyVisibility: row['history_visibility'] as String,
    joinedAtMs: row['joined_at'] as int,
  );
}
