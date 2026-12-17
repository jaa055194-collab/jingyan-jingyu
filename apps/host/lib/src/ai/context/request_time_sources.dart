/// Narrow storage readers feeding [RequestTimeInputs]. Every reader fails open
/// to `null` (unknown): a missing/legacy row or a read error must never be
/// turned into a guessed offset, timestamp or default value.
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// Reads the owner/AI pair's explicitly configured civil-day offset from
/// `usage_budget` (the existing explicit timezone setting, FR-44). Returns
/// null when the row is missing, the value is out of the real UTC range, or the
/// read fails — the host time zone is never used as a fallback.
Future<int?> readExplicitUtcOffset(
  Database database, {
  required String ownerId,
  required AiId ai,
}) async {
  try {
    final rows = await database.query(
      'SELECT offset_minutes FROM usage_budget WHERE owner_id=? AND ai_id=?',
      [ownerId, ai.value],
    );
    if (rows.length != 1) return null;
    final value = rows.single['offset_minutes'];
    if (value is! int || value < -720 || value > 840) return null;
    return value;
  } catch (_) {
    return null;
  }
}

/// Reads the newest message marker of a conversation for "最近消息" evidence.
/// `sentAt` is null when the stored legacy timestamp cannot be parsed.
Future<({int seq, DateTime? sentAt})?> readLatestMessageMarker(
  Database database, {
  required String conversationId,
}) async {
  try {
    final rows = await database.query(
      'SELECT seq, sent_at FROM messages WHERE conversation_id=? '
      'ORDER BY seq DESC LIMIT 1',
      [conversationId],
    );
    if (rows.length != 1) return null;
    final seq = rows.single['seq'];
    if (seq is! int) return null;
    final sentAt = rows.single['sent_at'];
    final parsed = sentAt is String ? DateTime.tryParse(sentAt) : null;
    return (seq: seq, sentAt: parsed?.toUtc());
  } catch (_) {
    return null;
  }
}
