import 'dart:convert';
import 'dart:math' as math;

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'memory_collection_gate.dart';
import 'memory_embedding_store.dart';
import 'memory_recall_fusion.dart';
import 'memory_recall_gate.dart';
import 'memory_recall_log.dart';
import 'memory_recall_plan.dart';
import 'memory_recall_ports.dart';
import 'memory_recall_types.dart';

/// Local embedder port. `null` means the model is not available: semantic
/// channels are skipped, lexical channels still work.
typedef LocalEmbedder = Future<List<double>?> Function(String text);

/// Local reranker port: returns blended scores parallel to `texts`, or `null`
/// when the reranker is unavailable. Scores are relative, never probabilities.
typedef LocalReranker =
    Future<List<double>?> Function(String query, List<String> texts);

Future<bool> allowRecallPurpose(Tx tx, RecallRequest request) async => true;

final class DenyRecallPurposeAuthorizer {
  const DenyRecallPurposeAuthorizer();

  Future<bool> call(Tx tx, RecallRequest request) => denyRecallPurpose(tx, request);
}

final class AllowRecallPurposeAuthorizer {
  const AllowRecallPurposeAuthorizer();

  Future<bool> call(Tx tx, RecallRequest request) => allowRecallPurpose(tx, request);
}

/// Host-side hybrid retrieval over owner-private memory and history.
///
/// Channels only ever return ids and metadata. The single entry point fuses
/// them, re-reads every selected source inside one transaction, re-checks scope
/// / recall / edit / T2 / opt-out / valid-time, and only then returns evidence.
/// It is read-only: it never writes memory, never confirms a candidate and
/// never sends anything to a provider. Remote embeddings are out of scope.
final class MemoryRecallService {
  MemoryRecallService({
    required Database database,
    required ColumnCipher cipher,
    required RecallTokenizer tokenizer,
    required RecallTokenHasher tokenHasher,
    required MemoryEmbeddingStore embeddings,
    required LocalEmbedder embedder,
    LocalReranker? reranker,
    LocalReranker? rerankerRawLogits,
    RecallGrantVerifier? grantVerifier,
    RecallPurposeAuthorizer? authorizer,
    MemoryRecallLog? log,
    MemoryRecallPlanner? planner,
    this.rerankerModelKey,
  }) : _database = database,
       _cipher = cipher,
       _tokenizer = tokenizer,
       _tokenHasher = tokenHasher,
       _embeddings = embeddings,
       _embedder = embedder,
       _reranker = reranker,
       _rerankerRawLogits = rerankerRawLogits,
       _grantVerifier = grantVerifier ?? denyRecallGrant,
       _authorizer = authorizer ?? denyRecallPurpose,
       _log = log,
       planner = planner ?? MemoryRecallPlanner(tokenizer: tokenizer);

  final Database _database;
  final ColumnCipher _cipher;
  final RecallTokenizer _tokenizer;
  final RecallTokenHasher _tokenHasher;
  final MemoryEmbeddingStore _embeddings;
  final LocalEmbedder _embedder;
  final LocalReranker? _reranker;
  final LocalReranker? _rerankerRawLogits;
  final RecallGrantVerifier _grantVerifier;
  final RecallPurposeAuthorizer _authorizer;
  final MemoryRecallLog? _log;
  final MemoryRecallPlanner planner;
  final String? rerankerModelKey;

  /// 636: read-only tombstone filter. Even if a restore left a deleted source
  /// row in the live tables, recall must never surface it as evidence.
  late final DeleteWatermarkStore _watermarks = DeleteWatermarkStore(
    database: _database,
  );

