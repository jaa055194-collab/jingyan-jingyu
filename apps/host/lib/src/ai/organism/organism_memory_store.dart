/// PR-3A：长期记忆存储（迁移 1335）与全部写入口。
///
/// 纪律：
/// * 所有写入口在事务内复验实例归属、有效直连授权、当前授权代次、受众与来源
///   墓碑；未授权/撤权/跨实例/跨受众不产生任何行或事件（I6）。
/// * 删除/撤回/纠正效果在开关 off/shadow 下仍执行；采集、写入、检索、整理只在
///   `pilot:<owner>:<ai>` 生效（shadow 由经历写入器只登记事件）。
/// * 事件账本只写 id/引用/元数据，正文只存 `content_cipher`（AES-GCM）。
/// * 删除以 `owner_delete_watermarks`/`owner_delete_tombstones`（kind=memory）
///   为准：记忆 id 墓碑 + `source:<domain>:<stableId>` 来源墓碑；旧备份恢复时由
///   `replayDeleteWatermarks` 套用。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'organism_events.dart';
import 'organism_memory_models.dart';
import 'organism_memory_switch.dart';

/// 写入一条记忆时附带的来源引用。
final class MemorySourceInput {
  const MemorySourceInput({
    required this.domain,
    required this.stableId,
    required this.revision,
    required this.evidence,
    required this.occurredAt,
    this.audience = 'owner_private',
  });

  final String domain;
  final String stableId;
  final int revision;
  final MemoryEvidence evidence;
  final DateTime occurredAt;
  final String audience;

  String get tombstoneKey => memorySourceTombstoneKey(domain, stableId);
}

/// 待写入的长期记忆。
final class MemoryDraft {
  const MemoryDraft({
    required this.id,
    required this.kind,
    required this.status,
    required this.evidence,
    required this.lossability,
    required this.salience,
    required this.content,
    required this.subjectKey,
    required this.sceneKey,
    required this.origin,
    required this.sources,
    this.validFrom,
    this.validUntil,
    this.supersedesId,
  });

  final String id;
  final MemoryKind kind;
  final OrganismMemoryStatus status;
  final MemoryEvidence evidence;
  final MemoryLossability lossability;
  final int salience;
  final String content;
  final String subjectKey;
  final String sceneKey;
  final String origin;
  final List<MemorySourceInput> sources;
  final DateTime? validFrom;
  final DateTime? validUntil;
  final String? supersedesId;
}

enum MemoryWriteStatus { written, duplicate, skipped, capacityFull }

/// 容量状态（满额可见；已确认项受保护）。
final class MemoryCapacity {
  const MemoryCapacity({
    required this.active,
    required this.pending,
    required this.confirmed,
    required this.limit,
  });

  final int active;
  final int pending;
  final int confirmed;
  final int limit;

  int get total => active + pending;
  bool get full => total >= limit;

  Map<String, Object?> toJson() => <String, Object?>{
    'active': active,
    'pending': pending,
    'confirmed': confirmed,
    'limit': limit,
    'full': full,
  };
}

/// 写入结果。
final class MemoryWriteOutcome {
  const MemoryWriteOutcome(
    this.status, {
    this.memory,
    this.reason,
    this.capacity,
    this.cleaned = 0,
  });

  final MemoryWriteStatus status;
  final LongTermMemory? memory;
  final String? reason;
  final MemoryCapacity? capacity;
  final int cleaned;

  bool get isWritten => status == MemoryWriteStatus.written;
  bool get isDuplicate => status == MemoryWriteStatus.duplicate;
  bool get isUsable => isWritten || isDuplicate;
}

