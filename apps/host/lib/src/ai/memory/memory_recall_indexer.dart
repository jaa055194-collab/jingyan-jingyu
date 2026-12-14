import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'memory_collection_gate.dart';
import 'memory_embedding_store.dart';
import 'memory_recall_service.dart' show LocalEmbedder;

/// Builds and maintains the derived embedding rows for retrieval.
///
/// Writes only vectors, never memory content. The database triggers on the
/// encrypted tables purge a vector as soon as its source is recalled, edited,
/// marked T2 or leaves the active state, so a stale vector can never be served;
/// [maintain] only re-fills missing or outdated rows.
final class MemoryRecallIndexer {
  MemoryRecallIndexer({
    required Database database,
    required ColumnCipher cipher,
    required MemoryEmbeddingStore embeddings,
    required LocalEmbedder embedder,
  }) : _database = database,
       _cipher = cipher,
       _embeddings = embeddings,
       _embedder = embedder;

  final Database _database;
  final ColumnCipher _cipher;
  final MemoryEmbeddingStore _embeddings;
  final LocalEmbedder _embedder;

  /// 636: tombstoned sources are never (re)indexed, even if the backup that is
  /// being restored still contains their source rows.
  late final DeleteWatermarkStore _watermarks = DeleteWatermarkStore(
    database: _database,
  );

  Future<Result<bool>> indexMemory({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
    required String memoryId,
  }) async {
    if (await _watermarks.isTombstoned(
      ownerId: owner,
      kind: DeleteWatermarkKind.memory,
      itemId: memoryId,
    )) {
      await _embeddings.deleteSource(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.memory,
        sourceId: memoryId,
      );
      return const Ok(false);
    }
    final rows = await _database.query(
      'SELECT status, tier, evidence, encrypted_body FROM encrypted_memory '
      'WHERE id=? AND owning_operator_id=? AND ai_profile_id=? AND scope_key=?',
      [memoryId, owner, aiProfileId, scopeKey],
    );
    if (rows.length != 1) return const Ok(false);
    final row = rows.single;
    final status = row['status']! as String;
    final tier = row['tier']! as String;
    if (status != 'active' ||
        (tier != 't0' && tier != 't1') ||
        row['evidence'] == 'modelClaim') {
      await _embeddings.deleteSource(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.memory,
        sourceId: memoryId,
      );
      return const Ok(false);
    }
    final plain = _cipher.decrypt(
      row['encrypted_body']! as String,
      aad: jsonEncode([owner, aiProfileId, scopeKey, memoryId]),
    );
    if (plain.isErr) return const Ok(false);
    final text = plain.value;
    if (memoryCollectionOptedOut(text)) {
      await _embeddings.deleteSource(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.memory,
        sourceId: memoryId,
      );
      return const Ok(false);
    }
    final vector = await _embedder(text);
    if (vector == null || vector.isEmpty) return const Ok(false);
    final written = await _embeddings.upsert(
      owner: owner,
      aiProfileId: aiProfileId,
      scopeKey: scopeKey,
      sourceKind: RecallSourceKind.memory,
      sourceId: memoryId,
      vector: vector,
      sourceRevision: '$status:$tier',
      contentHash: _hash(text),
    );
    return written.isOk ? const Ok(true) : Err(written.failureOrNull!);
  }

  Future<Result<bool>> indexMessage({
    required String owner,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
    required String scopeKey,
    required String messageId,
  }) async {
    if (await _watermarks.isTombstoned(
      ownerId: owner,
      kind: DeleteWatermarkKind.message,
      itemId: messageId,
    )) {
      await _embeddings.deleteSource(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.message,
        sourceId: messageId,
      );
      return const Ok(false);
    }
    final rows = await _database.query(
      '''
SELECT m.body, m.sent_at,
       (SELECT COUNT(*) FROM message_edits e WHERE e.message_id=m.message_id) AS edits
FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE m.message_id=? AND m.conversation_id=? AND m.sender_id=?
 AND m.kind='text' AND m.recalled_at IS NULL
 AND s.owner_account_id=? AND s.ai_profile_id=? AND s.ai_account_id=?
 AND s.conversation_id=? AND s.grant_revision=?
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)''',
      [
        messageId,
        conversationId,
        owner,
        owner,
        aiProfileId,
        aiAccountId,
        conversationId,
        grantRevision,
      ],
    );
    if (rows.length != 1) return const Ok(false);
    final row = rows.single;
    final plain = _cipher.decrypt(
      row['body']! as String,
      aad: 'messages:body:$messageId',
    );
    if (plain.isErr) return const Ok(false);
    String? text;
    try {
      final decoded = jsonDecode(plain.value);
      if (decoded is Map<String, dynamic> &&
          decoded.length == 1 &&
          decoded['text'] is String) {
        text = decoded['text'] as String;
      }
    } on FormatException {
      text = null;
    }
    if (text == null || memoryCollectionOptedOut(text)) {
      await _embeddings.deleteSource(
        owner: owner,
        aiProfileId: aiProfileId,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.message,
        sourceId: messageId,
      );
      return const Ok(false);
    }
    final vector = await _embedder(text);
    if (vector == null || vector.isEmpty) return const Ok(false);
    final written = await _embeddings.upsert(
      owner: owner,
      aiProfileId: aiProfileId,
      scopeKey: scopeKey,
      sourceKind: RecallSourceKind.message,
      sourceId: messageId,
      vector: vector,
      sourceRevision: (row['edits']! as int) > 0 ? 'edited' : 'none',
      contentHash: _hash(text),
    );
    return written.isOk ? const Ok(true) : Err(written.failureOrNull!);
  }