  static const List<String> channelNames = <String>[
    'memoryLexical',
    'memorySemantic',
    'messageLexical',
    'messageSemantic',
  ];

  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_:.@-]{1,160}$');

  String get embeddingModelKey => _embeddings.modelKey;

  Future<RecallOutcome> recall(RecallRequest request) async {
    final watch = Stopwatch()..start();
    final plan = planner.plan(
      currentText: request.currentText,
      purpose: request.purpose,
    );
    if (!plan.needRecall) {
      // Opt-out and small talk never touch the index and never write a row.
      return RecallOutcome(
        status: RecallStatus.skipped,
        items: const [],
        omitted: const [],
        requestId: request.requestId,
        latencyMs: watch.elapsedMilliseconds,
        channelCounts: const {},
        skipReason: plan.skipReason,
      );
    }
    if (!_validRequest(request)) {
      return _finish(
        request,
        RecallStatus.unavailable,
        const [],
        const [],
        const {},
        watch,
        skipReason: 'invalidRequest',
      );
    }

    final gate = await _authorize(request);
    if (gate != 'ok') {
      return _finish(
        request,
        gate == 'notAuthorized' ? RecallStatus.skipped : RecallStatus.blockedStale,
        const [],
        const [],
        const {},
        watch,
        skipReason: gate,
      );
    }

    // Absolute-margin gate + per-category floors. Compute the effective floors
    // once so both channel filtering and the margin gate use the same values.
    final category = classifyRecallQuery(request.currentText);
    final profile =
        request.limits.categoryThresholds[category] ??
        request.limits.categoryThresholds[RecallQueryCategory.general];
    final memorySemanticMin =
        profile?.memorySemanticMin ?? request.limits.memorySemanticMin;
    final messageSemanticMin =
        profile?.messageSemanticMin ?? request.limits.messageSemanticMin;
    final marginMin = profile?.marginMin ?? request.limits.semanticMarginMin;
    final channels = <String, List<RecallCandidate>>{};
    try {
      channels['memoryLexical'] = await _memoryLexical(request, plan);
      channels['memorySemantic'] = await _memorySemantic(
        request,
        plan,
        semanticMin: memorySemanticMin,
      );
      channels['messageLexical'] = await _messageLexical(request, plan);
      channels['messageSemantic'] = await _messageSemantic(
        request,
        plan,
        semanticMin: messageSemanticMin,
      );
    } catch (_) {
      return _finish(
        request,
        RecallStatus.unavailable,
        const [],
        const [],
        const {},
        watch,
        skipReason: 'channelFailure',
      );
    }
    // 636: apply the independent deletion watermark before fusion. Read-only;
    // when the watermark tables are absent (reduced migration sets) this is a
    // no-op and behaviour is unchanged.
    final deletedMemories = await _watermarks.tombstonedIds(
      ownerId: request.ownerAccountId,
      kind: DeleteWatermarkKind.memory,
    );
    final deletedMessages = await _watermarks.tombstonedIds(
      ownerId: request.ownerAccountId,
      kind: DeleteWatermarkKind.message,
    );
    if (deletedMemories.isNotEmpty || deletedMessages.isNotEmpty) {
      for (final name in channelNames) {
        final candidates = channels[name];
        if (candidates == null) continue;
        final isMemory = name.startsWith('memory');
        final deleted = isMemory ? deletedMemories : deletedMessages;
        channels[name] = [
          for (final candidate in candidates)
            if (!deleted.contains(candidate.id)) candidate,
        ];
      }
    }
    // Absolute-margin gate + per-category floors. The gate is deliberately
    // pre-fusion so a flat cosine field (no distinct evidence) cannot leak into
    // RRF just because several unrelated rows share the same similarity.
    channels['memorySemantic'] = gateSemanticChannel(
      channels['memorySemantic'] ?? const <RecallCandidate>[],
      absoluteMin: memorySemanticMin,
      marginMin: marginMin,
    );
    channels['messageSemantic'] = gateSemanticChannel(
      channels['messageSemantic'] ?? const <RecallCandidate>[],
      absoluteMin: messageSemanticMin,
      marginMin: marginMin,
    );
    final lexicalSupport = <String>{
      for (final candidate in channels['memoryLexical'] ?? const <RecallCandidate>[])
        '${candidate.kind.name}:${candidate.id}',
      for (final candidate
          in channels['messageLexical'] ?? const <RecallCandidate>[])
        '${candidate.kind.name}:${candidate.id}',
    };
    final counts = <String, int>{
      for (final name in channelNames)
        name: channels[name]?.length ?? 0,
    };
    final fused = fuseRrf(
      channels,
      k: request.limits.rrfK,
      weights: const <String, double>{
        'memoryLexical': 1.0,
        'memorySemantic': 1.0,
        'messageLexical': 0.8,
        'messageSemantic': 0.8,
      },
    ).take(request.limits.maxFused).toList();
    if (fused.isEmpty) {
      return _finish(
        request,
        RecallStatus.noEvidence,
        const [],
        const [],
        counts,
        watch,
      );
    }

    final hydrated = await _hydrate(request, fused);
    if (hydrated.evidence.isEmpty) {
      return _finish(
        request,
        RecallStatus.noEvidence,
        const [],
        hydrated.omitted,
        counts,
        watch,
      );
    }

    var ranked = hydrated.evidence;
    // Absolute support gate for semantic-only evidence: a lexical hit on the
    // same source, or a raw reranker logit above the calibrated floor. Never a
    // candidate-set z-score.
    final logitMin = request.limits.rerankLogitMin;
    final gateAll = request.limits.logitGateAllEvidence;
    if (logitMin != null &&
        ranked.isNotEmpty &&
        !(gateAll && _rerankerRawLogits == null)) {
      final rawLogits = _rerankerRawLogits;
      List<double>? logits;
      if (rawLogits != null) {
        try {
          logits = await rawLogits(
            plan.query,
            [for (final item in ranked) item.text],
          );
        } on Object {
          logits = null;
        }
      }
      final kept = <RecallEvidence>[];
      for (var index = 0; index < ranked.length; index++) {
        final item = ranked[index];
        final semanticOnly = item.channels.every(
          (channel) =>
              channel == 'memorySemantic' || channel == 'messageSemantic',
        );
        if (!semanticOnly && !gateAll) {
          kept.add(item);
          continue;
        }
        final supportSet = gateAll ? const <String>{} : lexicalSupport;
        final rawLogit =
            logits != null && logits.length == ranked.length
            ? logits[index]
            : null;
        if (semanticEvidenceSupported(
          kind: item.kind,
          id: item.id,
          lexicalSupport: supportSet,
          rawLogit: rawLogit,
          logitMin: logitMin,
        )) {
          kept.add(item);
        } else {
          hydrated.omitted.add(
            RecallOmission(
              kind: item.kind,
              id: item.id,
              reason: 'unsupportedSemantic',
            ),
          );
        }
      }
      ranked = kept;
    }
    if (_reranker != null) {
      final scores = await _reranker(
        plan.query,
        [for (final item in ranked) item.text],
      );
      if (scores != null && scores.length == ranked.length) {
        final blended = blendRerankScores(
          [for (final item in ranked) item.score],
          scores,
        );
        ranked = <RecallEvidence>[
          for (var i = 0; i < ranked.length; i++)
            _withScore(ranked[i], blended[i]),
        ]..sort((a, b) {
            final byScore = b.score.compareTo(a.score);
            return byScore != 0 ? byScore : a.id.compareTo(b.id);
          });
        final floor = request.limits.rerankMinBlended;
        if (floor != null) {
          final filtered = ranked
              .where((item) => item.score >= floor)
              .toList(growable: false);
          for (final dropped in ranked.where((item) => item.score < floor)) {
            hydrated.omitted.add(
              RecallOmission(
                kind: dropped.kind,
                id: dropped.id,
                reason: 'belowThreshold',
              ),
            );
          }
          ranked = filtered;
        }
      }
    }
    final packed = packEvidenceBudget(ranked, limits: request.limits);
    final selected = <RecallEvidence>[
      for (var i = 0; i < packed.selected.length; i++)
        RecallEvidence(
          kind: packed.selected[i].kind,
          id: packed.selected[i].id,
          text: packed.selected[i].text,
          quotes: packed.selected[i].quotes,
          score: packed.selected[i].score,
          rank: i,
          channels: packed.selected[i].channels,
          date: packed.selected[i].date,
          evidence: packed.selected[i].evidence,
        ),
    ];
    final omitted = <RecallOmission>[
      ...hydrated.omitted,
      ...packed.omitted,
    ];
    return _finish(
      request,
      selected.isEmpty ? RecallStatus.noEvidence : RecallStatus.ok,
      selected,
      omitted,
      counts,
      watch,
    );
  }

  bool _validRequest(RecallRequest request) =>
      _idPattern.hasMatch(request.ownerAccountId) &&
      _idPattern.hasMatch(request.aiProfileId) &&
      _idPattern.hasMatch(request.aiAccountId) &&
      _idPattern.hasMatch(request.conversationId) &&
      _idPattern.hasMatch(request.requestId) &&
      request.grantRevision >= 0 &&
      request.batchMinSeq >= 0 &&
      request.currentText.trim().isNotEmpty;

  Future<String> _authorize(RecallRequest request) => _database.transaction((
    tx,
  ) async {
    // The grant resolver is injected (P1-4 composition), so this module never
    // imports the social module and cannot drift from the live grant rules.
    final grant = await _grantVerifier(tx, request);
    if (grant == RecallGrantCheck.stale) return 'blockedStale';
    if (grant == RecallGrantCheck.denied) return 'notAuthorized';
    return await _authorizer(tx, request) ? 'ok' : 'notAuthorized';
  });

  Future<RecallOutcome> _finish(
    RecallRequest request,
    RecallStatus status,
    List<RecallEvidence> items,
    List<RecallOmission> omitted,
    Map<String, int> channelCounts,
    Stopwatch watch, {
    String? skipReason,
  }) async {
    final outcome = RecallOutcome(
      status: status,
      items: List.unmodifiable(items),
      omitted: List.unmodifiable(omitted),
      requestId: request.requestId,
      latencyMs: watch.elapsedMilliseconds,
      channelCounts: Map.unmodifiable(channelCounts),
      skipReason: skipReason,
    );
    if (status != RecallStatus.skipped) {
      await _log?.write(
        request: request,
        outcome: outcome,
        embeddingModelKey: embeddingModelKey,
        rerankerModelKey: _reranker == null ? null : rerankerModelKey,
      );
    }
    return outcome;
  }

  RecallEvidence _withScore(RecallEvidence evidence, double score) =>
      RecallEvidence(
        kind: evidence.kind,
        id: evidence.id,
        text: evidence.text,
        quotes: evidence.quotes,
        score: score,
        rank: evidence.rank,
        channels: evidence.channels,
        date: evidence.date,
        evidence: evidence.evidence,
      );

  // --- channels -------------------------------------------------------------

  Future<List<RecallCandidate>> _memoryLexical(
    RecallRequest request,
    RecallPlan plan,
  ) async {
    final rows = await _database.query(
      '''
SELECT id, scope_key, encrypted_body, created_at, evidence
FROM encrypted_memory
WHERE owning_operator_id=? AND ai_profile_id=? AND scope_key=?
 AND status='active' AND tier IN ('t0','t1') AND evidence <> 'modelClaim'
ORDER BY created_at DESC, id DESC LIMIT ?''',
      [
        request.ownerAccountId,
        request.aiProfileId,
        request.scopeKey,
        request.limits.maxMemoryCandidates,
      ],
    );
    final queryTokens = plan.tokens.toSet();
    final hits = <RecallCandidate>[];
    for (final row in rows) {
      final id = row['id']! as String;
      final plain = _cipher.decrypt(
        row['encrypted_body']! as String,
        aad: jsonEncode([
          request.ownerAccountId,
          request.aiProfileId,
          row['scope_key']! as String,
          id,
        ]),
      );
      if (plain.isErr) continue;
      if (memoryCollectionOptedOut(plain.value)) continue;
      final itemTokens = _tokenizer(plain.value);
      if (itemTokens.isEmpty) continue;
      final overlap = queryTokens.intersection(itemTokens).length;
      if (overlap == 0) continue;
      final score = overlap / queryTokens.length;
      if (score < request.limits.memoryLexicalMin) continue;
      hits.add(
        RecallCandidate(
          kind: RecallSourceKind.memory,
          id: id,
          channel: 'memoryLexical',
          score: score,
        ),
      );
    }
    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    return hits;
  }

  Future<List<RecallCandidate>> _memorySemantic(
    RecallRequest request,
    RecallPlan plan, {
    double? semanticMin,
  }) async {
    final floor = semanticMin ?? request.limits.memorySemanticMin;
    final queryVector = await _embedder(plan.query);
    if (queryVector == null || queryVector.isEmpty) return const [];
    final rows = await _database.query(
      '''
SELECT e.source_id FROM memory_embeddings e
JOIN encrypted_memory m ON m.id=e.source_id
WHERE e.owner_id=? AND e.ai_profile_id=? AND e.scope_key=?
 AND e.source_kind='memory' AND e.embedding_model_key=?
 AND m.owning_operator_id=? AND m.ai_profile_id=? AND m.scope_key=?
 AND m.status='active' AND m.tier IN ('t0','t1') AND m.evidence <> 'modelClaim'
ORDER BY e.updated_at DESC LIMIT ?''',
      [
        request.ownerAccountId,
        request.aiProfileId,
        request.scopeKey,
        embeddingModelKey,
        request.ownerAccountId,
        request.aiProfileId,
        request.scopeKey,
        request.limits.maxMemoryCandidates,
      ],
    );
    if (rows.isEmpty) return const [];
    final candidates = await _embeddings.read(
      owner: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      scopeKey: request.scopeKey,
      sourceKind: RecallSourceKind.memory,
      sourceIds: [for (final row in rows) row['source_id']! as String],
      limit: request.limits.maxMemoryCandidates,
    );
    if (candidates.isErr) return const [];
    final hits = <RecallCandidate>[];
    for (final stored in candidates.value) {
      final cosine = _cosine(queryVector, stored.vector);
      if (cosine < floor) continue;
      hits.add(
        RecallCandidate(
          kind: RecallSourceKind.memory,
          id: stored.sourceId,
          channel: 'memorySemantic',
          score: cosine,
        ),
      );
    }
    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    return hits;
  }

  Future<List<RecallCandidate>> _messageLexical(
    RecallRequest request,
    RecallPlan plan,
  ) async {
    final hmacs = await _tokenHasher(plan.tokens);
    if (hmacs.isErr || hmacs.value.isEmpty) return const [];
    final excluded = <String>{
      ...request.batchMessageIds,
      ...request.excludeMessageIds,
    };
    final placeholders = List.filled(hmacs.value.length, '?').join(',');
    final excludedSql = excluded.isEmpty
        ? ''
        : ' AND m.message_id NOT IN (${List.filled(excluded.length, '?').join(',')})';
    // Only a real accepted batch narrows history; batchMinSeq=0 means the
    // caller has no batch boundary and every older message stays eligible.
    final seqSql = request.batchMinSeq > 0 ? ' AND m.seq < ?' : '';
    final rows = await _database.query(
      '''
SELECT t.message_id, COUNT(DISTINCT t.token_hmac) AS matched
FROM message_search_tokens t
JOIN messages m ON m.message_id=t.message_id
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE t.token_hmac IN ($placeholders)
 AND t.conversation_id=m.conversation_id
 AND m.conversation_id=? AND s.owner_account_id=? AND s.ai_profile_id=?
 AND s.ai_account_id=? AND s.conversation_id=? AND s.grant_revision=?
 AND m.sender_id=? AND m.kind='text' AND m.recalled_at IS NULL
$seqSql
 AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)
$excludedSql
GROUP BY t.message_id
HAVING COUNT(DISTINCT t.token_hmac) >= ?
ORDER BY matched DESC, m.seq DESC LIMIT ?''',
      [
        ...hmacs.value,
        request.conversationId,
        request.ownerAccountId,
        request.aiProfileId,
        request.aiAccountId,
        request.conversationId,
        request.grantRevision,
        request.ownerAccountId,
        if (request.batchMinSeq > 0) request.batchMinSeq,
        ...excluded,
        _minMatch(plan.tokens.length),
        request.limits.maxMessageCandidates,
      ],
    );
    final hits = <RecallCandidate>[];
    for (final row in rows) {
      final id = row['message_id']! as String;
      final text = await _readMessageText(id);
      if (text == null || memoryCollectionOptedOut(text)) continue;
      final itemTokens = _tokenizer(text);
      final overlap = plan.tokens.toSet().intersection(itemTokens).length;
      if (overlap == 0) continue;
      final score = overlap / plan.tokens.length;
      if (score < request.limits.messageLexicalMin) continue;
      hits.add(
        RecallCandidate(
          kind: RecallSourceKind.message,
          id: id,
          channel: 'messageLexical',
          score: score,
        ),
      );
    }
    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    return hits;
  }

  Future<List<RecallCandidate>> _messageSemantic(
    RecallRequest request,
    RecallPlan plan, {
    double? semanticMin,
  }) async {
    final floor = semanticMin ?? request.limits.messageSemanticMin;
    final queryVector = await _embedder(plan.query);
    if (queryVector == null || queryVector.isEmpty) return const [];
    final excluded = <String>{
      ...request.batchMessageIds,
      ...request.excludeMessageIds,
    };
    final excludedSql = excluded.isEmpty
        ? ''
        : ' AND m.message_id NOT IN (${List.filled(excluded.length, '?').join(',')})';
    final seqSql = request.batchMinSeq > 0 ? ' AND m.seq < ?' : '';
    final rows = await _database.query(
      '''
SELECT e.source_id FROM memory_embeddings e
JOIN messages m ON m.message_id=e.source_id
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE e.owner_id=? AND e.ai_profile_id=? AND e.scope_key=?
 AND e.source_kind='message' AND e.embedding_model_key=?
 AND m.conversation_id=? AND s.owner_account_id=? AND s.ai_profile_id=?
 AND s.ai_account_id=? AND s.conversation_id=? AND s.grant_revision=?
 AND m.sender_id=? AND m.kind='text' AND m.recalled_at IS NULL
$seqSql
 AND NOT EXISTS(SELECT 1 FROM message_edits e2 WHERE e2.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)
$excludedSql
ORDER BY e.updated_at DESC LIMIT ?''',
      [
        request.ownerAccountId,
        request.aiProfileId,
        request.scopeKey,
        embeddingModelKey,
        request.conversationId,
        request.ownerAccountId,
        request.aiProfileId,
        request.aiAccountId,
        request.conversationId,
        request.grantRevision,
        request.ownerAccountId,
        if (request.batchMinSeq > 0) request.batchMinSeq,
        ...excluded,
        request.limits.maxMessageCandidates,
      ],
    );
    if (rows.isEmpty) return const [];
    final candidates = await _embeddings.read(
      owner: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      scopeKey: request.scopeKey,
      sourceKind: RecallSourceKind.message,
      sourceIds: [for (final row in rows) row['source_id']! as String],
      limit: request.limits.maxMessageCandidates,
    );
    if (candidates.isErr) return const [];
    final hits = <RecallCandidate>[];
    for (final stored in candidates.value) {
      final cosine = _cosine(queryVector, stored.vector);
      if (cosine < floor) continue;
      hits.add(
        RecallCandidate(
          kind: RecallSourceKind.message,
          id: stored.sourceId,
          channel: 'messageSemantic',
          score: cosine,
        ),
      );
    }
    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    return hits;
  }

  // --- hydration ------------------------------------------------------------

  Future<({List<RecallEvidence> evidence, List<RecallOmission> omitted})>
  _hydrate(RecallRequest request, List<FusedCandidate> fused) async {
    final evidence = <RecallEvidence>[];
    final omitted = <RecallOmission>[];
    final coveredMessageIds = <String>{};
    await _database.transaction((tx) async {
      for (final candidate in fused) {
        if (candidate.kind == RecallSourceKind.memory) {
          final result = await _hydrateMemory(tx, request, candidate);
          if (result == null) {
            omitted.add(
              RecallOmission(
                kind: candidate.kind,
                id: candidate.id,
                reason: 'unavailable',
              ),
            );
            continue;
          }
          if (result is _Dropped) {
            omitted.add(
              RecallOmission(
                kind: candidate.kind,
                id: candidate.id,
                reason: result.reason,
              ),
            );
            continue;
          }
          final item = result as _HydratedMemory;
          for (final quote in item.evidence.quotes) {
            coveredMessageIds.add(quote.messageId);
          }
          evidence.add(item.evidence);
        } else {
          if (coveredMessageIds.contains(candidate.id)) {
            omitted.add(
              RecallOmission(
                kind: candidate.kind,
                id: candidate.id,
                reason: 'covered',
              ),
            );
            continue;
          }
          final item = await _hydrateMessage(tx, request, candidate);
          if (item == null) {
            omitted.add(
              RecallOmission(
                kind: candidate.kind,
                id: candidate.id,
                reason: 'unavailable',
              ),
            );
            continue;
          }
          if (item is _Dropped) {
            omitted.add(
              RecallOmission(
                kind: candidate.kind,
                id: candidate.id,
                reason: item.reason,
              ),
            );
            continue;
          }
          evidence.add((item as _HydratedMessage).evidence);
        }
      }
    });
    return (evidence: evidence, omitted: omitted);
  }

  Future<Object?> _hydrateMemory(
    Tx tx,
    RecallRequest request,
    FusedCandidate candidate,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM encrypted_memory WHERE id=? AND owning_operator_id=? '
      'AND ai_profile_id=? AND scope_key=?',
      [
        candidate.id,
        request.ownerAccountId,
        request.aiProfileId,
        request.scopeKey,
      ],
    );
    if (rows.length != 1) return const _Dropped('unavailable');
    final row = rows.single;
    if (row['status'] != 'active' ||
        (row['tier'] != 't0' && row['tier'] != 't1') ||
        row['evidence'] == 'modelClaim') {
      return const _Dropped('notEligible');
    }
    final createdAt = DateTime.parse(row['created_at']! as String);
    if (createdAt.isAfter(request.now)) return const _Dropped('notValidYet');
    final plain = _cipher.decrypt(
      row['encrypted_body']! as String,
      aad: jsonEncode([
        request.ownerAccountId,
        request.aiProfileId,
        row['scope_key']! as String,
        candidate.id,
      ]),
    );
    if (plain.isErr) return const _Dropped('unreadable');
    if (memoryCollectionOptedOut(plain.value)) {
      return const _Dropped('optedOut');
    }
    final sourceRows = await tx.query(
      'SELECT source_message_id FROM memory_source_messages WHERE memory_id=? '
      'ORDER BY source_message_id',
      [candidate.id],
    );
    if (sourceRows.isEmpty) return const _Dropped('noSource');
    final quotes = <RecallQuote>[];
    var outOfScope = 0;
    for (final source in sourceRows) {
      final messageId = source['source_message_id']! as String;
      final quote = await _readVerifiedQuote(tx, request, messageId);
      if (quote is _Dropped) {
        if (quote.reason == 'outOfScope') {
          outOfScope++;
          continue;
        }
        return quote;
      }
      quotes.add(quote as RecallQuote);
    }
    if (quotes.isEmpty && outOfScope == 0) {
      return const _Dropped('noSource');
    }
    return _HydratedMemory(
      RecallEvidence(
        kind: RecallSourceKind.memory,
        id: candidate.id,
        text: plain.value,
        quotes: List.unmodifiable(quotes),
        score: candidate.rrf,
        rank: 0,
        channels: candidate.channels,
        date: _date(createdAt),
        evidence: row['evidence']! as String,
      ),
    );
  }

  Future<Object?> _hydrateMessage(
    Tx tx,
    RecallRequest request,
    FusedCandidate candidate,
  ) async {
    final quote = await _readVerifiedQuote(tx, request, candidate.id);
    if (quote is _Dropped) return quote;
    final quoted = quote as RecallQuote;
    return _HydratedMessage(
      RecallEvidence(
        kind: RecallSourceKind.message,
        id: candidate.id,
        text: quoted.text,
        quotes: List.unmodifiable([quoted]),
        score: candidate.rrf,
        rank: 0,
        channels: candidate.channels,
        date: quoted.sentAt.length >= 10
            ? quoted.sentAt.substring(0, 10)
            : quoted.sentAt,
      ),
    );
  }

  /// Re-reads one canonical message and its accepted-at stamp. Returns a quote,
  /// or a [_Dropped] reason. A source outside the current grant conversation is
  /// `outOfScope`; recalled, edited or opted-out sources are hard drops.
  Future<Object> _readVerifiedQuote(
    Tx tx,
    RecallRequest request,
    String messageId,
  ) async {
    final rows = await tx.query(
      '''
SELECT m.body, m.sent_at, m.recalled_at, m.kind, m.sender_id,
       s.owner_account_id, s.ai_profile_id, s.ai_account_id,
       s.conversation_id AS stamp_conversation, s.grant_revision,
       (SELECT COUNT(*) FROM message_edits e WHERE e.message_id=m.message_id) AS edits
FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE m.message_id=?
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)''',
      [messageId],
    );
    if (rows.length != 1) return const _Dropped('outOfScope');
    final row = rows.single;
    if (row['recalled_at'] != null) return const _Dropped('recalledOrEdited');
    if ((row['edits']! as int) > 0) return const _Dropped('recalledOrEdited');
    if (row['kind'] != 'text' || row['sender_id'] != request.ownerAccountId) {
      return const _Dropped('outOfScope');
    }
    if (row['owner_account_id'] != request.ownerAccountId ||
        row['ai_profile_id'] != request.aiProfileId ||
        row['ai_account_id'] != request.aiAccountId ||
        row['stamp_conversation'] != request.conversationId ||
        row['grant_revision'] != request.grantRevision) {
      return const _Dropped('outOfScope');
    }
    final body = _readBody(row['body']! as String, messageId);
    if (body == null) return const _Dropped('unreadable');
    if (memoryCollectionOptedOut(body)) return const _Dropped('optedOut');
    return RecallQuote(
      messageId: messageId,
      text: body,
      sentAt: row['sent_at']! as String,
    );
  }

  Future<String?> _readMessageText(String messageId) async {
    final rows = await _database.query(
      'SELECT body FROM messages WHERE message_id=?',
      [messageId],
    );
    if (rows.length != 1) return null;
    return _readBody(rows.single['body']! as String, messageId);
  }

  String? _readBody(String sealed, String messageId) {
    final plain = _cipher.decrypt(sealed, aad: 'messages:body:$messageId');
    if (plain.isErr) return null;
    try {
      final decoded = jsonDecode(plain.value);
      if (decoded is! Map<String, dynamic> ||
          decoded.length != 1 ||
          decoded['text'] is! String) {
        return null;
      }
      return decoded['text'] as String;
    } on FormatException {
      return null;
    }
  }

  static int _minMatch(int tokenCount) {
    if (tokenCount <= 1) return 1;
    final value = (tokenCount * 0.34).ceil();
    return value < 2 ? 2 : value;
  }

  static double _cosine(List<double> a, List<double> b) {
    if (a.length != b.length || a.isEmpty) return 0;
    var dot = 0.0;
    var na = 0.0;
    var nb = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      na += a[i] * a[i];
      nb += b[i] * b[i];
    }
    final denominator = math.sqrt(na) * math.sqrt(nb);
    if (denominator <= 0 || !denominator.isFinite) return 0;
    final value = dot / denominator;
    return value.isFinite ? value : 0;
  }

  static String _date(DateTime time) =>
      '${time.year.toString().padLeft(4, '0')}-'
      '${time.month.toString().padLeft(2, '0')}-'
      '${time.day.toString().padLeft(2, '0')}';
}

final class _Dropped {
  const _Dropped(this.reason);
  final String reason;
}

final class _HydratedMemory {
  const _HydratedMemory(this.evidence);
  final RecallEvidence evidence;
}

final class _HydratedMessage {
  const _HydratedMessage(this.evidence);
  final RecallEvidence evidence;
}