/// 长期记忆存储。
final class OrganismMemoryStore {
  OrganismMemoryStore({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    OrganismMemorySwitch? config,
    OrganismEventStore? events,
    DeleteWatermarkStore? deletions,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       config = config ?? OrganismMemorySwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock),
       _deletions =
           deletions ?? DeleteWatermarkStore(database: database, clock: clock);

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final OrganismMemorySwitch config;
  final OrganismEventStore events;
  final DeleteWatermarkStore _deletions;

  static final RegExp _keyPattern = RegExp(r'^[A-Za-z0-9_:@#.\-]{1,180}$');

  DateTime get _now => _clock.now().toUtc();

  // -------------------------------------------------------------------------
  // 读：授权、实例、墓碑、容量
  // -------------------------------------------------------------------------

  /// 当前有效直连授权（enabled=1 且账号/归属/私聊关系完整）；无则 null。
  Future<({int revision, String? conversationId})?> activeGrant({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      '''
SELECT g.revision AS revision, g.conversation_id AS conversation_id
FROM owner_ai_direct_grants g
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
    return (
      revision: rows.single['revision'] as int? ?? 0,
      conversationId: rows.single['conversation_id'] as String?,
    );
  }

  Future<bool> instanceMatches({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? AND o.operator_id=?''',
      [aiProfileId, ownerId],
    );
    return rows.length == 1;
  }

  /// 读取删除墓碑：记忆 id 集合 + 来源墓碑键集合。
  Future<({Set<String> memoryIds, Set<String> sourceKeys})> tombstones({
    required String ownerId,
  }) async {
    final all = await _deletions.tombstonedIds(
      ownerId: ownerId,
      kind: DeleteWatermarkKind.memory,
    );
    final memoryIds = <String>{};
    final sourceKeys = <String>{};
    for (final id in all) {
      if (id.startsWith('source:')) {
        sourceKeys.add(id);
      } else {
        memoryIds.add(id);
      }
    }
    return (memoryIds: memoryIds, sourceKeys: sourceKeys);
  }

  Future<MemoryCapacity> capacity({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      '''SELECT status, evidence_level, COUNT(*) AS c FROM organism_memories
WHERE owner_id=? AND ai_profile_id=? AND status IN ('active','pending')
GROUP BY status, evidence_level''',
      [ownerId, aiProfileId],
    );
    var active = 0;
    var pending = 0;
    var confirmed = 0;
    for (final row in rows) {
      final count = row['c'] as int? ?? 0;
      if (row['status'] == 'active') active += count;
      if (row['status'] == 'pending') pending += count;
      if (row['evidence_level'] == MemoryEvidence.ownerConfirmed.wire) {
        confirmed += count;
      }
    }
    return MemoryCapacity(
      active: active,
      pending: pending,
      confirmed: confirmed,
      limit: memoryMaxLongTerm,
    );
  }

  // -------------------------------------------------------------------------
  // 读：实体、来源、事件与三载体投影
  // -------------------------------------------------------------------------

  Future<List<LongTermMemory>> loadMemories({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM organism_memories WHERE owner_id=? AND ai_profile_id=? '
      'ORDER BY created_at, id',
      [ownerId, aiProfileId],
    );
    return <LongTermMemory>[
      for (final row in rows)
        _fromRow(row, ownerId: ownerId, aiProfileId: aiProfileId),
    ];
  }

  Future<Map<String, List<MemorySourceRef>>> loadSources({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      '''SELECT s.* FROM organism_memory_sources s
JOIN organism_memories m ON m.id=s.memory_id
WHERE m.owner_id=? AND m.ai_profile_id=?
ORDER BY s.memory_id, s.source_domain, s.stable_source_id, s.source_revision''',
      [ownerId, aiProfileId],
    );
    final map = <String, List<MemorySourceRef>>{};
    for (final row in rows) {
      final ref = MemorySourceRef(
        memoryId: row['memory_id']! as String,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: row['source_domain']! as String,
        stableId: row['stable_source_id']! as String,
        revision: row['source_revision']! as int,
        evidence:
            MemoryEvidence.parse(row['evidence_level']) ??
            MemoryEvidence.hostDecision,
        audience: row['audience']! as String,
        authEpoch: row['auth_epoch']! as int,
        occurredAt:
            DateTime.tryParse(row['occurred_at']! as String)?.toUtc() ??
            DateTime.utc(1970),
        state: MemorySourceState.parse(row['state']) ?? MemorySourceState.valid,
      );
      (map[ref.memoryId] ??= <MemorySourceRef>[]).add(ref);
    }
    return map;
  }

  /// 三载体投影。非 pilot / 无有效授权 → 空载体；失败不外抛（调用方降级）。
  Future<MemoryCarriers> projectCarriers({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) return MemoryCarriers.empty;
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) return MemoryCarriers.empty;
    final now = _now;
    final memories = await loadMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final sources = await loadSources(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final ledgerEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final tombs = await tombstones(ownerId: ownerId);
    return projectMemoryCarriers(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      memories: memories,
      sourcesByMemory: sources,
      events: ledgerEvents,
      now: now,
      currentAuthEpoch: grant.revision,
      tombstonedMemoryIds: tombs.memoryIds,
      tombstonedSourceKeys: tombs.sourceKeys,
    );
  }

  // -------------------------------------------------------------------------
  // 写：通用写入
  // -------------------------------------------------------------------------

  /// 写入一条记忆（pilot + 有效授权 + 实例匹配才生效）。
  ///
  /// 幂等键 = 记忆 id；重复且内容一致 → duplicate；同键异内容 → conflict。
  /// 来源被墓碑 / 受众不是 owner_private / 满额 → `skipped`/`capacityFull`。
  Future<Result<MemoryWriteOutcome>> writeMemory({
    required String ownerId,
    required String aiProfileId,
    required MemoryDraft draft,
    bool enforceCapacity = true,
  }) async {
    if (!_validDraft(draft)) {
      return err(FailureCode.invalidArgument, 'Invalid memory draft');
    }
    if (!await instanceMatches(ownerId: ownerId, aiProfileId: aiProfileId)) {
      return Ok(
        const MemoryWriteOutcome(
          MemoryWriteStatus.skipped,
          reason: 'instance_mismatch',
        ),
      );
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(
        const MemoryWriteOutcome(
          MemoryWriteStatus.skipped,
          reason: 'switch_off',
        ),
      );
    }
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) {
      return Ok(
        const MemoryWriteOutcome(MemoryWriteStatus.skipped, reason: 'no_grant'),
      );
    }
    if (draft.status == OrganismMemoryStatus.active &&
        draft.sources.any((s) => s.audience != 'owner_private')) {
      return Ok(
        const MemoryWriteOutcome(
          MemoryWriteStatus.skipped,
          reason: 'audience_not_allowed',
        ),
      );
    }
    final result = await _database.transaction((tx) async {
      final tombs = await _tombstonesInTx(tx, ownerId);
      if (tombs.memoryIds.contains(draft.id) ||
          draft.sources.any((s) => tombs.sourceKeys.contains(s.tombstoneKey))) {
        return Ok(
          const MemoryWriteOutcome(
            MemoryWriteStatus.skipped,
            reason: 'source_forgotten',
          ),
        );
      }
      final existing = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        draft.id,
      );
      if (existing != null) {
        final same =
            existing['kind'] == draft.kind.wire &&
            existing['status'] == draft.status.wire &&
            _open(
                  existing['content_cipher']! as String,
                  ownerId,
                  aiProfileId,
                  draft.id,
                ) ==
                draft.content &&
            existing['subject_key'] == draft.subjectKey &&
            existing['scene_key'] == draft.sceneKey &&
            existing['evidence_level'] == draft.evidence.wire;
        if (!same) {
          return err<MemoryWriteOutcome>(
            FailureCode.conflict,
            'Memory id already exists with different content',
          );
        }
        return Ok(
          MemoryWriteOutcome(
            MemoryWriteStatus.duplicate,
            memory: _fromRow(
              existing,
              ownerId: ownerId,
              aiProfileId: aiProfileId,
            ),
          ),
        );
      }
      final capacity = await _capacityInTx(tx, ownerId, aiProfileId);
      if (enforceCapacity &&
          (draft.status == OrganismMemoryStatus.active ||
              draft.status == OrganismMemoryStatus.pending) &&
          capacity.full) {
        return Ok(
          MemoryWriteOutcome(
            MemoryWriteStatus.capacityFull,
            reason: 'capacity_full',
            capacity: capacity,
          ),
        );
      }
      final memory = await _insertMemoryInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        draft: draft,
        authEpoch: grant.revision,
        eventDomain: draft.kind == MemoryKind.experience
            ? 'experience'
            : 'memory',
        eventKind: switch ((draft.kind, draft.status)) {
          (MemoryKind.experience, OrganismMemoryStatus.pending) =>
            'experience.proposed',
          (MemoryKind.experience, _) => 'experience.archived',
          (_, OrganismMemoryStatus.pending) => 'memory.proposed',
          (_, _) => 'memory.written',
        },
      );
      return Ok(MemoryWriteOutcome(MemoryWriteStatus.written, memory: memory));
    });
    return result;
  }

  /// 主人确认一条 pending 候选：转为 active、证据升为 owner_confirmed、显著度提高。
  Future<Result<MemoryWriteOutcome>> confirmMemory({
    required String ownerId,
    required String aiProfileId,
    required String memoryId,
  }) async {
    if (!_validKey(memoryId)) {
      return err(FailureCode.invalidArgument, 'Invalid memory id');
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(
        const MemoryWriteOutcome(
          MemoryWriteStatus.skipped,
          reason: 'switch_off',
        ),
      );
    }
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) {
      return Ok(
        const MemoryWriteOutcome(MemoryWriteStatus.skipped, reason: 'no_grant'),
      );
    }
    return _database.transaction((tx) async {
      final tombs = await _tombstonesInTx(tx, ownerId);
      if (tombs.memoryIds.contains(memoryId)) {
        return err<MemoryWriteOutcome>(
          FailureCode.notFound,
          'Memory not found',
        );
      }
      final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, memoryId);
      if (row == null) {
        return err<MemoryWriteOutcome>(
          FailureCode.notFound,
          'Memory not found',
        );
      }
      final status = OrganismMemoryStatus.parse(row['status']);
      if (status == OrganismMemoryStatus.active &&
          row['evidence_level'] == MemoryEvidence.ownerConfirmed.wire) {
        return Ok(
          MemoryWriteOutcome(
            MemoryWriteStatus.duplicate,
            memory: _fromRow(row, ownerId: ownerId, aiProfileId: aiProfileId),
          ),
        );
      }
      if (status != OrganismMemoryStatus.pending) {
        return err<MemoryWriteOutcome>(
          FailureCode.conflict,
          'Only pending memories can be confirmed',
        );
      }
      final now = _now.toIso8601String();
      final salience = ((row['salience'] as int? ?? 0) < 5)
          ? 5
          : (row['salience'] as int? ?? 5);
      await tx.execute(
        '''UPDATE organism_memories SET status='active',
evidence_level=?, salience=?, updated_at=?, revision=revision+1
WHERE owner_id=? AND ai_profile_id=? AND id=?''',
        [
          MemoryEvidence.ownerConfirmed.wire,
          salience,
          now,
          ownerId,
          aiProfileId,
          memoryId,
        ],
      );
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: 'memory:confirm:$memoryId',
        kind: 'memory.confirmed',
        authEpoch: grant.revision,
        payload: <String, Object?>{'memoryId': memoryId},
      );
      final updated = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        memoryId,
      );
      return Ok(
        MemoryWriteOutcome(
          MemoryWriteStatus.written,
          memory: _fromRow(
            updated!,
            ownerId: ownerId,
            aiProfileId: aiProfileId,
          ),
        ),
      );
    });
  }

  /// 主人拒绝一条 pending 候选（内容清除，保留 rejected 行；不进入当前事实）。
  Future<Result<MemoryWriteOutcome>> rejectMemory({
    required String ownerId,
    required String aiProfileId,
    required String memoryId,
  }) async {
    if (!_validKey(memoryId)) {
      return err(FailureCode.invalidArgument, 'Invalid memory id');
    }
    return _database.transaction((tx) async {
      final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, memoryId);
      if (row == null) {
        return err<MemoryWriteOutcome>(
          FailureCode.notFound,
          'Memory not found',
        );
      }
      final status = OrganismMemoryStatus.parse(row['status']);
      if (status == OrganismMemoryStatus.rejected) {
        return Ok(
          MemoryWriteOutcome(
            MemoryWriteStatus.duplicate,
            memory: _fromRow(row, ownerId: ownerId, aiProfileId: aiProfileId),
          ),
        );
      }
      if (status != OrganismMemoryStatus.pending) {
        return err<MemoryWriteOutcome>(
          FailureCode.conflict,
          'Only pending memories can be rejected',
        );
      }
      await tx.execute(
        '''UPDATE organism_memories SET status='rejected', content_cipher=?,
updated_at=?, revision=revision+1 WHERE owner_id=? AND ai_profile_id=? AND id=?''',
        [
          _seal('', ownerId, aiProfileId, memoryId),
          _now.toIso8601String(),
          ownerId,
          aiProfileId,
          memoryId,
        ],
      );
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: 'memory:reject:$memoryId',
        kind: 'memory.rejected',
        authEpoch: await _epochInTx(tx, ownerId, aiProfileId),
        payload: <String, Object?>{'memoryId': memoryId},
      );
      final updated = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        memoryId,
      );
      return Ok(
        MemoryWriteOutcome(
          MemoryWriteStatus.written,
          memory: _fromRow(
            updated!,
            ownerId: ownerId,
            aiProfileId: aiProfileId,
          ),
        ),
      );
    });
  }

  /// 纠正：旧记忆 → superseded（保留审计、退出当前事实），写入新版本并记事件。
  /// 旧结论/旧称呼立刻退出当前事实；旧版本不再被检索、整理或重复提及复活。
  Future<Result<MemoryWriteOutcome>> correctMemory({
    required String ownerId,
    required String aiProfileId,
    required String oldMemoryId,
    required MemoryDraft replacement,
    required String requestKey,
  }) async {
    if (!_validKey(oldMemoryId) ||
        !_validKey(requestKey) ||
        !_validDraft(replacement) ||
        replacement.id == oldMemoryId) {
      return err(FailureCode.invalidArgument, 'Invalid correction');
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(
        const MemoryWriteOutcome(
          MemoryWriteStatus.skipped,
          reason: 'switch_off',
        ),
      );
    }
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) {
      return Ok(
        const MemoryWriteOutcome(MemoryWriteStatus.skipped, reason: 'no_grant'),
      );
    }
    return _database.transaction((tx) async {
      final tombs = await _tombstonesInTx(tx, ownerId);
      if (tombs.memoryIds.contains(oldMemoryId) ||
          tombs.memoryIds.contains(replacement.id) ||
          replacement.sources.any(
            (s) => tombs.sourceKeys.contains(s.tombstoneKey),
          )) {
        return err<MemoryWriteOutcome>(
          FailureCode.notFound,
          'Memory not found',
        );
      }
      final old = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        oldMemoryId,
      );
      if (old == null) {
        return err<MemoryWriteOutcome>(
          FailureCode.notFound,
          'Memory not found',
        );
      }
      final oldStatus = OrganismMemoryStatus.parse(old['status']);
      if (oldStatus != OrganismMemoryStatus.active &&
          oldStatus != OrganismMemoryStatus.pending) {
        return err<MemoryWriteOutcome>(
          FailureCode.conflict,
          'Only current memories can be corrected',
        );
      }
      final existing = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        replacement.id,
      );
      if (existing != null) {
        return Ok(
          MemoryWriteOutcome(
            MemoryWriteStatus.duplicate,
            memory: _fromRow(
              existing,
              ownerId: ownerId,
              aiProfileId: aiProfileId,
            ),
          ),
        );
      }
      final now = _now.toIso8601String();
      await tx.execute(
        '''UPDATE organism_memories SET status='superseded', updated_at=?,
revision=revision+1 WHERE owner_id=? AND ai_profile_id=? AND id=?''',
        [now, ownerId, aiProfileId, oldMemoryId],
      );
      final memory = await _insertMemoryInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        draft: replacement,
        authEpoch: grant.revision,
        eventDomain: 'memory',
        eventKind: 'memory.corrected',
        stableEventId: 'memory:correct:$oldMemoryId:$requestKey',
        eventPayload: <String, Object?>{
          'oldMemoryId': oldMemoryId,
          'newMemoryId': replacement.id,
        },
      );
      await _invalidateConsolidationsInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        memoryIds: <String>{oldMemoryId},
        sourceKeys: const <String>{},
        invalidate: true,
      );
      return Ok(MemoryWriteOutcome(MemoryWriteStatus.written, memory: memory));
    });
  }

  /// 撤回单一来源（消息撤回/来源失效）：仍有有效来源→保持 active；无有效来源→
  /// retired；引用它的整理版本失效；按剩余有效证据重算。开关 off 也执行。
  Future<Result<int>> withdrawSource({
    required String ownerId,
    required String aiProfileId,
    required String domain,
    required String stableId,
    required String reason,
  }) async {
    if (domain.isEmpty || stableId.isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid source');
    }
    if (!await instanceMatches(ownerId: ownerId, aiProfileId: aiProfileId)) {
      return Ok(0);
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''SELECT s.memory_id AS memory_id FROM organism_memory_sources s
JOIN organism_memories m ON m.id=s.memory_id
WHERE m.owner_id=? AND m.ai_profile_id=? AND s.source_domain=? AND s.stable_source_id=?
  AND s.state='valid' AND m.status IN ('active','pending')''',
        [ownerId, aiProfileId, domain, stableId],
      );
      final affected = <String>[
        for (final row in rows) row['memory_id']! as String,
      ];
      if (affected.isEmpty) return Ok(0);
      await tx.execute(
        '''UPDATE organism_memory_sources SET state='withdrawn'
WHERE source_domain=? AND stable_source_id=? AND memory_id IN (
  SELECT id FROM organism_memories WHERE owner_id=? AND ai_profile_id=?)''',
        [domain, stableId, ownerId, aiProfileId],
      );
      final grant = await _grantInTx(tx, ownerId, aiProfileId);
      final currentEpoch = grant?.revision;
      final tombs = await _tombstonesInTx(tx, ownerId);
      final retired = <String>[];
      final now = _now.toIso8601String();
      for (final memoryId in affected) {
        final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, memoryId);
        if (row == null) continue;
        final status = OrganismMemoryStatus.parse(row['status']);
        if (status == OrganismMemoryStatus.deleted ||
            status == OrganismMemoryStatus.superseded) {
          continue;
        }
        final sourceRows = await tx.query(
          'SELECT * FROM organism_memory_sources WHERE memory_id=?',
          [memoryId],
        );
        final hasValid =
            currentEpoch != null &&
            sourceRows.any(
              (s) =>
                  s['state'] == 'valid' &&
                  s['audience'] == 'owner_private' &&
                  s['auth_epoch'] == currentEpoch &&
                  !tombs.sourceKeys.contains(
                    memorySourceTombstoneKey(
                      s['source_domain']! as String,
                      s['stable_source_id']! as String,
                    ),
                  ),
            );
        if (!hasValid) {
          await tx.execute(
            '''UPDATE organism_memories SET status='retired', updated_at=?,
revision=revision+1 WHERE owner_id=? AND ai_profile_id=? AND id=?''',
            [now, ownerId, aiProfileId, memoryId],
          );
          retired.add(memoryId);
        }
      }
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: 'memory:withdraw:$domain:$stableId',
        kind: 'memory.source_withdrawn',
        authEpoch: currentEpoch ?? 0,
        payload: <String, Object?>{
          'domain': domain,
          'stableId': stableId,
          'reason': reason,
          'affected': affected,
          'retired': retired,
        },
      );
      await _invalidateConsolidationsInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        memoryIds: affected.toSet(),
        sourceKeys: <String>{memorySourceKey(domain, stableId)},
        invalidate: true,
      );
      return Ok(affected.length);
    });
  }

  /// “别记”/删除单条记忆：清正文、删来源、写墓碑与水位、删检索日志引用、
  /// 失效整理版本、记事件。开关 off 也执行。幂等。
  Future<Result<bool>> forgetMemory({
    required String ownerId,
    required String aiProfileId,
    required String memoryId,
    required String reason,
  }) async {
    if (!_validKey(memoryId)) {
      return err(FailureCode.invalidArgument, 'Invalid memory id');
    }
    if (!await instanceMatches(ownerId: ownerId, aiProfileId: aiProfileId)) {
      return Ok(false);
    }
    return _database.transaction((tx) async {
      final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, memoryId);
      final seq = (await _watermarkInTx(tx, ownerId)) + 1;
      await _deletions.recordDeletionInTx(
        tx,
        ownerId: ownerId,
        scopeKey: 'organism_memory',
        kind: DeleteWatermarkKind.memory,
        itemId: memoryId,
        sequence: seq,
      );
      if (row != null && row['status'] != OrganismMemoryStatus.deleted.wire) {
        await tx.execute(
          '''UPDATE organism_memories SET status='deleted', content_cipher=?,
updated_at=?, revision=revision+1 WHERE owner_id=? AND ai_profile_id=? AND id=?''',
          [
            _seal('', ownerId, aiProfileId, memoryId),
            _now.toIso8601String(),
            ownerId,
            aiProfileId,
            memoryId,
          ],
        );
        await tx.execute(
          'DELETE FROM organism_memory_sources WHERE memory_id=?',
          [memoryId],
        );
      }
      await _purgeDerivedInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        memoryIds: <String>{memoryId},
      );
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: 'memory:forget:$memoryId',
        kind: 'memory.forgotten',
        authEpoch: await _epochInTx(tx, ownerId, aiProfileId),
        payload: <String, Object?>{'memoryId': memoryId, 'reason': reason},
      );
      return Ok(true);
    });
  }

  /// “别记”某个来源：删除所有引用该来源的记忆，并写来源墓碑阻止从旧事件/
  /// 旧备份重建；同时使引用它的整理版本失效、关系状态不再认它。开关 off 也执行。
  Future<Result<List<String>>> forgetBySource({
    required String ownerId,
    required String aiProfileId,
    required String domain,
    required String stableId,
    required String reason,
  }) async {
    if (domain.isEmpty || stableId.isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid source');
    }
    if (!await instanceMatches(ownerId: ownerId, aiProfileId: aiProfileId)) {
      return Ok(const <String>[]);
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''SELECT DISTINCT s.memory_id AS memory_id FROM organism_memory_sources s
JOIN organism_memories m ON m.id=s.memory_id
WHERE m.owner_id=? AND m.ai_profile_id=? AND s.source_domain=? AND s.stable_source_id=?''',
        [ownerId, aiProfileId, domain, stableId],
      );
      final memoryIds = <String>[
        for (final row in rows)
          if (row['memory_id'] is String) row['memory_id']! as String,
      ];
      final sourceKey = memorySourceTombstoneKey(domain, stableId);
      final seq = (await _watermarkInTx(tx, ownerId)) + 1;
      await _deletions.recordDeletionsInTx(
        tx,
        ownerId: ownerId,
        scopeKey: 'organism_memory',
        kind: DeleteWatermarkKind.memory,
        items: <String, int>{
          for (final id in memoryIds) id: seq,
          sourceKey: seq,
        },
      );
      final now = _now.toIso8601String();
      for (final memoryId in memoryIds) {
        await tx.execute(
          '''UPDATE organism_memories SET status='deleted', content_cipher=?,
updated_at=?, revision=revision+1
WHERE owner_id=? AND ai_profile_id=? AND id=? AND status!='deleted' ''',
          [
            _seal('', ownerId, aiProfileId, memoryId),
            now,
            ownerId,
            aiProfileId,
            memoryId,
          ],
        );
        await tx.execute(
          'DELETE FROM organism_memory_sources WHERE memory_id=?',
          [memoryId],
        );
      }
      await _purgeDerivedInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        memoryIds: memoryIds.toSet(),
        sourceKeys: <String>{memorySourceKey(domain, stableId)},
      );
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: 'memory:forget-source:$domain:$stableId',
        kind: 'memory.forgotten',
        authEpoch: await _epochInTx(tx, ownerId, aiProfileId),
        payload: <String, Object?>{
          'domain': domain,
          'stableId': stableId,
          'memoryIds': memoryIds,
          'reason': reason,
        },
      );
      return Ok(memoryIds);
    });
  }

  /// 显式直接命中且确有用途时的有限强化（+1 可访问性，封顶）。
  /// 检索/预览/重试/日记复述不得调用本方法。requestKey 幂等。
  Future<Result<LongTermMemory?>> markDirectlyUsed({
    required String ownerId,
    required String aiProfileId,
    required String memoryId,
    required String requestKey,
  }) async {
    if (!_validKey(memoryId) || !_validKey(requestKey)) {
      return err(FailureCode.invalidArgument, 'Invalid use');
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(null);
    }
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) return Ok(null);
    return _database.transaction((tx) async {
      final eventKey = 'memory:use:$memoryId:$requestKey';
      final already = await tx.query(
        '''SELECT 1 FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='memory' AND stable_source_id=? AND source_revision=1 LIMIT 1''',
        [ownerId, aiProfileId, eventKey],
      );
      final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, memoryId);
      if (row == null) {
        return err<LongTermMemory?>(FailureCode.notFound, 'Memory not found');
      }
      if (already.isNotEmpty) {
        return Ok(_fromRow(row, ownerId: ownerId, aiProfileId: aiProfileId));
      }
      if (row['status'] != OrganismMemoryStatus.active.wire) {
        return err<LongTermMemory?>(
          FailureCode.conflict,
          'Memory is not active',
        );
      }
      final count = row['direct_use_count'] as int? ?? 0;
      if (count >= memoryMaxDirectUseBoost) {
        return Ok(_fromRow(row, ownerId: ownerId, aiProfileId: aiProfileId));
      }
      final salience = row['salience'] as int? ?? 0;
      final nextSalience = salience >= 10 ? 10 : salience + 1;
      final now = _now.toIso8601String();
      await tx.execute(
        '''UPDATE organism_memories SET direct_use_count=?, last_direct_use_at=?,
salience=?, updated_at=?, revision=revision+1
WHERE owner_id=? AND ai_profile_id=? AND id=?''',
        [count + 1, now, nextSalience, now, ownerId, aiProfileId, memoryId],
      );
      await _recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        domain: 'memory',
        stableId: eventKey,
        kind: 'memory.reinforced',
        authEpoch: grant.revision,
        payload: <String, Object?>{
          'memoryId': memoryId,
          'requestKey': requestKey,
          'directUseCount': count + 1,
          'salience': nextSalience,
        },
      );
      final updated = await _selectMemoryInTx(
        tx,
        ownerId,
        aiProfileId,
        memoryId,
      );
      return Ok(_fromRow(updated!, ownerId: ownerId, aiProfileId: aiProfileId));
    });
  }

  /// 关系状态（当前怎样，会被覆盖）：只写 `memory.relationship_updated` 事件；
  /// 最新事件生效，旧值不保留；来源被删除/撤回后关系状态未知、不回退旧称呼。
  Future<Result<void>> setRelationshipState({
    required String ownerId,
    required String aiProfileId,
    String? addressTerm,
    String? relationPosition,
    required String sourceDomain,
    required String sourceStableId,
    int sourceRevision = 1,
  }) async {
    if (sourceDomain.isEmpty || sourceStableId.isEmpty) {
      return err(FailureCode.invalidArgument, 'Invalid relationship source');
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(null);
    }
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) return Ok(null);
    final tombs = await tombstones(ownerId: ownerId);
    if (tombs.sourceKeys.contains(
      memorySourceTombstoneKey(sourceDomain, sourceStableId),
    )) {
      return Ok(null);
    }
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'memory',
      stableSourceId:
          'memory:relationship:$sourceDomain:$sourceStableId@$sourceRevision',
      sourceRevision: 1,
      kind: 'memory.relationship_updated',
      occurredAt: _now,
      evidenceLevel: MemoryEvidence.ownerAction.wire,
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: sourceStableId,
      payload: <String, Object?>{
        'addressTerm': addressTerm,
        'relationPosition': relationPosition,
        'sourceDomain': sourceDomain,
        'sourceStableId': sourceStableId,
        'sourceRevision': sourceRevision,
      },
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(null);
  }

  /// 清理重复/过期候选（不动已确认/active 项），为满额腾位。pilot 才执行。
  Future<int> cleanupCandidates({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismMemoryMode.pilot) return 0;
    final grant = await activeGrant(ownerId: ownerId, aiProfileId: aiProfileId);
    if (grant == null) return 0;
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''SELECT * FROM organism_memories WHERE owner_id=? AND ai_profile_id=?
AND status='pending' ORDER BY created_at DESC, id DESC''',
        [ownerId, aiProfileId],
      );
      final now = _now;
      final seen = <String>{};
      var cleaned = 0;
      for (final row in rows) {
        final memory = _fromRow(
          row,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
        );
        final createdAt =
            DateTime.tryParse(row['created_at']! as String)?.toUtc() ??
            DateTime.utc(1970);
        final expired = now.difference(createdAt) > const Duration(days: 7);
        final key =
            '${memory.kind.wire}|${memory.subjectKey}|${memory.sceneKey}|${memory.content}';
        final duplicate = !seen.add(key);
        if (!expired && !duplicate) continue;
        await tx.execute(
          '''UPDATE organism_memories SET status='rejected', content_cipher=?,
updated_at=?, revision=revision+1 WHERE owner_id=? AND ai_profile_id=? AND id=?''',
          [
            _seal('', ownerId, aiProfileId, memory.id),
            now.toIso8601String(),
            ownerId,
            aiProfileId,
            memory.id,
          ],
        );
        await _recordEventInTx(
          tx,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          domain: 'memory',
          stableId: 'memory:cleanup:${memory.id}',
          kind: 'memory.candidate_cleaned',
          authEpoch: grant.revision,
          payload: <String, Object?>{
            'memoryId': memory.id,
            'reason': expired ? 'expired' : 'duplicate',
          },
        );
        cleaned++;
      }
      return cleaned;
    });
  }

  // -------------------------------------------------------------------------
  // 内部：行读写、事件、墓碑与派生清理
  // -------------------------------------------------------------------------

  bool _validKey(String value) => _keyPattern.hasMatch(value);

  bool _validDraft(MemoryDraft draft) {
    if (!_validKey(draft.id)) return false;
    if (draft.content.trim().isEmpty) return false;
    if (draft.content.length > 1024) return false;
    if (draft.subjectKey.trim().isEmpty || draft.sceneKey.trim().isEmpty) {
      return false;
    }
    if (draft.origin.trim().isEmpty) return false;
    if (draft.sources.isEmpty) return false;
    for (final source in draft.sources) {
      if (source.domain.trim().isEmpty || source.stableId.trim().isEmpty) {
        return false;
      }
      if (source.revision < 0) return false;
    }
    return true;
  }

  String _seal(String content, String ownerId, String aiProfileId, String id) =>
      _cipher.encrypt(
        content,
        aad: 'organism_memory:$ownerId:$aiProfileId:$id',
      );

  String _open(String sealed, String ownerId, String aiProfileId, String id) {
    final opened = _cipher.decrypt(
      sealed,
      aad: 'organism_memory:$ownerId:$aiProfileId:$id',
    );
    return opened.valueOrNull ?? '';
  }

  LongTermMemory _fromRow(
    Map<String, Object?> row, {
    required String ownerId,
    required String aiProfileId,
  }) {
    final id = row['id']! as String;
    return LongTermMemory(
      id: id,
      ownerId: row['owner_id']! as String,
      aiProfileId: row['ai_profile_id']! as String,
      kind: MemoryKind.parse(row['kind']) ?? MemoryKind.fact,
      status:
          OrganismMemoryStatus.parse(row['status']) ??
          OrganismMemoryStatus.deleted,
      evidence:
          MemoryEvidence.parse(row['evidence_level']) ??
          MemoryEvidence.modelClaim,
      lossability:
          MemoryLossability.parse(row['lossability']) ??
          MemoryLossability.durable,
      salience: row['salience'] as int? ?? 0,
      content: _open(
        row['content_cipher']! as String,
        row['owner_id']! as String,
        row['ai_profile_id']! as String,
        id,
      ),
      subjectKey: row['subject_key']! as String,
      sceneKey: row['scene_key']! as String,
      origin: row['origin']! as String,
      revision: row['revision'] as int? ?? 1,
      authEpoch: row['auth_epoch'] as int? ?? 0,
      createdAt:
          DateTime.tryParse(row['created_at']! as String)?.toUtc() ??
          DateTime.utc(1970),
      updatedAt:
          DateTime.tryParse(row['updated_at']! as String)?.toUtc() ??
          DateTime.utc(1970),
      validFrom: DateTime.tryParse(row['valid_from'] as String? ?? '')?.toUtc(),
      validUntil: DateTime.tryParse(
        row['valid_until'] as String? ?? '',
      )?.toUtc(),
      supersedesId: row['supersedes_id'] as String?,
      lastDirectUseAt: DateTime.tryParse(
        row['last_direct_use_at'] as String? ?? '',
      )?.toUtc(),
      directUseCount: row['direct_use_count'] as int? ?? 0,
    );
  }

  Future<Map<String, Object?>?> _selectMemoryInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    String id,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM organism_memories WHERE owner_id=? AND ai_profile_id=? AND id=?',
      [ownerId, aiProfileId, id],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<MemoryCapacity> _capacityInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      '''SELECT status, evidence_level, COUNT(*) AS c FROM organism_memories
WHERE owner_id=? AND ai_profile_id=? AND status IN ('active','pending')
GROUP BY status, evidence_level''',
      [ownerId, aiProfileId],
    );
    var active = 0;
    var pending = 0;
    var confirmed = 0;
    for (final row in rows) {
      final count = row['c'] as int? ?? 0;
      if (row['status'] == 'active') active += count;
      if (row['status'] == 'pending') pending += count;
      if (row['evidence_level'] == MemoryEvidence.ownerConfirmed.wire) {
        confirmed += count;
      }
    }
    return MemoryCapacity(
      active: active,
      pending: pending,
      confirmed: confirmed,
      limit: memoryMaxLongTerm,
    );
  }

  Future<LongTermMemory> _insertMemoryInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required MemoryDraft draft,
    required int authEpoch,
    required String eventDomain,
    required String eventKind,
    String? stableEventId,
    Map<String, Object?> eventPayload = const <String, Object?>{},
  }) async {
    final now = _now.toIso8601String();
    final created = _now;
    await tx.execute(
      '''INSERT INTO organism_memories
(id, owner_id, ai_profile_id, kind, status, evidence_level, lossability,
 salience, content_cipher, subject_key, scene_key, valid_from, valid_until,
 origin, supersedes_id, revision, auth_epoch, created_at, updated_at,
 last_direct_use_at, direct_use_count)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, NULL, 0)''',
      [
        draft.id,
        ownerId,
        aiProfileId,
        draft.kind.wire,
        draft.status.wire,
        draft.evidence.wire,
        draft.lossability.wire,
        draft.salience,
        _seal(draft.content, ownerId, aiProfileId, draft.id),
        draft.subjectKey,
        draft.sceneKey,
        draft.validFrom?.toUtc().toIso8601String(),
        draft.validUntil?.toUtc().toIso8601String(),
        draft.origin,
        draft.supersedesId,
        authEpoch,
        created.toIso8601String(),
        now,
      ],
    );
    for (final source in draft.sources) {
      await tx.execute(
        '''INSERT INTO organism_memory_sources
