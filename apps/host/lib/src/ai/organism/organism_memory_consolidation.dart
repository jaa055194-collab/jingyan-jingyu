/// PR-3A：L1 整理（先保存授权内事实与未结事项，再压缩临时上下文，逐项校验，
/// 失败保留上一版，提交前复验输入版本与授权，可空）。
///
/// 关键约束（GPT 2026-12-25 21:24 裁决）：
/// * 模型生成的整理结果只保存“已校验版本”；重放直接读取，**禁止重新调用模型**；
/// * 校验人物、否定词、日期、未决条件与来源；任何一项失败 → 整版拒绝，保留上一版；
/// * 并发新消息（ownerMessageVersion 变化）或新事件使旧整理结果作废；
/// * 整理期间撤权 → 不提交，上一版标记 invalidated；读取时 authEpoch 不匹配不可见；
/// * 没有可保留内容 → empty，零写入；独处允许零新增。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'organism_events.dart';
import 'organism_memory_models.dart';
import 'organism_memory_store.dart';
import 'organism_memory_switch.dart';

/// 送给整理模型/替身的输入（只含授权内事实与未结事项）。
final class MemoryConsolidationInput {
  const MemoryConsolidationInput({
    required this.ownerId,
    required this.aiProfileId,
    required this.facts,
    required this.openItems,
    required this.workingContext,
    required this.now,
    this.previousSummary,
  });

  final String ownerId;
  final String aiProfileId;
  final List<LongTermMemory> facts;
  final List<String> openItems;
  final String workingContext;
  final DateTime now;
  final String? previousSummary;
}

/// 整理模型端口（生产接线与真实模型效果未验证；测试用确定性替身）。
abstract interface class MemoryConsolidationPort {
  Future<ConsolidationDraft?> compress(MemoryConsolidationInput input);
}

/// 已保存的整理版本。
final class OrganismConsolidationVersion {
  const OrganismConsolidationVersion({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.version,
    required this.status,
    required this.inputSeq,
    required this.inputOwnerSeq,
    required this.authEpoch,
    required this.summary,
    required this.draft,
    required this.memoryIds,
    required this.sourceKeys,
    required this.createdAt,
    this.supersedesId,
  });

  final String id;
  final String ownerId;
  final String aiProfileId;
  final int version;
  final String status;
  final int inputSeq;
  final int inputOwnerSeq;
  final int authEpoch;
  final String summary;
  final ConsolidationDraft draft;
  final List<String> memoryIds;
  final List<String> sourceKeys;
  final DateTime createdAt;
  final String? supersedesId;

  bool get isValidated => status == 'validated';
}

enum ConsolidationOutcomeStatus {
  validated,
  empty,
  rejectedValidation,
  discardedStaleInput,
  authorizationInvalidated,
  portFailed,
  skipped,
}

/// 一次 L1 整理的结果。
final class ConsolidationOutcome {
  const ConsolidationOutcome(
    this.status, {
    this.version,
    this.reasons = const <String>[],
    this.draft,
    this.portCalls = 0,
  });

  final ConsolidationOutcomeStatus status;
  final OrganismConsolidationVersion? version;
  final List<String> reasons;
  final ConsolidationDraft? draft;
  final int portCalls;

  bool get validated => status == ConsolidationOutcomeStatus.validated;
}

