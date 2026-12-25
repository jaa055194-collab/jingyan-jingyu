/// PR-3A：经历写入（PR-1 约定追问、PR-2 世界动作回执、L0 在场归档）。
///
/// * 只有权威事实进入经历：约定追问以 `organism_commitment_followups.message_id`
///   非空（与可见消息同事务写入 = 实际发出）为准；世界动作只有 completed + rev5 +
///   host_receipt 才产生“完成”经历，failed/unknown 保留“未完成/结果未知”，
///   planned/in_progress 不产生完成事实。
/// * 自动归档仅限低敏、可证实、只涉及她自己的经历（self-only）；主人画像、第三人、
///   跨场景、高影响推断只能走 [proposeCandidate]（pending 待主人确认）。
/// * 开关：off 零事件零记忆；shadow 只登记 `experience.observed` 事件（仅引用/元数据），
///   不写正式记忆；pilot 才写长期记忆。全部路径先做 I6 授权/实例/受众/来源墓碑检查。
/// * 幂等：同一事实重复同步不新增行；来源墓碑阻止“别记”后从旧事件重建。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../context/world_action_events.dart';
import 'organism_events.dart';
import 'organism_memory_models.dart';
import 'organism_memory_store.dart';
import 'organism_memory_switch.dart';
import 'world_action_projection.dart';

/// 经历同步结果（计数用于可观察验收与幂等断言）。
final class ExperienceSyncOutcome {
  const ExperienceSyncOutcome({
    this.observedEvents = 0,
    this.archived = 0,
    this.duplicates = 0,
    this.skippedForgotten = 0,
    this.capacityFull = 0,
    this.cleaned = 0,
    this.capacity,
    this.reason,
  });

  final int observedEvents;
  final int archived;
  final int duplicates;
  final int skippedForgotten;
  final int capacityFull;
  final int cleaned;
  final MemoryCapacity? capacity;
  final String? reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'observedEvents': observedEvents,
    'archived': archived,
    'duplicates': duplicates,
    'skippedForgotten': skippedForgotten,
    'capacityFull': capacityFull,
    'cleaned': cleaned,
    'capacity': capacity?.toJson(),
    'reason': reason,
  };
}

/// L0（闲暇）结果：可空、可让位。
final class L0Outcome {
  const L0Outcome({
    this.yielded = false,
    this.archived = 0,
    this.duplicates = 0,
    this.capacityFull = 0,
    this.cleaned = 0,
    this.capacity,
    this.reason,
  });

  final bool yielded;
  final int archived;
  final int duplicates;
  final int capacityFull;
  final int cleaned;
  final MemoryCapacity? capacity;
  final String? reason;

  bool get isEmpty =>
      !yielded && archived == 0 && duplicates == 0 && capacityFull == 0;
}

/// 经历写入器。
final class OrganismExperienceWriter {
  OrganismExperienceWriter({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    OrganismMemorySwitch? config,
    OrganismMemoryStore? store,
    OrganismEventStore? events,
  }) : _database = database,
       _clock = clock,
       config = config ?? OrganismMemorySwitch.off,
       store =
           store ??
           OrganismMemoryStore(
             database: database,
             cipher: cipher,
             clock: clock,
             config: config ?? OrganismMemorySwitch.off,
           ),
       events = events ?? OrganismEventStore(database: database, clock: clock);

  final Database _database;
  final Clock _clock;
  final OrganismMemorySwitch config;
  final OrganismMemoryStore store;
  final OrganismEventStore events;

  DateTime get _now => _clock.now().toUtc();