  /// Re-fills up to [maxJobs] active memories that have no vector for the
  /// current model. Bounded so maintenance never competes with a reply.
  Future<int> maintain({int maxJobs = 8}) async {
    if (maxJobs < 1 || maxJobs > 64) {
      throw ArgumentError.value(maxJobs, 'maxJobs', 'must be 1..64');
    }
    final rows = await _database.query(
      '''
SELECT m.id, m.owning_operator_id, m.ai_profile_id, m.scope_key
FROM encrypted_memory m
LEFT JOIN memory_embeddings e
  ON e.owner_id=m.owning_operator_id AND e.ai_profile_id=m.ai_profile_id
 AND e.scope_key=m.scope_key AND e.source_kind='memory'
 AND e.source_id=m.id AND e.embedding_model_key=?
WHERE m.status='active' AND m.tier IN ('t0','t1')
 AND m.evidence <> 'modelClaim' AND e.source_id IS NULL
ORDER BY m.created_at DESC, m.id LIMIT ?''',
      [_embeddings.modelKey, maxJobs],
    );
    var indexed = 0;
    for (final row in rows) {
      final result = await indexMemory(
        owner: row['owning_operator_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        scopeKey: row['scope_key']! as String,
        memoryId: row['id']! as String,
      );
      if (result.isOk && result.value) indexed++;
    }
    return indexed;
  }

  /// Re-fills up to [maxJobs] recent canonical owner messages that have no
  /// vector for the current model. Bounded and read-only on privacy: it only
  /// writes vectors and skips recalled/edited/T2/opted-out sources.
  Future<int> maintainMessages({int maxJobs = 8}) async {
    if (maxJobs < 1 || maxJobs > 64) {
      throw ArgumentError.value(maxJobs, 'maxJobs', 'must be 1..64');
    }
    final rows = await _database.query(
      '''
SELECT m.message_id, s.owner_account_id, s.ai_profile_id, s.ai_account_id,
       s.conversation_id, s.grant_revision
FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
LEFT JOIN memory_embeddings e
  ON e.owner_id=s.owner_account_id AND e.ai_profile_id=s.ai_profile_id
 AND e.scope_key='private:' || s.ai_profile_id || ':' || s.owner_account_id
 AND e.source_kind='message' AND e.source_id=m.message_id
 AND e.embedding_model_key=?
WHERE m.kind='text' AND m.recalled_at IS NULL
 AND e.source_id IS NULL
 AND NOT EXISTS(SELECT 1 FROM message_edits ed WHERE ed.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)
ORDER BY m.sent_at DESC, m.message_id LIMIT ?''',
      [_embeddings.modelKey, maxJobs],
    );
    var indexed = 0;
    for (final row in rows) {
      final owner = row['owner_account_id']! as String;
      final aiProfileId = row['ai_profile_id']! as String;
      final result = await indexMessage(
        owner: owner,
        aiProfileId: aiProfileId,
        aiAccountId: row['ai_account_id']! as String,
        conversationId: row['conversation_id']! as String,
        grantRevision: row['grant_revision']! as int,
        scopeKey: 'private:$aiProfileId:$owner',
        messageId: row['message_id']! as String,
      );
      if (result.isOk && result.value) indexed++;
    }
    return indexed;
  }

  /// One bounded maintenance tick: memories first, then recent messages.
  Future<int> maintainAll({int maxJobs = 8}) async =>
      await maintain(maxJobs: maxJobs) + await maintainMessages(maxJobs: maxJobs);

  Future<void> purgeScope({
    required String owner,
    required String aiProfileId,
    required String scopeKey,
  }) => _embeddings.deleteScope(
    owner: owner,
    aiProfileId: aiProfileId,
    scopeKey: scopeKey,
  );

  static String _hash(String text) => sha256.convert(utf8.encode(text)).toString();
}