/// L1 整理服务。
final class OrganismMemoryConsolidation {
  OrganismMemoryConsolidation({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required OrganismMemoryStore store,
    required MemoryConsolidationPort port,
    OrganismMemorySwitch? config,
    Future<int> Function()? ownerMessageVersion,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       store = store,
       port = port,
       config = config ?? store.config,
       _ownerMessageVersion = ownerMessageVersion;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final OrganismMemoryStore store;
  final MemoryConsolidationPort port;
  final OrganismMemorySwitch config;

  /// 当前主人消息版本（例如主人私聊最大 seq/计数）。变化即让旧整理结果作废。
  final Future<int> Function()? _ownerMessageVersion;

  DateTime get _now => _clock.now().toUtc();

  /// 运行一次 L1 整理。**一次调用最多调用一次模型端口；重放不会再调用。**
  Future<ConsolidationOutcome> consolidate({
    required String ownerId,
    required String aiProfileId,
    List<String> openItems = const <String>[],
    String workingContext = '',
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return const ConsolidationOutcome(ConsolidationOutcomeStatus.skipped);
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      await invalidateForAuthorizationLoss(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
      return const ConsolidationOutcome(
        ConsolidationOutcomeStatus.authorizationInvalidated,
        reasons: <String>['no_active_grant'],
      );
    }
    final now = _now;
    final events = await store.events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final inputSeq = _maxSeq(events);
    final ownerSeqBefore = await _ownerVersion();
    final memories = await store.loadMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final sources = await store.loadSources(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final tombs = await store.tombstones(ownerId: ownerId);
    final previous = await latestValidatedVersion(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final views = projectLongTermMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      memories: memories,
      sourcesByMemory: sources,
      now: now,
      currentAuthEpoch: grant.revision,
      tombstonedMemoryIds: tombs.memoryIds,
      tombstonedSourceKeys: tombs.sourceKeys,
    );

    // 模型/替身调用在事务外；一次调用一次。
    ConsolidationDraft? draft;
    var portCalls = 0;
    try {
      portCalls = 1;
      draft = await port.compress(
        MemoryConsolidationInput(
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          facts: <LongTermMemory>[for (final view in views) view.memory],
          openItems: List<String>.unmodifiable(openItems),
          workingContext: workingContext,
          now: now,
          previousSummary: previous?.summary,
        ),
      );
    } catch (_) {
      return ConsolidationOutcome(
        ConsolidationOutcomeStatus.portFailed,
        reasons: const <String>['port_failed'],
        portCalls: portCalls,
      );
    }
    if (draft == null ||
        (draft.claims.isEmpty && draft.summary.trim().isEmpty)) {
      // 可空：没有可保留内容 → 零写入，保留上一版（若有）。
      return ConsolidationOutcome(
        ConsolidationOutcomeStatus.empty,
        portCalls: portCalls,
        version: previous,
      );
    }

    final validation = validateConsolidationDraft(
      draft: draft,
      sourcesById: <String, LongTermMemory>{
        for (final memory in memories) memory.id: memory,
      },
      sourceRefsByMemory: sources,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      currentAuthEpoch: grant.revision,
      now: now,
      tombstonedMemoryIds: tombs.memoryIds,
      tombstonedSourceKeys: tombs.sourceKeys,
    );
    if (!validation.ok) {
      return ConsolidationOutcome(
        ConsolidationOutcomeStatus.rejectedValidation,
        reasons: validation.reasons,
        draft: draft,
        portCalls: portCalls,
      );
    }
    final validDraft = draft;

    // 并发新消息：模型生成期间有新主人消息 → 旧结果作废，不提交。
    final ownerSeqAfter = await _ownerVersion();
    if (ownerSeqAfter != ownerSeqBefore) {
      return ConsolidationOutcome(
        ConsolidationOutcomeStatus.discardedStaleInput,
        reasons: const <String>['owner_message_arrived'],
        draft: draft,
        portCalls: portCalls,
      );
    }

    final referencedMemoryIds = <String>{
      for (final claim in draft.claims) ...claim.sourceMemoryIds,
    };
    final referencedSourceKeys = <String>{
      for (final id in referencedMemoryIds)
        for (final source in sources[id] ?? const <MemorySourceRef>[])
          memorySourceKey(source.domain, source.stableId),
    };

    final outcome = await _database.transaction<ConsolidationOutcome>((
      tx,
    ) async {
      final epoch = await _grantEpochInTx(tx, ownerId, aiProfileId);
      if (epoch == null || epoch != grant.revision) {
        await tx.execute(
          '''UPDATE organism_memory_consolidations SET status='invalidated'
WHERE owner_id=? AND ai_profile_id=? AND status='validated' ''',
          [ownerId, aiProfileId],
        );
        return const ConsolidationOutcome(
          ConsolidationOutcomeStatus.authorizationInvalidated,
          reasons: <String>['grant_revoked_during_consolidation'],
          portCalls: 1,
        );
      }
      final seqNow =
          (await tx.query(
                'SELECT COALESCE(MAX(instance_seq),0) AS seq FROM organism_events '
                'WHERE owner_id=? AND ai_profile_id=?',
                [ownerId, aiProfileId],
              )).single['seq']!
              as int;
      if (seqNow != inputSeq) {
        return const ConsolidationOutcome(
          ConsolidationOutcomeStatus.discardedStaleInput,
          reasons: <String>['new_event_during_consolidation'],
          portCalls: 1,
        );
      }
      final tombRows = await tx.query(
        "SELECT item_id FROM owner_delete_tombstones WHERE owner_id=? AND kind='memory'",
        [ownerId],
      );
      final tombIds = <String>{
        for (final row in tombRows) row['item_id']! as String,
      };
      final touched = <String>[
        ...referencedMemoryIds,
        ...referencedSourceKeys,
        ...referencedSourceKeys.map(
          (key) => key.startsWith('source:') ? key : 'source:$key',
        ),
      ];
      if (touched.any(tombIds.contains)) {
        return const ConsolidationOutcome(
          ConsolidationOutcomeStatus.rejectedValidation,
          reasons: <String>['source_deleted'],
          portCalls: 1,
        );
      }

      final nextVersion = (previous?.version ?? 0) + 1;
      final id =
          'cons:${memoryContentDigest('$ownerId|$aiProfileId')}:$nextVersion';
      final sealedSummary = _cipher.encrypt(
        validDraft.summary,
        aad: 'organism_memory_consolidation:$ownerId:$aiProfileId:$id',
      );
      await tx.execute(
        '''INSERT INTO organism_memory_consolidations
(id, owner_id, ai_profile_id, version, status, input_seq, input_owner_seq,
 auth_epoch, summary_cipher, claims_json, sources_json, created_at, supersedes_id)
VALUES (?, ?, ?, ?, 'validated', ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          id,
          ownerId,
          aiProfileId,
          nextVersion,
          inputSeq,
          ownerSeqAfter,
          grant.revision,
          sealedSummary,
          jsonEncode(validDraft.toJson()),
          jsonEncode(<String, Object?>{
            'memoryIds': referencedMemoryIds.toList()..sort(),
            'sourceKeys': referencedSourceKeys.toList()..sort(),
          }),
          now.toIso8601String(),
          previous?.id,
        ],
      );
      final event = await store.events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'memory',
        stableSourceId: 'memory:consolidation:$nextVersion',
        sourceRevision: 1,
        kind: 'memory.consolidated',
        occurredAt: now,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: grant.revision,
        payload: <String, Object?>{
          'version': nextVersion,
          'memoryIds': referencedMemoryIds.toList()..sort(),
          'claimCount': validDraft.claims.length,
          'inputSeq': inputSeq,
        },
      );
      if (event.isErr) {
        throw StateError(
          'Consolidation event conflict: ${event.failureOrNull!.message}',
        );
      }
      final saved = OrganismConsolidationVersion(
        id: id,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        version: nextVersion,
        status: 'validated',
        inputSeq: inputSeq,
        inputOwnerSeq: ownerSeqAfter,
        authEpoch: grant.revision,
        summary: validDraft.summary,
        draft: validDraft,
        memoryIds: referencedMemoryIds.toList()..sort(),
        sourceKeys: referencedSourceKeys.toList()..sort(),
        createdAt: now,
        supersedesId: previous?.id,
      );
      return ConsolidationOutcome(
        ConsolidationOutcomeStatus.validated,
        version: saved,
        draft: validDraft,
        portCalls: 1,
      );
    });
    return outcome;
  }

  /// 读取当前有效的已校验整理版本：只读，不调用模型。授权失效/版本引用被删
  /// 来源或记忆时不可见。
  Future<OrganismConsolidationVersion?> latestValidatedVersion({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) return null;
    final rows = await _database.query(
      '''SELECT * FROM organism_memory_consolidations
WHERE owner_id=? AND ai_profile_id=? AND status='validated' AND auth_epoch=?
ORDER BY version DESC''',
      [ownerId, aiProfileId, grant.revision],
    );
    if (rows.isEmpty) return null;
    final tombs = await store.tombstones(ownerId: ownerId);
    for (final row in rows) {
      final version = _fromRow(row);
      if (version.memoryIds.any(tombs.memoryIds.contains)) continue;
      if (version.sourceKeys.any(
        (key) =>
            tombs.sourceKeys.contains(key) ||
            tombs.sourceKeys.contains('source:$key'),
      )) {
        continue;
      }
      return version;
    }
    return null;
  }

  /// 列出全部版本（含 invalidated；供诊断/测试）。
  Future<List<OrganismConsolidationVersion>> listVersions({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM organism_memory_consolidations '
      'WHERE owner_id=? AND ai_profile_id=? ORDER BY version',
      [ownerId, aiProfileId],
    );
    return <OrganismConsolidationVersion>[
      for (final row in rows) _fromRow(row),
    ];
  }

  /// 授权失效时作废上一版相关内容（撤权/换绑后旧整理内容不可再用）。
  Future<int> invalidateForAuthorizationLoss({
    required String ownerId,
    required String aiProfileId,
  }) async {
    return _database.transaction((tx) async {
      final rows = await tx.query(
        "SELECT id FROM organism_memory_consolidations WHERE owner_id=? AND ai_profile_id=? AND status='validated'",
        [ownerId, aiProfileId],
      );
      if (rows.isEmpty) return 0;
      await tx.execute(
        "UPDATE organism_memory_consolidations SET status='invalidated' WHERE owner_id=? AND ai_profile_id=? AND status='validated'",
        [ownerId, aiProfileId],
      );
      return rows.length;
    });
  }

  // -------------------------------------------------------------------------
  // 内部
  // -------------------------------------------------------------------------

  Future<int> _ownerVersion() async {
    final probe = _ownerMessageVersion;
    if (probe == null) return 0;
    try {
      return await probe();
    } catch (_) {
      return 0;
    }
  }

  int _maxSeq(List<OrganismEvent> events) {
    var max = 0;
    for (final event in events) {
      if (event.instanceSeq > max) max = event.instanceSeq;
    }
    return max;
  }

  Future<int?> _grantEpochInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      '''
SELECT g.revision AS revision FROM owner_ai_direct_grants g
JOIN direct_conversations d ON d.id=g.conversation_id
 AND ((d.account_low=g.owner_account_id AND d.account_high=g.ai_account_id)
   OR (d.account_high=g.owner_account_id AND d.account_low=g.ai_account_id))
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=? AND g.enabled=1''',
      [ownerId, aiProfileId],
    );
    if (rows.length != 1) return null;
    return rows.single['revision'] as int? ?? 0;
  }

  OrganismConsolidationVersion _fromRow(Map<String, Object?> row) {
    final id = row['id']! as String;
    final ownerId = row['owner_id']! as String;
    final aiProfileId = row['ai_profile_id']! as String;
    final summaryResult = _cipher.decrypt(
      row['summary_cipher']! as String,
      aad: 'organism_memory_consolidation:$ownerId:$aiProfileId:$id',
    );
    final draft = ConsolidationDraft.fromJson(
      (jsonDecode(row['claims_json']! as String) as Map)
          .cast<String, Object?>(),
    );
    final sources = (jsonDecode(row['sources_json']! as String) as Map)
        .cast<String, Object?>();
    return OrganismConsolidationVersion(
      id: id,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      version: row['version']! as int,
      status: row['status']! as String,
      inputSeq: row['input_seq']! as int,
      inputOwnerSeq: row['input_owner_seq']! as int,
      authEpoch: row['auth_epoch']! as int,
      summary: summaryResult.valueOrNull ?? '',
      draft: draft,
      memoryIds: <String>[
        for (final item in (sources['memoryIds'] as List? ?? const <Object?>[]))
          if (item is String) item,
      ],
      sourceKeys: <String>[
        for (final item
            in (sources['sourceKeys'] as List? ?? const <Object?>[]))
          if (item is String) item,
      ],
      createdAt:
          DateTime.tryParse(row['created_at']! as String)?.toUtc() ??
          DateTime.utc(1970),
      supersedesId: row['supersedes_id'] as String?,
    );
  }
}