  /// 同步权威事实为经历。
  ///
  /// shadow：只登记 `experience.observed` 事件；pilot：事件 + 长期记忆；
  /// off / 无有效授权 / 跨实例：零事件零记忆。
  Future<Result<ExperienceSyncOutcome>> syncExperiences({
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (!await store.instanceMatches(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    )) {
      return Ok(const ExperienceSyncOutcome(reason: 'instance_mismatch'));
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == OrganismMemoryMode.off) {
      return Ok(const ExperienceSyncOutcome(reason: 'switch_off'));
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      return Ok(const ExperienceSyncOutcome(reason: 'no_grant'));
    }
    final tombs = await store.tombstones(ownerId: ownerId);
    final allEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );

    var observed = 0;
    var archived = 0;
    var duplicates = 0;
    var skippedForgotten = 0;
    var capacityFull = 0;
    var cleaned = 0;
    MemoryCapacity? capacity;
    if (mode == OrganismMemoryMode.pilot) {
      cleaned = await store.cleanupCandidates(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
    }

    Future<void> observe({
      required String sourceDomain,
      required String sourceStableId,
      required int sourceRevision,
      required String sourceState,
      required DateTime occurredAt,
      required String memoryKind,
      String? operation,
    }) async {
      final result = await events.recordEvent(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'experience',
        stableSourceId:
            'experience:observed:$sourceDomain:${memoryContentDigest(sourceStableId)}@$sourceRevision',
        sourceRevision: 1,
        kind: 'experience.observed',
        occurredAt: occurredAt,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: grant.revision,
        causeId: sourceStableId,
        payload: <String, Object?>{
          'sourceDomain': sourceDomain,
          'sourceStableId': sourceStableId,
          'sourceRevision': sourceRevision,
          'sourceState': sourceState,
          'memoryKind': memoryKind,
          'operation': ?operation,
        },
      );
      if (result.isOk && !result.value.duplicate) observed++;
    }

    Future<void> archive(MemoryDraft draft) async {
      final outcome = await store.writeMemory(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        draft: draft,
      );
      if (outcome.isErr) {
        throw StateError('Experience archive failed: ${outcome.failureOrNull}');
      }
      final value = outcome.value;
      capacity = value.capacity ?? capacity;
      switch (value.status) {
        case MemoryWriteStatus.written:
          archived++;
        case MemoryWriteStatus.duplicate:
          duplicates++;
        case MemoryWriteStatus.capacityFull:
          capacityFull++;
        case MemoryWriteStatus.skipped:
          if (value.reason == 'source_forgotten') skippedForgotten++;
      }
    }

    // 1) PR-1 约定追问：实际发出的追问（message_id 非空）才是她的经历。
    final followups = await _database.query(
      '''SELECT root_commitment_id, schedule_generation, message_id, asked_at
FROM organism_commitment_followups
WHERE owner_id=? AND ai_profile_id=? AND message_id IS NOT NULL AND message_id!=''
ORDER BY asked_at, root_commitment_id''',
      [ownerId, aiProfileId],
    );
    for (final row in followups) {
      final root = row['root_commitment_id'] as String;
      final generation = row['schedule_generation'] as int? ?? 1;
      final askedAt =
          DateTime.tryParse(row['asked_at'] as String? ?? '')?.toUtc() ?? _now;
      final stableId = '$root:g$generation';
      final tombstoneKey = memorySourceTombstoneKey('commitment', stableId);
      if (tombs.sourceKeys.contains(tombstoneKey)) {
        skippedForgotten++;
        continue;
      }
      await observe(
        sourceDomain: 'commitment',
        sourceStableId: stableId,
        sourceRevision: generation,
        sourceState: 'followup_asked',
        occurredAt: askedAt,
        memoryKind: 'experience',
      );
      if (mode != OrganismMemoryMode.pilot) continue;
      await archive(
        MemoryDraft(
          id: 'exp:commitment:${memoryContentDigest(root)}:g$generation',
          kind: MemoryKind.experience,
          status: OrganismMemoryStatus.active,
          evidence: MemoryEvidence.hostDecision,
          lossability: MemoryLossability.durable,
          salience: 3,
          content: '我向主人追问了约定进展，等待主人回应。',
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: 'commitment_followup',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'commitment',
              stableId: stableId,
              revision: generation,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: askedAt,
            ),
          ],
        ),
      );
    }

