/// PR-3C：可被反例推翻的日程安排偏好实验（宿主服务）。
///
/// 复用 3A 长期记忆（`kind='preference'`、`sceneKey='scene:schedule'`）与 3B 边界/
/// 意愿账本；不新增迁移表。偏好值只存在 `organism_memories.content_cipher`（AES）
/// 中，`organism_events` 只放决策记录与要求来源（元数据，无正文）。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'organism_events.dart';
import 'organism_initiative_ledger.dart';
import 'organism_memory_models.dart';
import 'organism_memory_store.dart';
import 'organism_preference_models.dart';

/// 偏好实验开关：`JINGYU_ORGANISM_PREFERENCE_PROJECTION`。
enum OrganismPreferenceMode { off, shadow, pilot }

/// 解析后的偏好实验开关（严格匹配；缺失/非法/不匹配一律 off）。
final class OrganismPreferenceSwitch {
  const OrganismPreferenceSwitch._(this.mode, this.ownerId, this.aiProfileId);

  static const OrganismPreferenceSwitch off = OrganismPreferenceSwitch._(
    OrganismPreferenceMode.off,
    null,
    null,
  );

  static const OrganismPreferenceSwitch shadow = OrganismPreferenceSwitch._(
    OrganismPreferenceMode.shadow,
    null,
    null,
  );

  factory OrganismPreferenceSwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return OrganismPreferenceSwitch._(
      OrganismPreferenceMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  static OrganismPreferenceSwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      if (!_validId(parts[1]) || !_validId(parts[2])) return off;
      return OrganismPreferenceSwitch._(
        OrganismPreferenceMode.pilot,
        parts[1],
        parts[2],
      );
    }
    return off;
  }

  final OrganismPreferenceMode mode;
  final String? ownerId;
  final String? aiProfileId;

  OrganismPreferenceMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case OrganismPreferenceMode.off:
        return OrganismPreferenceMode.off;
      case OrganismPreferenceMode.shadow:
        return OrganismPreferenceMode.shadow;
      case OrganismPreferenceMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? OrganismPreferenceMode.pilot
            : OrganismPreferenceMode.off;
    }
  }

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}

/// 选择结果（含实验/诊断字段；`options` 只来自给定候选）。
final class ScheduleSelection {
  const ScheduleSelection({
    required this.outcome,
    required this.reasonCode,
    this.options = const <String>[],
    this.preferenceId,
    this.evidenceRefs = const <String>[],
    this.recorded = false,
  });

  final ScheduleOutcome outcome;
  final String reasonCode;
  final List<String> options;
  final String? preferenceId;
  final List<String> evidenceRefs;
  final bool recorded;
}

/// 偏好写入结果。
final class PreferenceRequirementOutcome {
  const PreferenceRequirementOutcome({
    required this.kind,
    this.memoryId,
    this.preference,
    this.supersededId,
    this.duplicate = false,
    this.reason,
  });

  final String kind;
  final String? memoryId;
  final SchedulePreference? preference;
  final String? supersededId;
  final bool duplicate;
  final String? reason;

  bool get isWritten => kind == 'written';
  bool get isDuplicate => kind == 'duplicate';
}

/// 恢复结果。
final class PreferenceRestoreOutcome {
  const PreferenceRestoreOutcome({
    required this.restored,
    this.reason,
    this.accessibility,
  });

  final bool restored;
  final String? reason;
  final int? accessibility;
}

/// 日程安排偏好实验服务。
final class OrganismPreferenceService {
  OrganismPreferenceService({
    required Database database,
    required Clock clock,
    required OrganismMemoryStore store,
    required OrganismInitiativeLedger initiative,
    OrganismPreferenceSwitch? config,
  }) : _database = database,
       _clock = clock,
       store = store,
       initiative = initiative,
       config = config ?? OrganismPreferenceSwitch.off;

  final Database _database;
  final Clock _clock;
  final OrganismMemoryStore store;
  final OrganismInitiativeLedger initiative;
  final OrganismPreferenceSwitch config;

  DateTime get _now => _clock.now().toUtc();

  // -------------------------------------------------------------------------
  // 偏好写入（明确的长期要求；临时要求不写）
  // -------------------------------------------------------------------------

