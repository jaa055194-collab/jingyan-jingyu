import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'memory_recall_types.dart';

/// Writes one metadata-only retrieval row and lets the caller mark the row as
/// actually published. Never stores a body or a query.
final class MemoryRecallLog {
  MemoryRecallLog({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  static String bucket(int latencyMs) {
    if (latencyMs < 50) return 'lt50';
    if (latencyMs < 100) return 'lt100';
    if (latencyMs < 200) return 'lt200';
    if (latencyMs < 300) return 'lt300';
    if (latencyMs < 500) return 'lt500';
    return 'gte500';
  }

  /// Best effort: logging must never fail the reply path.
  Future<String?> write({
    required RecallRequest request,
    required RecallOutcome outcome,
    required String embeddingModelKey,
    String? rerankerModelKey,
    String usage = 'candidate',
  }) async {
    final id = _newId();
    final now = _clock.now().toUtc().toIso8601String();
    try {
      await _database.execute(
        '''
INSERT INTO memory_recall_log
(id, at, owner_id, ai_profile_id, conversation_id, scope_key, purpose,
 request_id, status, channels, candidate_count, fused_count, selected_count,
 omitted_count, usage, embedding_model_key, reranker_model_key, latency_ms,
 latency_bucket, created_at)
VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
        [
          id,
          now,
          request.ownerAccountId,
          request.aiProfileId,
          request.conversationId,
          request.scopeKey,
          request.purpose.name,
          request.requestId,
          outcome.status.name,
          jsonEncode(outcome.channelCounts),
          outcome.channelCounts.values.fold<int>(0, (sum, value) => sum + value),
          outcome.items.length + outcome.omitted.length,
          outcome.items.length,
          outcome.omitted.length,
          usage,
          embeddingModelKey,
          rerankerModelKey,
          outcome.latencyMs,
          bucket(outcome.latencyMs),
          now,
        ],
      );
      return id;
    } catch (_) {
      return null;
    }
  }

  /// Only a reply that was actually handed off and published may count as use.
  /// Returns false when the row does not exist.
  Future<bool> markPublished(String logId, {String? replyMessageId}) async {
    if (logId.isEmpty) return false;
    final now = _clock.now().toUtc().toIso8601String();
    try {
      final updated = await _database.execute(
        'UPDATE memory_recall_log SET usage=?, last_used_at=? WHERE id=?',
        ['published', now, logId],
      );
      // `replyMessageId` is not stored: the log keeps no link to message text,
      // and the caller already owns that identifier.
      return updated == 1;
    } catch (_) {
      return false;
    }
  }

  String _newId() {
    final now = _clock.now().toUtc().microsecondsSinceEpoch.toRadixString(16);
    final sequence = _counter++ & 0xffffff;
    return 'rcl-$now-${sequence.toRadixString(16).padLeft(6, '0')}';
  }

  int _counter = 0;
}