(memory_id, source_domain, stable_source_id, source_revision, evidence_level,
 audience, auth_epoch, occurred_at, state)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'valid')''',
        [
          draft.id,
          source.domain,
          source.stableId,
          source.revision,
          source.evidence.wire,
          source.audience,
          authEpoch,
          source.occurredAt.toUtc().toIso8601String(),
        ],
      );
    }
    await _recordEventInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      domain: eventDomain,
      stableId: stableEventId ?? '$eventDomain:${draft.id}',
      kind: eventKind,
      authEpoch: authEpoch,
      payload: <String, Object?>{
        'memoryId': draft.id,
        'memoryKind': draft.kind.wire,
        'status': draft.status.wire,
        'evidence': draft.evidence.wire,
        'lossability': draft.lossability.wire,
        'salience': draft.salience,
        'subjectKey': draft.subjectKey,
        'sceneKey': draft.sceneKey,
        'origin': draft.origin,
        'supersedesId': draft.supersedesId,
        'sources': <Object?>[
          for (final source in draft.sources)
            <String, Object?>{
              'domain': source.domain,
              'stableId': source.stableId,
              'revision': source.revision,
            },
        ],
        ...eventPayload,
      },
    );
    final row = await _selectMemoryInTx(tx, ownerId, aiProfileId, draft.id);
    return _fromRow(row!, ownerId: ownerId, aiProfileId: aiProfileId);
  }

  Future<void> _recordEventInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required String domain,
    required String stableId,
    required String kind,
    required int authEpoch,
    required Map<String, Object?> payload,
  }) async {
    final result = await events.recordEventInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: domain,
      stableSourceId: stableId,
      sourceRevision: 1,
      kind: kind,
      occurredAt: _now,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: authEpoch,
      payload: payload,
    );
    if (result.isErr) {
      throw StateError(
        'Organism memory event conflict: ${result.failureOrNull!.message}',
      );
    }
  }

  Future<({Set<String> memoryIds, Set<String> sourceKeys})> _tombstonesInTx(
    Tx tx,
    String ownerId,
  ) async {
    final ids = await deleteWatermarkTombstonedIdsInTx(
      tx,
      ownerId: ownerId,
      kind: DeleteWatermarkKind.memory,
    );
    final memoryIds = <String>{};
    final sourceKeys = <String>{};
    for (final id in ids) {
      if (id.startsWith('source:')) {
        sourceKeys.add(id);
      } else {
        memoryIds.add(id);
      }
    }
    return (memoryIds: memoryIds, sourceKeys: sourceKeys);
  }

  Future<int> _watermarkInTx(Tx tx, String ownerId) async {
    final rows = await tx.query(
      'SELECT sequence FROM owner_delete_watermarks WHERE owner_id=? AND scope_key=? AND kind=?',
      [ownerId, 'organism_memory', DeleteWatermarkKind.memory.name],
    );
    return rows.isEmpty ? 0 : (rows.single['sequence'] as int? ?? 0);
  }

  Future<({int revision, String? conversationId})?> _grantInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      '''