  /// 明确的长期要求：修正对应偏好，旧版本保留为 `superseded`（含来源引用）。
  ///
  /// [requirementText] 为主人原话；只有含明确长期词且能解析出偏好值时才生效，
  /// 临时要求与闲聊不得改写偏好。
  Future<Result<PreferenceRequirementOutcome>> recordRequirement({
    required String ownerId,
    required String aiProfileId,
    required String requirementText,
    required String sourceMessageId,
    int sourceMessageRevision = 0,
    String? requestKey,
  }) async {
    if (!isLongTermPreferenceRequirement(requirementText)) {
      return Ok(
        const PreferenceRequirementOutcome(
          kind: 'skipped',
          reason: 'not_long_term',
        ),
      );
    }
    final preference = parseSchedulePreference(requirementText);
    if (preference == null) {
      return Ok(
        const PreferenceRequirementOutcome(
          kind: 'skipped',
          reason: 'unparsable',
        ),
      );
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismPreferenceMode.pilot) {
      return Ok(
        const PreferenceRequirementOutcome(
          kind: 'skipped',
          reason: 'switch_off',
        ),
      );
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      return Ok(
        const PreferenceRequirementOutcome(kind: 'skipped', reason: 'no_grant'),
      );
    }
    final rows = await _database.query(
      'SELECT message_id, revision, recalled_at FROM messages WHERE message_id=? LIMIT 1',
      [sourceMessageId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.invalidArgument, 'source message not found');
    }
    if (rows.single['recalled_at'] != null) {
      return err(FailureCode.conflict, 'source withdrawn');
    }
    final currentRevision = rows.single['revision'] as int? ?? 0;
    if (currentRevision != sourceMessageRevision) {
      return err(FailureCode.conflict, 'candidate_version_stale');
    }
    final tombs = await store.tombstones(ownerId: ownerId);
    if (tombs.sourceKeys.contains(
      memorySourceTombstoneKey('owner_message', sourceMessageId),
    )) {
      return err(FailureCode.conflict, 'source forgotten');
    }
    final key = requestKey ?? sourceMessageId;
    final existing = await _existingDecisionEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      stableSourceId: 'prefrequirement:$key',
    );
    if (existing != null) {
      return Ok(
        PreferenceRequirementOutcome(
          kind: 'duplicate',
          duplicate: true,
          memoryId: existing.payload['memoryId'] as String?,
        ),
      );
    }
    final views = await store.projectCarriers(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final effective = effectiveSchedulePreferences(views.longTerm);
    final old = effective.isEmpty
        ? null
        : effective.firstWhere(
            (p) => p.participates,
            orElse: () => effective.first,
          );
    final id =
        'pref-schedule:${memoryContentDigest('$ownerId|$sourceMessageId')}';
    final draft = MemoryDraft(
      id: id,
      kind: MemoryKind.preference,
      status: OrganismMemoryStatus.active,
      evidence: MemoryEvidence.ownerAction,
      lossability: MemoryLossability.durable,
      salience: 4,
      content: preference.wire,
      subjectKey: 'self',
      sceneKey: preferenceScheduleScene,
      origin: 'owner_preference_requirement',
      supersedesId: old?.id,
      sources: <MemorySourceInput>[
        MemorySourceInput(
          domain: 'owner_message',
          stableId: sourceMessageId,
          revision: sourceMessageRevision,
          evidence: MemoryEvidence.ownerAction,
          occurredAt: _now,
        ),
      ],
    );
    if (old != null) {
      final result = await store.correctMemory(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        oldMemoryId: old.id,
        replacement: draft,
        requestKey: key,
      );
      if (result.isErr) {
        return err(result.failureOrNull!.code, result.failureOrNull!.message);
      }
    } else {
      final result = await store.writeMemory(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        draft: draft,
      );
      if (result.isErr) {
        return err(result.failureOrNull!.code, result.failureOrNull!.message);
      }
    }
    final event = await store.events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'memory',
      stableSourceId: 'prefrequirement:$key',
      sourceRevision: 1,
      kind: 'memory.preference_requirement',
      occurredAt: _now,
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: sourceMessageId,
      payload: <String, Object?>{
        'memoryId': id,
        'preference': preference.wire,
        if (old != null) 'supersededId': old.id,
        'sourceMessageId': sourceMessageId,
        'sourceMessageRevision': sourceMessageRevision,
      },
    );
    if (event.isErr) {
      return err(event.failureOrNull!.code, event.failureOrNull!.message);
    }
    return Ok(
      PreferenceRequirementOutcome(
        kind: 'written',
        memoryId: id,
        preference: preference,
        supersededId: old?.id,
      ),
    );
  }

  /// 恢复掉档偏好：校验来源未墓碑/未撤回/授权有效后重新可访问（有限提升）。
  Future<PreferenceRestoreOutcome> restorePreference({
    required String ownerId,
    required String aiProfileId,
    required String preferenceMemoryId,
    required String sourceMessageId,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismPreferenceMode.pilot) {
      return const PreferenceRestoreOutcome(
        restored: false,
        reason: 'switch_off',
      );
    }
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      return const PreferenceRestoreOutcome(
        restored: false,
        reason: 'no_grant',
      );
    }
    final tombs = await store.tombstones(ownerId: ownerId);
    if (tombs.memoryIds.contains(preferenceMemoryId) ||
        tombs.sourceKeys.contains(
          memorySourceTombstoneKey('owner_message', sourceMessageId),
        )) {
      return const PreferenceRestoreOutcome(
        restored: false,
        reason: 'source_forgotten',
      );
    }
    final memories = await store.loadMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final match = memories.where((m) => m.id == preferenceMemoryId);
    if (match.isEmpty) {
      return const PreferenceRestoreOutcome(
        restored: false,
        reason: 'not_found',
      );
    }
    final memory = match.single;
    if (memory.kind != MemoryKind.preference ||
        memory.sceneKey != preferenceScheduleScene ||
        memory.status != OrganismMemoryStatus.active) {
      return const PreferenceRestoreOutcome(
        restored: false,
        reason: 'not_effective',
      );
    }
    final used = await store.markDirectlyUsed(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      memoryId: preferenceMemoryId,
      requestKey: 'restore:$sourceMessageId',
    );
    if (used.isErr) {
      return PreferenceRestoreOutcome(
        restored: false,
        reason: used.failureOrNull!.message,
      );
    }
    return PreferenceRestoreOutcome(
      restored: true,
      accessibility: used.valueOrNull?.salience ?? memory.salience,
    );
  }

  // -------------------------------------------------------------------------
  // 确定性选择
  // -------------------------------------------------------------------------

  /// 日程安排选择。
  ///
  /// [requestKey] 用于决策日志幂等；[temporarySingle] 表示仅本次的临时要求；
  /// [audit] 为审计写入回调（只写 requestKey/结果摘要，无正文）。
  Future<ScheduleSelection> select({
    required String ownerId,
    required String aiProfileId,
    required String requestKey,
    required List<String> candidateLabels,
    bool temporarySingle = false,
    Future<void> Function(Map<String, Object?> audit)? audit,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final grant = await store.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final boundaryOutcome = grant == null
        ? 'no_active_grant'
        : (await initiative.decideForInstance(
            ownerId: ownerId,
            aiProfileId: aiProfileId,
            actionKey: 'schedule_reply',
            objectKey: 'owner',
            scopeKey: preferenceScheduleScene,
          )).outcome;
    final views = grant == null
        ? MemoryCarriers.empty
        : await store.projectCarriers(
            ownerId: ownerId,
            aiProfileId: aiProfileId,
          );
    final preferences = effectiveSchedulePreferences(views.longTerm);
    final decision = decideSchedule(
      candidateLabels: candidateLabels,
      preferences: preferences,
      authorizationActive: grant != null,
      boundaryAllowed: boundaryOutcome == 'allow',
      boundaryReasonCode: boundaryOutcome,
      temporarySingle: temporarySingle,
    );
    final selection = ScheduleSelection(
      outcome: decision.outcome,
      reasonCode: decision.reasonCode,
      options: decision.options,
      preferenceId: decision.preferenceId,
      evidenceRefs: decision.evidenceRefs,
    );
    if (mode == OrganismPreferenceMode.off) {
      return selection;
    }
    final recorded = await _recordDecision(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      requestKey: requestKey,
      decision: decision,
      authEpoch: grant?.revision ?? 0,
    );
    final auditEntry = <String, Object?>{
      'requestKey': requestKey,
      'outcome': decision.outcome.wire,
      'reasonCode': decision.reasonCode,
      'optionCount': decision.optionCount,
      'preferenceId': decision.preferenceId,
      'applied': mode == OrganismPreferenceMode.pilot && recorded,
    };
    if (audit != null) {
      try {
        await audit(auditEntry);
      } catch (_) {
        // 审计失败不改变选择结果。
      }
    }
    return ScheduleSelection(
      outcome: selection.outcome,
      reasonCode: selection.reasonCode,
      options: selection.options,
      preferenceId: selection.preferenceId,
      evidenceRefs: selection.evidenceRefs,
      recorded: recorded,
    );
  }

  Future<bool> _recordDecision({
    required String ownerId,
    required String aiProfileId,
    required String requestKey,
    required ScheduleDecision decision,
    required int authEpoch,
  }) async {
    final existing = await _existingDecisionEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      stableSourceId: 'prefdecision:$requestKey',
    );
    if (existing != null) return false;
    final result = await store.events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'memory',
      stableSourceId: 'prefdecision:$requestKey',
      sourceRevision: 1,
      kind: 'memory.preference_decision',
      occurredAt: _now,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: authEpoch,
      payload: <String, Object?>{
        'requestKey': requestKey,
        'outcome': decision.outcome.wire,
        'reasonCode': decision.reasonCode,
        'optionCount': decision.optionCount,
        if (decision.preferenceId != null)
          'preferenceId': decision.preferenceId,
        if (decision.evidenceRefs.isNotEmpty)
          'evidenceRefs': decision.evidenceRefs,
      },
    );
    return result.isOk && !result.value.duplicate;
  }

  Future<OrganismEvent?> _existingDecisionEvent({
    required String ownerId,
    required String aiProfileId,
    required String stableSourceId,
  }) async {
    final rows = await store.events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      stableSourceId: stableSourceId,
    );
    return rows.isEmpty ? null : rows.last;
  }
}
