/// PR-3A：长期记忆检索（只用当轮合法输入、绝对相关性闸门、受众/实例/授权/
/// 删除/跨人/跨场景过滤、条数+字节预算、只引用本次实际注入的证据）。
///
/// * 检索、预览、重试、日记复述**不强化**：本文件不写 `last_direct_use_at`、
///   不改 salience、不记 `memory.reinforced`；有限强化只在显式
///   `OrganismMemoryStore.markDirectlyUsed`（直接命中且确有用途）。
/// * 区分 `injected` / `noEvidence` / `forbidden` / `temporarilyUnavailable`；
///   `forbidden` 零内容泄漏。
/// * 检索日志只存 requestKey / outcome / injected ids / query 摘要，无正文与原 query；
///   删除/别记时清除引用被删 id 的日志行（见 store）。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'organism_memory_models.dart';
import 'organism_memory_store.dart';
import 'organism_memory_switch.dart';

enum MemoryRetrievalOutcome {
  injected('injected'),
  noEvidence('no_evidence'),
  forbidden('forbidden'),
  temporarilyUnavailable('temporarily_unavailable');

  const MemoryRetrievalOutcome(this.wire);
  final String wire;
}

/// 一条本次实际注入的长期记忆证据（引用只允许来自这里）。
final class MemoryCitation {
  const MemoryCitation({
    required this.memoryId,
    required this.content,
    required this.sourceRefs,
    required this.subjectKey,
    required this.sceneKey,
    required this.score,
  });

  final String memoryId;
  final String content;
  final List<String> sourceRefs;
  final String subjectKey;
  final String sceneKey;
  final int score;

  Map<String, Object?> toJson() => <String, Object?>{
    'memoryId': memoryId,
    'content': content,
    'sourceRefs': sourceRefs,
    'subjectKey': subjectKey,
    'sceneKey': sceneKey,
    'score': score,
  };
}

/// 只允许引用本次实际注入的证据：未注入的记忆（即使存在）不可引用。
final class MemoryCitationGuard {
  MemoryCitationGuard(Iterable<String> injectedIds)
    : allowedIds = Set<String>.unmodifiable(injectedIds);

  final Set<String> allowedIds;

  bool canCite(String memoryId) => allowedIds.contains(memoryId);

  bool validateAll(Iterable<String> memoryIds) =>
      memoryIds.every(allowedIds.contains);

  List<String> rejected(Iterable<String> memoryIds) => <String>[
    for (final id in memoryIds)
      if (!allowedIds.contains(id)) id,
  ];
}

/// 检索结果。
final class MemoryRetrievalResult {
  MemoryRetrievalResult({
    required this.outcome,
    required this.requestKey,
    this.injected = const <MemoryCitation>[],
    this.reasons = const <String>[],
    this.logWritten = false,
  }) : citationGuard = MemoryCitationGuard(<String>[
         for (final citation in injected) citation.memoryId,
       ]);

  final MemoryRetrievalOutcome outcome;
  final String requestKey;
  final List<MemoryCitation> injected;
  final List<String> reasons;
  final bool logWritten;
  final MemoryCitationGuard citationGuard;

  List<String> get injectedIds => <String>[
    for (final citation in injected) citation.memoryId,
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'outcome': outcome.wire,
    'requestKey': requestKey,
    'injected': <Object?>[for (final citation in injected) citation.toJson()],
    'reasons': reasons,
    'logWritten': logWritten,
  };
}

/// 长期记忆检索器。
final class OrganismMemoryRetrieval {
  OrganismMemoryRetrieval({
    required Database database,
    required Clock clock,
    required OrganismMemoryStore store,
    OrganismMemorySwitch? config,
  }) : _database = database,
       _clock = clock,
       store = store,
       config = config ?? store.config;

  final Database _database;
  final Clock _clock;
  final OrganismMemoryStore store;
  final OrganismMemorySwitch config;