SELECT g.revision AS revision, g.conversation_id AS conversation_id
FROM owner_ai_direct_grants g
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
    return (
      revision: rows.single['revision'] as int? ?? 0,
      conversationId: rows.single['conversation_id'] as String?,
    );
  }

  Future<int> _epochInTx(Tx tx, String ownerId, String aiProfileId) async {
    final grant = await _grantInTx(tx, ownerId, aiProfileId);
    return grant?.revision ?? 0;
  }

  /// 删除/别记后的派生清理：检索日志引用、整理版本引用。
  Future<void> _purgeDerivedInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required Set<String> memoryIds,
    Set<String> sourceKeys = const <String>{},
  }) async {
    final logRows = await tx.query(
      'SELECT id, injected_ids FROM organism_memory_retrieval_log WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    );
    for (final row in logRows) {
      final raw = row['injected_ids'] as String? ?? '[]';
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        decoded = null;
      }
      final ids = decoded is List
          ? <String>[
              for (final item in decoded)
                if (item is String) item,
            ]
          : const <String>[];
      if (ids.any(memoryIds.contains)) {
        await tx.execute(
          'DELETE FROM organism_memory_retrieval_log WHERE id=?',
          [row['id']],
        );
      }
    }
    await _invalidateConsolidationsInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      memoryIds: memoryIds,
      sourceKeys: sourceKeys,
      invalidate: true,
    );
  }

  /// 使引用被纠正/撤回/删除记忆或来源的已校验整理版本失效（保留审计）。
  Future<void> _invalidateConsolidationsInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required Set<String> memoryIds,
    required Set<String> sourceKeys,
    bool invalidate = false,
  }) async {
    final rows = await tx.query(
      '''SELECT id, claims_json, sources_json FROM organism_memory_consolidations
WHERE owner_id=? AND ai_profile_id=? AND status='validated' ''',
      [ownerId, aiProfileId],
    );
    for (final row in rows) {
      final claims = row['claims_json'] as String? ?? '';
      final sources = row['sources_json'] as String? ?? '';
      final hitMemory = memoryIds.any(
        (id) => claims.contains('"$id"') || sources.contains('"$id"'),
      );
      final hitSource = sourceKeys.any(sources.contains);
      if (invalidate && (hitMemory || hitSource)) {
        await tx.execute(
          "UPDATE organism_memory_consolidations SET status='invalidated' WHERE id=?",
          [row['id']],
        );
      }
    }
  }
}