    // 2) PR-2 世界动作回执：只有 completed+rev5+host_receipt 才说“完成”。
    final worldFacts = replayWorldActionFacts(
      allEvents,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      currentAuthEpoch: grant.revision,
    );
    for (final fact in worldFacts) {
      final operation = fact.payload['operation'] as String? ?? 'world';
      final tombstoneKey = memorySourceTombstoneKey(
        'world',
        fact.stableSourceId,
      );
      if (tombs.sourceKeys.contains(tombstoneKey)) {
        skippedForgotten++;
        continue;
      }
      await observe(
        sourceDomain: 'world',
        sourceStableId: fact.stableSourceId,
        sourceRevision: fact.sourceRevision,
        sourceState: fact.state,
        occurredAt: fact.occurredAt,
        memoryKind: 'experience',
        operation: operation,
      );
      if (mode != OrganismMemoryMode.pilot) continue;
      if (fact.state == WorldActionEvidenceState.planned ||
          fact.state == WorldActionEvidenceState.inProgress) {
        // 计划/执行中不是经历事实：不产生完成或未完成结论。
        continue;
      }
      final completed = fact.isAuthoritativeCompletion;
      final content = completed
          ? '我完成了世界动作（$operation）。'
          : fact.state == WorldActionEvidenceState.failed
          ? '世界动作（$operation）未完成，结果失败。'
          : '世界动作（$operation）未完成，结果未知。';
      await archive(
        MemoryDraft(
          id: 'exp:world:${memoryContentDigest(fact.stableSourceId)}@${fact.sourceRevision}',
          kind: MemoryKind.experience,
          status: OrganismMemoryStatus.active,
          evidence: completed
              ? MemoryEvidence.hostReceipt
              : MemoryEvidence.hostDecision,
          lossability: MemoryLossability.durable,
          salience: completed ? 4 : 2,
          content: content,
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: completed ? 'world_completed' : 'world_${fact.state}',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'world',
              stableId: fact.stableSourceId,
              revision: fact.sourceRevision,
              evidence: completed
                  ? MemoryEvidence.hostReceipt
                  : MemoryEvidence.hostDecision,
              occurredAt: fact.occurredAt,
            ),
          ],
        ),
      );
    }

    capacity =
        capacity ??
        await store.capacity(ownerId: ownerId, aiProfileId: aiProfileId);
    return Ok(
      ExperienceSyncOutcome(
        observedEvents: observed,
        archived: archived,
        duplicates: duplicates,
        skippedForgotten: skippedForgotten,
        capacityFull: capacityFull,
        cleaned: cleaned,
        capacity: capacity,
      ),
    );
  }

  /// 高影响/第三人/跨场景/主人画像推断：只能进 pending 候选，待主人确认。
  Future<Result<MemoryWriteOutcome>> proposeCandidate({
    required String ownerId,
    required String aiProfileId,
    required String id,
    required String content,
    required MemoryKind kind,
    required String subjectKey,
    required String sceneKey,
    required List<MemorySourceInput> sources,
    MemoryEvidence evidence = MemoryEvidence.hostDecision,
    int salience = 2,
  }) => store.writeMemory(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    draft: MemoryDraft(
      id: id,
      kind: kind,
      status: OrganismMemoryStatus.pending,
      evidence: evidence,
      lossability: MemoryLossability.durable,
      salience: salience,
      content: content,
      subjectKey: subjectKey,
      sceneKey: sceneKey,
      origin: 'owner_confirmation_required',
      sources: sources,
    ),
  );

  /// L0（闲暇）：
  /// * 主人消息待处理 → 立即让位（零写入/零模型调用）；
  /// * 没有新的低敏自身在场事实 → 可空（零新增）；
  /// * 有新的生活活动事实且授权/开关允许 → 归档为自身经历（幂等）。
  Future<Result<L0Outcome>> runL0({
    required String ownerId,
    required String aiProfileId,
    required bool ownerMessagePending,
  }) async {
    if (ownerMessagePending) {
      return Ok(
        const L0Outcome(yielded: true, reason: 'owner_message_pending'),
      );
    }
    if (!await store.instanceMatches(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    )) {
      return Ok(const L0Outcome(reason: 'instance_mismatch'));
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == OrganismMemoryMode.off) {
      return Ok(const L0Outcome(reason: 'switch_off'));
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) return Ok(const L0Outcome(reason: 'no_grant'));
    final tombs = await store.tombstones(ownerId: ownerId);
    final lifeEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'life',
    );
    OrganismEvent? latest;
    for (final event in lifeEvents) {
      if (event.kind != 'life.activity') continue;
      if (event.audience != 'owner_private') continue;
      if (event.authEpoch != grant.revision) continue;
      if (latest == null || event.instanceSeq > latest.instanceSeq) {
        latest = event;
      }
    }
    if (latest == null) return Ok(const L0Outcome(reason: 'no_new_presence'));
    final tombstoneKey = memorySourceTombstoneKey(
      'life',
      latest.stableSourceId,
    );
    if (tombs.sourceKeys.contains(tombstoneKey)) {
      return Ok(const L0Outcome(reason: 'source_forgotten'));
    }
    var cleaned = 0;
    if (mode == OrganismMemoryMode.pilot) {
      cleaned = await store.cleanupCandidates(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
    }
    final observation = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'experience',
      stableSourceId:
          'experience:l0:${memoryContentDigest(latest.stableSourceId)}@1',
      sourceRevision: 1,
      kind: 'experience.observed',
      occurredAt: DateTime.tryParse(latest.occurredAt)?.toUtc() ?? _now,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: latest.stableSourceId,
      payload: <String, Object?>{
        'sourceDomain': 'life',
        'sourceStableId': latest.stableSourceId,
        'sourceRevision': 1,
        'sourceState': 'life_activity',
        'memoryKind': 'experience',
      },
    );
    if (observation.isErr) {
      return err(
        observation.failureOrNull!.code,
        observation.failureOrNull!.message,
      );
    }
    if (mode != OrganismMemoryMode.pilot) {
      return Ok(
        L0Outcome(
          cleaned: cleaned,
          capacity: await store.capacity(
            ownerId: ownerId,
            aiProfileId: aiProfileId,
          ),
        ),
      );
    }
    final activity = latest.payload['activity'] as String? ?? '生活活动';
    final mood = latest.payload['mood'] as String?;
    final energy = latest.payload['energy'];
    final content = StringBuffer('我刚刚在$activity');
    if (mood != null) content.write('，心情：$mood');
    if (energy != null) content.write('，能量：$energy');
    content.write('。');
    final memoryId = 'exp:life:${memoryContentDigest(latest.stableSourceId)}@1';
    final outcome = await store.writeMemory(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      draft: MemoryDraft(
        id: memoryId,
        kind: MemoryKind.experience,
        status: OrganismMemoryStatus.active,
        evidence: MemoryEvidence.hostDecision,
        lossability: MemoryLossability.volatile,
        salience: 2,
        content: content.toString(),
        subjectKey: 'self',
        sceneKey: 'owner_private',
        origin: 'idle_presence',
        sources: <MemorySourceInput>[
          MemorySourceInput(
            domain: 'life',
            stableId: latest.stableSourceId,
            revision: 1,
            evidence: MemoryEvidence.hostDecision,
            occurredAt: DateTime.tryParse(latest.occurredAt)?.toUtc() ?? _now,
          ),
        ],
      ),
    );
    if (outcome.isErr) {
      return err(outcome.failureOrNull!.code, outcome.failureOrNull!.message);
    }
    final value = outcome.value;
    return Ok(
      L0Outcome(
        archived: value.status == MemoryWriteStatus.written ? 1 : 0,
        duplicates: value.status == MemoryWriteStatus.duplicate ? 1 : 0,
        capacityFull: value.status == MemoryWriteStatus.capacityFull ? 1 : 0,
        cleaned: cleaned,
        capacity:
            value.capacity ??
            await store.capacity(ownerId: ownerId, aiProfileId: aiProfileId),
        reason: value.reason,
      ),
    );
  }

  /// 供测试/诊断：把长期记忆来源解析成 JSON 元数据（不含正文）。
  static String metadataJson(List<MemorySourceInput> sources) =>
      jsonEncode(<Object?>[
        for (final source in sources)
          <String, Object?>{
            'domain': source.domain,
            'stableId': source.stableId,
            'revision': source.revision,
          },
      ]);
}