  /// 检索当轮合法输入。
  ///
  /// [audience] 非 `owner_private`（群/访客/公开）时零注入、零内容泄漏。
  /// [subjectKey]/[sceneKey] 是当轮合法上下文主体/场景（如 `person`、`self`、
  /// `owner`、`scene:work`），跨人同名与跨场景记忆不注入。
  Future<MemoryRetrievalResult> retrieve({
    required String ownerId,
    required String aiProfileId,
    required String query,
    required String requestKey,
    String subjectKey = 'self',
    String sceneKey = 'owner_private',
    String audience = 'owner_private',
    int maxItems = memoryRetrievalMaxItems,
    int maxBytes = memoryRetrievalMaxBytes,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return MemoryRetrievalResult(
        outcome: MemoryRetrievalOutcome.noEvidence,
        requestKey: requestKey,
        reasons: const <String>['switch_not_pilot'],
      );
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      return MemoryRetrievalResult(
        outcome: MemoryRetrievalOutcome.forbidden,
        requestKey: requestKey,
        reasons: const <String>['no_active_grant'],
      );
    }
    if (audience != 'owner_private') {
      return MemoryRetrievalResult(
        outcome: MemoryRetrievalOutcome.forbidden,
        requestKey: requestKey,
        reasons: const <String>['audience_not_allowed'],
      );
    }
    if (query.trim().isEmpty || maxItems <= 0 || maxBytes <= 0) {
      final logged = await _writeLog(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        requestKey: requestKey,
        outcome: MemoryRetrievalOutcome.noEvidence,
        injectedIds: const <String>[],
        query: query,
      );
      return MemoryRetrievalResult(
        outcome: MemoryRetrievalOutcome.noEvidence,
        requestKey: requestKey,
        reasons: const <String>['empty_query_or_budget'],
        logWritten: logged,
      );
    }

    final List<LongTermMemory> memories;
    final Map<String, List<MemorySourceRef>> sources;
    final Set<String> tombstonedMemoryIds;
    final Set<String> tombstonedSourceKeys;
    try {
      memories = await store.loadMemories(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
      sources = await store.loadSources(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
      final tombs = await store.tombstones(ownerId: ownerId);
      tombstonedMemoryIds = tombs.memoryIds;
      tombstonedSourceKeys = tombs.sourceKeys;
    } catch (_) {
      return MemoryRetrievalResult(
        outcome: MemoryRetrievalOutcome.temporarilyUnavailable,
        requestKey: requestKey,
        reasons: const <String>['storage_unavailable'],
      );
    }

    final views = projectLongTermMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      memories: memories,
      sourcesByMemory: sources,
      now: _clock.now().toUtc(),
      currentAuthEpoch: grant.revision,
      tombstonedMemoryIds: tombstonedMemoryIds,
      tombstonedSourceKeys: tombstonedSourceKeys,
    );

    final allowed = <({int score, LongTermMemoryView view})>[];
    var forbiddenCandidates = 0;
    for (final view in views) {
      final score = memoryRelevanceOverlap(query, view.content);
      if (score < 1) continue;
      final subjectAllowed = view.memory.subjectKey == subjectKey;
      final sceneAllowed =
          view.memory.sceneKey == sceneKey ||
          view.memory.sceneKey == 'owner_private';
      if (!subjectAllowed || !sceneAllowed) {
        // 词面命中但被跨人/跨场景挡住：只计数，绝不泄漏内容。
        forbiddenCandidates++;
        continue;
      }
      allowed.add((score: score, view: view));
    }
    allowed.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      final byUpdated = b.view.memory.updatedAt.compareTo(
        a.view.memory.updatedAt,
      );
      if (byUpdated != 0) return byUpdated;
      return a.view.id.compareTo(b.view.id);
    });

    final injected = <MemoryCitation>[];
    var usedBytes = 0;
    for (final candidate in allowed) {
      if (injected.length >= maxItems) break;
      final view = candidate.view;
      final refs = <String>[
        for (final source in view.sources) source.sourceRef,
      ];
      final itemBytes =
          utf8.encode(view.content).length + utf8.encode(refs.join(',')).length;
      if (usedBytes + itemBytes > maxBytes) continue;
      usedBytes += itemBytes;
      injected.add(
        MemoryCitation(
          memoryId: view.id,
          content: view.content,
          sourceRefs: refs,
          subjectKey: view.memory.subjectKey,
          sceneKey: view.memory.sceneKey,
          score: candidate.score,
        ),
      );
    }

    final outcome = injected.isNotEmpty
        ? MemoryRetrievalOutcome.injected
        : forbiddenCandidates > 0
        ? MemoryRetrievalOutcome.forbidden
        : MemoryRetrievalOutcome.noEvidence;
    final reasons = <String>[
      if (outcome == MemoryRetrievalOutcome.noEvidence && allowed.isNotEmpty)
        'budget_exhausted',
      if (outcome == MemoryRetrievalOutcome.forbidden)
        'blocked_by_subject_or_scene',
    ];
    final logged = await _writeLog(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      requestKey: requestKey,
      outcome: outcome,
      injectedIds: <String>[for (final citation in injected) citation.memoryId],
      query: query,
    );
    return MemoryRetrievalResult(
      outcome: outcome,
      requestKey: requestKey,
      injected: List<MemoryCitation>.unmodifiable(injected),
      reasons: reasons,
      logWritten: logged,
    );
  }

  Future<bool> _writeLog({
    required String ownerId,
    required String aiProfileId,
    required String requestKey,
    required MemoryRetrievalOutcome outcome,
    required List<String> injectedIds,
    required String query,
  }) async {
    if (requestKey.trim().isEmpty) return false;
    try {
      final existing = await _database.query(
        'SELECT 1 FROM organism_memory_retrieval_log '
        'WHERE owner_id=? AND ai_profile_id=? AND request_key=? LIMIT 1',
        [ownerId, aiProfileId, requestKey],
      );
      if (existing.isNotEmpty) return false;
      await _database.execute(
        '''INSERT INTO organism_memory_retrieval_log
(owner_id, ai_profile_id, request_key, outcome, injected_ids, query_digest, created_at)
VALUES (?, ?, ?, ?, ?, ?, ?)''',
        [
          ownerId,
          aiProfileId,
          requestKey,
          outcome.wire,
          jsonEncode(injectedIds),
          memoryContentDigest(query),
          _clock.now().toUtc().toIso8601String(),
        ],
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}
