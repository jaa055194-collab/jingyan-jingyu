/// PR-3B：承诺候选提取与确认、边界与意愿账、她自己的承诺、撤回与恢复。
///
/// * 事件账本复用 `organism_events`（commitment_candidate / boundary / will 三个
///   source_domain），payload 只放 id/引用/元数据，正文留在 companion 受控存储。
/// * 只从已授权的主人↔AI 私聊（owner_private + 当前 authEpoch）进入候选流程；
///   跨实例/跨受众/撤权 → 零候选。开关 off/shadow/pilot：shadow 只做 I6 校验下的
///   观察事件，不生成可生效候选、不发消息、不耗配额、不调用模型。
/// * 候选须绑定具体内容版本，主人确认当时展示的版本；候选更新/来源撤回 → 旧版本
///   确认失效；重复/乱序/并发确认只产生一条有效记录。
/// * 边界与意愿由宿主承担后果：decide + enforce 产生执行决定（真不做/真变短/真不打扰），
///   拒绝/暂缓/取消/未回复/系统故障不记失信；到期无回执的承诺进入 pending_review。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../companion/commitments.dart';
import '../companion/companion_support.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'organism_events.dart';
import 'organism_initiative_models.dart';
import 'organism_memory_models.dart';

/// 边界/意愿开关：`JINGYU_ORGANISM_BOUNDARY_WILL_PROJECTION`。
enum OrganismBoundaryWillMode { off, shadow, pilot }

/// 解析后的边界/意愿开关（off/shadow/pilot，严格匹配）。
final class OrganismBoundaryWillSwitch {
  const OrganismBoundaryWillSwitch._(this.mode, this.ownerId, this.aiProfileId);

  static const OrganismBoundaryWillSwitch off = OrganismBoundaryWillSwitch._(
    OrganismBoundaryWillMode.off,
    null,
    null,
  );

  static const OrganismBoundaryWillSwitch shadow = OrganismBoundaryWillSwitch._(
    OrganismBoundaryWillMode.shadow,
    null,
    null,
  );

  factory OrganismBoundaryWillSwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return OrganismBoundaryWillSwitch._(
      OrganismBoundaryWillMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  static OrganismBoundaryWillSwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      if (!_validId(parts[1]) || !_validId(parts[2])) return off;
      return OrganismBoundaryWillSwitch._(
        OrganismBoundaryWillMode.pilot,
        parts[1],
        parts[2],
      );
    }
    return off;
  }

  final OrganismBoundaryWillMode mode;
  final String? ownerId;
  final String? aiProfileId;

  OrganismBoundaryWillMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case OrganismBoundaryWillMode.off:
        return OrganismBoundaryWillMode.off;
      case OrganismBoundaryWillMode.shadow:
        return OrganismBoundaryWillMode.shadow;
      case OrganismBoundaryWillMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? OrganismBoundaryWillMode.pilot
            : OrganismBoundaryWillMode.off;
    }
  }

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}

/// 候选提取/写入结果。
final class InitiativeCandidateOutcome {
  const InitiativeCandidateOutcome({
    required this.kind,
    this.candidateId,
    this.contentVersion,
    this.topicKey,
    this.actionKey,
    this.duplicate = false,
    this.reason,
  });

  final String kind;
  final String? candidateId;
  final String? contentVersion;
  final String? topicKey;
  final String? actionKey;
  final bool duplicate;
  final String? reason;
}

/// 边界/意愿写入结果。
final class InitiativeEntryOutcome {
  const InitiativeEntryOutcome({
    required this.key,
    this.version,
    this.duplicate = false,
    this.skipped = false,
  });

  final String key;
  final int? version;
  final bool duplicate;
  final bool skipped;
}

/// 承诺写入结果。
final class PromiseOutcome {
  const PromiseOutcome({
    this.promiseId,
    this.state,
    this.duplicate = false,
    this.reason,
  });

  final String? promiseId;
  final String? state;
  final bool duplicate;
  final String? reason;
}

/// 承诺候选、边界与意愿账服务。
final class OrganismInitiativeLedger {
  OrganismInitiativeLedger({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    OrganismBoundaryWillSwitch? config,
    OrganismEventStore? events,
    DeleteWatermarkStore? deletions,
    CompanionAuditWriter? writeAudit,
  }) : _database = database,
       _clock = clock,
       config = config ?? OrganismBoundaryWillSwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock),
       _deletions =
           deletions ?? DeleteWatermarkStore(database: database, clock: clock),
       _commitments = CommitmentService(
         database: database,
         cipher: cipher,
         clock: clock,
         writeAudit: writeAudit,
       );

  final Database _database;
  final Clock _clock;
  final OrganismBoundaryWillSwitch config;
  final OrganismEventStore events;
  final DeleteWatermarkStore _deletions;
  final CommitmentService _commitments;

  DateTime get _now => _clock.now().toUtc();

  // -------------------------------------------------------------------------
  // 授权与实例
  // -------------------------------------------------------------------------

  Future<({int revision, String? conversationId})?> _activeGrant(
    String ownerId,
    String aiProfileId,
  ) async {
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

  Future<bool> _instanceMatches(String ownerId, String aiProfileId) async {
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

  Future<String?> _aiAccountId(String aiProfileId) async {
    final rows = await _database.query(
      'SELECT account_id FROM ai_profile WHERE id=?',
      [aiProfileId],
    );
    return rows.isEmpty ? null : rows.single['account_id'] as String?;
  }

  Future<Set<String>> _tombstonedSourceKeys(String ownerId) async {
    final ids = await _deletions.tombstonedIds(
      ownerId: ownerId,
      kind: DeleteWatermarkKind.memory,
    );
    return <String>{
      for (final id in ids)
        if (id.startsWith('source:')) id,
    };
  }

  // -------------------------------------------------------------------------
  // 承诺候选提取与确认
  // -------------------------------------------------------------------------

  /// 从主人私聊文本提取候选；不产生候选时不写任何行/事件。
  Future<Result<InitiativeCandidateOutcome>> createCandidateFromMessage({
    required String ownerId,
    required String aiProfileId,
    required String messageId,
    required String text,
    required DateTime occurredAt,
    int messageRevision = 1,
    String audience = 'owner_private',
    String objectKey = 'owner',
    String scopeKey = 'owner_private',
  }) async {
    if (messageId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, 'messageId required');
    }
    if (!await _instanceMatches(ownerId, aiProfileId)) {
      return Ok(
        const InitiativeCandidateOutcome(
          kind: 'skipped',
          reason: 'instance_mismatch',
        ),
      );
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == OrganismBoundaryWillMode.off) {
      return Ok(
        const InitiativeCandidateOutcome(kind: 'skipped', reason: 'switch_off'),
      );
    }
    if (audience != 'owner_private') {
      return Ok(
        const InitiativeCandidateOutcome(
          kind: 'skipped',
          reason: 'audience_not_allowed',
        ),
      );
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return Ok(
        const InitiativeCandidateOutcome(kind: 'skipped', reason: 'no_grant'),
      );
    }
    final aiAccount = await _aiAccountId(aiProfileId);
    if (aiAccount == null) {
      return Ok(
        const InitiativeCandidateOutcome(
          kind: 'skipped',
          reason: 'instance_mismatch',
        ),
      );
    }
    final extraction = extractCommitmentCandidate(
      text,
      now: occurredAt.toUtc(),
    );
    if (extraction.kind != 'candidate') {
      return Ok(
        InitiativeCandidateOutcome(
          kind: extraction.kind,
          reason: extraction.reason,
        ),
      );
    }
    final topicKey = extraction.topicKey!;
    final contentVersion = extraction.contentVersion!;
    if (mode == OrganismBoundaryWillMode.shadow) {
      // shadow：只做 I6 校验下的观察事件，不生成可生效候选、不发消息、不耗配额。
      final observed = await events.recordEvent(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'commitment_candidate',
        stableSourceId: 'observed:$messageId:$messageRevision',
        sourceRevision: 1,
        kind: 'commitment_candidate.observed',
        occurredAt: occurredAt,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: grant.revision,
        causeId: messageId,
        payload: <String, Object?>{
          'sourceMessageId': messageId,
          'sourceMessageRevision': messageRevision,
          'topicKey': topicKey,
          'contentVersion': contentVersion,
          'actionKey': extraction.actionKey,
          'objectKey': objectKey,
          'occurredAt': occurredAt.toUtc().toIso8601String(),
        },
      );
      if (observed.isErr) {
        return err(
          observed.failureOrNull!.code,
          observed.failureOrNull!.message,
        );
      }
      return Ok(
        InitiativeCandidateOutcome(
          kind: 'observed',
          contentVersion: contentVersion,
          topicKey: topicKey,
          actionKey: extraction.actionKey,
          duplicate: observed.value.duplicate,
        ),
      );
    }

    final created = await _commitments.createCandidate(
      ownerAccountId: ownerId,
      aiAccountId: aiAccount,
      title: extraction.title!,
      startsAt: extraction.startsAt!.toIso8601String(),
      utcOffsetMinutes: extraction.utcOffsetMinutes,
      evidenceLevel: 'user_stated',
      source: 'chat_rule',
      confidence: 60,
      quote: text,
      sourceMessageIds: <String>[messageId],
      dedupeKey: initiativeDedupeKey(
        ownerId,
        aiProfileId,
        topicKey,
        contentVersion,
      ),
      endsAt: extraction.endsAt?.toIso8601String(),
    );
    if (created.isErr) {
      return err(created.failureOrNull!.code, created.failureOrNull!.message);
    }
    final view = created.value['commitment']! as Map<String, Object?>;
    final candidateId = view['id'] as String;
    if (created.value['duplicate'] == true) {
      return Ok(
        InitiativeCandidateOutcome(
          kind: 'duplicate',
          candidateId: candidateId,
          contentVersion: contentVersion,
          topicKey: topicKey,
          actionKey: extraction.actionKey,
          duplicate: true,
        ),
      );
    }
    final event = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'commitment_candidate',
      stableSourceId: 'cand:$candidateId',
      sourceRevision: 1,
      kind: 'commitment_candidate.proposed',
      occurredAt: occurredAt,
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: messageId,
      payload: <String, Object?>{
        'candidateId': candidateId,
        'contentVersion': contentVersion,
        'topicKey': topicKey,
        'dedupeKey': initiativeDedupeKey(
          ownerId,
          aiProfileId,
          topicKey,
          contentVersion,
        ),
        'sourceMessageId': messageId,
        'sourceMessageRevision': messageRevision,
        'occurredAt': occurredAt.toUtc().toIso8601String(),
        'evidenceLevel': 'user_stated',
        'objectKey': objectKey,
        'actionKey': extraction.actionKey,
      },
    );
    if (event.isErr) {
      return err(event.failureOrNull!.code, event.failureOrNull!.message);
    }
    return Ok(
      InitiativeCandidateOutcome(
        kind: 'proposed',
        candidateId: candidateId,
        contentVersion: contentVersion,
        topicKey: topicKey,
        actionKey: extraction.actionKey,
      ),
    );
  }

  /// 主人确认当时展示的候选版本。
  Future<Result<Map<String, Object?>>> confirmCandidateVersion({
    required String ownerId,
    required String aiProfileId,
    required String candidateId,
    required String expectedVersion,
    required String requestKey,
  }) => _decideCandidateVersion(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    candidateId: candidateId,
    expectedVersion: expectedVersion,
    requestKey: requestKey,
    confirm: true,
  );

  /// 主人拒绝当时展示的候选版本。
  Future<Result<Map<String, Object?>>> rejectCandidateVersion({
    required String ownerId,
    required String aiProfileId,
    required String candidateId,
    required String expectedVersion,
    required String requestKey,
  }) => _decideCandidateVersion(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    candidateId: candidateId,
    expectedVersion: expectedVersion,
    requestKey: requestKey,
    confirm: false,
  );

  Future<Result<Map<String, Object?>>> _decideCandidateVersion({
    required String ownerId,
    required String aiProfileId,
    required String candidateId,
    required String expectedVersion,
    required String requestKey,
    required bool confirm,
  }) async {
    if (candidateId.trim().isEmpty || requestKey.trim().isEmpty) {
      return err(
        FailureCode.invalidArgument,
        'candidateId/requestKey required',
      );
    }
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismBoundaryWillMode.pilot) {
      return err(FailureCode.forbidden, 'Candidate decisions are pilot-only');
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return err(FailureCode.forbidden, 'No active owner-AI direct grant');
    }
    final aiAccount = await _aiAccountId(aiProfileId);
    if (aiAccount == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final now = _now;
    return _database.transaction((tx) async {
      final eventKey = confirm
          ? 'cand-confirmed:$candidateId:$requestKey'
          : 'cand-rejected:$candidateId:$requestKey';
      final already = await tx.query(
        '''SELECT 1 FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='commitment_candidate' AND stable_source_id=? AND source_revision=1 LIMIT 1''',
        [ownerId, aiProfileId, eventKey],
      );
      if (already.isNotEmpty) {
        return Ok(<String, Object?>{
          'status': 'duplicate',
          'candidateId': candidateId,
        });
      }
      final row = (await tx.query(
        'SELECT * FROM companion_commitments WHERE id=? AND ai_account_id=? AND owner_account_id=?',
        [candidateId, aiAccount, ownerId],
      )).firstOrNull;
      if (row == null) {
        return err<Map<String, Object?>>(
          FailureCode.notFound,
          'Candidate not found',
        );
      }
      if (row['status'] != 'candidate') {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'Candidate already decided',
        );
      }
      final proposed = await tx.query(
        '''SELECT payload FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='commitment_candidate' AND stable_source_id=? AND source_revision=1
ORDER BY instance_seq DESC, id DESC LIMIT 1''',
        [ownerId, aiProfileId, 'cand:$candidateId'],
      );
      if (proposed.isEmpty) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'Candidate not proposed',
        );
      }
      final payload = (jsonDecode(proposed.single['payload']! as String) as Map)
          .cast<String, Object?>();
      if (payload['contentVersion'] != expectedVersion) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'candidate_version_stale',
        );
      }
      final superseded = await tx.query(
        '''SELECT 1 FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='commitment_candidate' AND kind='commitment_candidate.superseded'
AND json_extract(payload, '\$.oldCandidateId')=? LIMIT 1''',
        [ownerId, aiProfileId, candidateId],
      );
      if (superseded.isNotEmpty) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'candidate_superseded',
        );
      }
      final withdrawn = await tx.query(
        '''SELECT payload FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='commitment_candidate' AND kind='commitment_candidate.withdrawn' ''',
        [ownerId, aiProfileId],
      );
      for (final row in withdrawn) {
        final p = (jsonDecode(row['payload']! as String) as Map)
            .cast<String, Object?>();
        final affected =
            (p['affectedCandidates'] as List?)?.whereType<String>() ??
            const <String>[];
        if (affected.contains(candidateId)) {
          return err<Map<String, Object?>>(
            FailureCode.conflict,
            'candidate_withdrawn',
          );
        }
      }
      final tombs = await deleteWatermarkTombstonedIdsInTx(
        tx,
        ownerId: ownerId,
        kind: DeleteWatermarkKind.memory,
      );
      final sourceMessageId = payload['sourceMessageId'] as String? ?? '';
      if (sourceMessageId.isNotEmpty &&
          tombs.contains(
            memorySourceTombstoneKey('owner_message', sourceMessageId),
          )) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'candidate_withdrawn',
        );
      }
      if (sourceMessageId.isNotEmpty) {
        final messageRows = await tx.query(
          'SELECT revision, recalled_at FROM messages WHERE message_id=? LIMIT 1',
          [sourceMessageId],
        );
        if (messageRows.isNotEmpty) {
          if (messageRows.single['recalled_at'] != null) {
            return err<Map<String, Object?>>(
              FailureCode.conflict,
              'candidate_withdrawn',
            );
          }
          final currentRevision = messageRows.single['revision'] as int? ?? 0;
          if (currentRevision !=
              (payload['sourceMessageRevision'] as int? ?? 1)) {
            return err<Map<String, Object?>>(
              FailureCode.conflict,
              'candidate_version_stale',
            );
          }
        }
      }

      final decided = confirm
          ? await _commitments.confirmCandidateInTransaction(
              tx,
              ownerAccountId: ownerId,
              aiAccountId: aiAccount,
              commitmentId: candidateId,
              now: now,
            )
          : await _commitments.rejectCandidateInTransaction(
              tx,
              ownerAccountId: ownerId,
              aiAccountId: aiAccount,
              commitmentId: candidateId,
              now: now,
            );
      if (decided.isErr) return decided;
      final event = await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'commitment_candidate',
        stableSourceId: eventKey,
        sourceRevision: 1,
        kind: confirm
            ? 'commitment_candidate.confirmed'
            : 'commitment_candidate.rejected',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grant.revision,
        payload: <String, Object?>{
          'candidateId': candidateId,
          'contentVersion': expectedVersion,
          'requestKey': requestKey,
        },
      );
      if (event.isErr) {
        throw StateError(
          'Candidate decision event conflict: ${event.failureOrNull!.message}',
        );
      }
      return Ok(<String, Object?>{
        'status': confirm ? 'confirmed' : 'rejected',
        'candidateId': candidateId,
        'commitment': decided.value['commitment'],
      });
    });
  }

  /// 候选更新：旧版本确认失效（行保留至现有 candidate TTL；不静默取消正式约定）。
  Future<Result<void>> supersedeCandidate({
    required String ownerId,
    required String aiProfileId,
    required String oldCandidateId,
    required String newCandidateId,
    required String newContentVersion,
    String? sourceMessageId,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismBoundaryWillMode.pilot) {
      return err(FailureCode.forbidden, 'Candidate updates are pilot-only');
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return err(FailureCode.forbidden, 'No active owner-AI direct grant');
    }
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'commitment_candidate',
      stableSourceId: 'cand-superseded:$oldCandidateId:$newCandidateId',
      sourceRevision: 1,
      kind: 'commitment_candidate.superseded',
      occurredAt: _now,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: grant.revision,
      payload: <String, Object?>{
        'oldCandidateId': oldCandidateId,
        'newCandidateId': newCandidateId,
        'newContentVersion': newContentVersion,
        'sourceMessageId': ?sourceMessageId,
      },
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(null);
  }

  // -------------------------------------------------------------------------
  // 边界与意愿
  // -------------------------------------------------------------------------

  /// 主人边界（domain='boundary'）。
  Future<Result<InitiativeEntryOutcome>> setBoundary({
    required String ownerId,
    required String aiProfileId,
    required String actionKey,
    String objectKey = 'owner',
    String scopeKey = 'owner_private',
    String mode = 'refuse',
    String reasonCode = 'owner_boundary',
    DateTime? validUntil,
    required String sourceMessageId,
    int sourceMessageRevision = 1,
  }) => _setEntry(
    kind: 'boundary',
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    actionKey: actionKey,
    objectKey: objectKey,
    scopeKey: scopeKey,
    mode: mode,
    reasonCode: reasonCode,
    validUntil: validUntil,
    sourceMessageId: sourceMessageId,
    sourceMessageRevision: sourceMessageRevision,
  );

  /// 她的意愿（domain='will'，她说过“不”的事）。
  Future<Result<InitiativeEntryOutcome>> setWill({
    required String ownerId,
    required String aiProfileId,
    required String actionKey,
    String objectKey = 'owner',
    String scopeKey = 'owner_private',
    String mode = 'refuse',
    String reasonCode = 'ai_refusal',
    DateTime? validUntil,
    required String sourceMessageId,
    int sourceMessageRevision = 1,
  }) => _setEntry(
    kind: 'will',
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    actionKey: actionKey,
    objectKey: objectKey,
    scopeKey: scopeKey,
    mode: mode,
    reasonCode: reasonCode,
    validUntil: validUntil,
    sourceMessageId: sourceMessageId,
    sourceMessageRevision: sourceMessageRevision,
  );

  Future<Result<InitiativeEntryOutcome>> _setEntry({
    required String kind,
    required String ownerId,
    required String aiProfileId,
    required String actionKey,
    required String objectKey,
    required String scopeKey,
    required String mode,
    required String reasonCode,
    required DateTime? validUntil,
    required String sourceMessageId,
    required int sourceMessageRevision,
  }) async {
    if (actionKey.trim().isEmpty || sourceMessageId.trim().isEmpty) {
      return err(
        FailureCode.invalidArgument,
        'actionKey/sourceMessageId required',
      );
    }
    if (mode != 'refuse' && mode != 'defer') {
      return err(FailureCode.invalidArgument, 'mode must be refuse or defer');
    }
    final effective = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (effective != OrganismBoundaryWillMode.pilot) {
      return Ok(const InitiativeEntryOutcome(key: '', skipped: true));
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return Ok(const InitiativeEntryOutcome(key: '', skipped: true));
    }
    final tombs = await _tombstonedSourceKeys(ownerId);
    if (tombs.contains(
      memorySourceTombstoneKey('owner_message', sourceMessageId),
    )) {
      return Ok(const InitiativeEntryOutcome(key: '', skipped: true));
    }
    final key = initiativeKey(actionKey, objectKey, scopeKey);
    final stableId = '$kind:$key';
    final latest = await _latestEventFor(stableId, ownerId, aiProfileId);
    final now = _now;
    final payload = <String, Object?>{
      'key': key,
      'actionKey': actionKey,
      'objectKey': objectKey,
      'scopeKey': scopeKey,
      'mode': mode,
      'reasonCode': reasonCode,
      'validFrom': now.toIso8601String(),
      'validUntil': validUntil?.toUtc().toIso8601String(),
      'sourceMessageId': sourceMessageId,
      'sourceMessageRevision': sourceMessageRevision,
    };
    var version = 1;
    if (latest != null) {
      final previousPayload = latest.payload;
      if (previousPayload['mode'] == payload['mode'] &&
          previousPayload['reasonCode'] == payload['reasonCode'] &&
          previousPayload['validUntil'] == payload['validUntil'] &&
          previousPayload['actionKey'] == payload['actionKey'] &&
          previousPayload['objectKey'] == payload['objectKey'] &&
          previousPayload['scopeKey'] == payload['scopeKey']) {
        // 同一来源的重复提交：幂等，不提升版本。
        return Ok(
          InitiativeEntryOutcome(
            key: key,
            version: latest.sourceRevision,
            duplicate: true,
          ),
        );
      }
      if (previousPayload['sourceMessageId'] == payload['sourceMessageId'] &&
          previousPayload['sourceMessageRevision'] ==
              payload['sourceMessageRevision'] &&
          previousPayload['mode'] != payload['mode']) {
        // 同一来源改变拒绝/暂缓语义：按新版本替换。
        version = latest.sourceRevision + 1;
      } else {
        // 不同来源：按来源代次递增，撤回/删除旧来源不会误伤仍有效的新版本。
        final previousGeneration =
            previousPayload['sourceGeneration'] as int? ?? 1;
        version = previousGeneration + 1;
      }
    }
    payload['version'] = version;
    payload['sourceGeneration'] = version;
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: kind,
      stableSourceId: stableId,
      sourceRevision: version,
      kind: kind == 'boundary' ? 'boundary.set' : 'will.refused',
      occurredAt: now,
      evidenceLevel: kind == 'boundary' ? 'owner_action' : 'host_decision',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: sourceMessageId,
      payload: payload,
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(InitiativeEntryOutcome(key: key, version: version));
  }

  /// 主人解除某项边界（合理恢复）。
  Future<Result<InitiativeEntryOutcome>> revokeBoundary({
    required String ownerId,
    required String aiProfileId,
    required String key,
    required String sourceMessageId,
  }) => _cancelEntry(
    kind: 'boundary',
    eventKind: 'boundary.revoked',
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    key: key,
    sourceMessageId: sourceMessageId,
  );

  /// 新的明确许可更新相同范围内的意愿（合理恢复后可做）。
  Future<Result<InitiativeEntryOutcome>> reinstateWill({
    required String ownerId,
    required String aiProfileId,
    required String key,
    required String sourceMessageId,
  }) => _cancelEntry(
    kind: 'will',
    eventKind: 'will.reinstated',
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    key: key,
    sourceMessageId: sourceMessageId,
  );

  Future<Result<InitiativeEntryOutcome>> _cancelEntry({
    required String kind,
    required String eventKind,
    required String ownerId,
    required String aiProfileId,
    required String key,
    required String sourceMessageId,
  }) async {
    final effective = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (effective != OrganismBoundaryWillMode.pilot) {
      return Ok(const InitiativeEntryOutcome(key: '', skipped: true));
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return Ok(const InitiativeEntryOutcome(key: '', skipped: true));
    }
    final latest = await _latestEventFor('$kind:$key', ownerId, aiProfileId);
    if (latest == null) {
      return Ok(InitiativeEntryOutcome(key: key, skipped: true));
    }
    final version = latest.sourceRevision + 1;
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: kind,
      stableSourceId: '$kind:$key:${eventKind.split('.').last}:$version',
      sourceRevision: version,
      kind: eventKind,
      occurredAt: _now,
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: sourceMessageId,
      payload: <String, Object?>{
        'key': key,
        'version': version,
        'sourceMessageId': sourceMessageId,
      },
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(InitiativeEntryOutcome(key: key, version: version));
  }

  // -------------------------------------------------------------------------
  // 她自己的承诺
  // -------------------------------------------------------------------------

  /// AI 明确承诺（只从真实发出的消息产生待办）。
  Future<Result<PromiseOutcome>> recordPromise({
    required String ownerId,
    required String aiProfileId,
    required String messageId,
    required String text,
    required DateTime occurredAt,
    required String deliveryEvidence,
    int messageRevision = 1,
    DateTime? dueAt,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismBoundaryWillMode.pilot) {
      return Ok(const PromiseOutcome(reason: 'switch_off'));
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) return Ok(const PromiseOutcome(reason: 'no_grant'));
    if (deliveryEvidence == 'unsent') {
      return Ok(const PromiseOutcome(reason: 'unsent_reply'));
    }
    if (deliveryEvidence != 'sent' && deliveryEvidence != 'unknown') {
      return err(
        FailureCode.invalidArgument,
        'deliveryEvidence must be sent/unknown/unsent',
      );
    }
    final draft = extractPromiseDraft(
      text,
      now: occurredAt.toUtc(),
      dueAt: dueAt,
    );
    if (draft == null) {
      return Ok(const PromiseOutcome(reason: 'no_explicit_promise'));
    }
    final promiseId = initiativePromiseId(messageId);
    final existing = await _latestEventFor(
      'promise:$promiseId',
      ownerId,
      aiProfileId,
    );
    if (existing != null) {
      return Ok(
        PromiseOutcome(
          promiseId: promiseId,
          state: 'duplicate',
          duplicate: true,
        ),
      );
    }
    final initialState = deliveryEvidence == 'unknown'
        ? 'pending_review'
        : 'todo';
    final evidence = deliveryEvidence == 'sent'
        ? 'host_receipt'
        : 'host_decision';
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'will',
      stableSourceId: 'promise:$promiseId',
      sourceRevision: 1,
      kind: 'will.promise_made',
      occurredAt: occurredAt,
      evidenceLevel: evidence,
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: messageId,
      payload: <String, Object?>{
        'promiseId': promiseId,
        'dueAt': draft.dueAt?.toUtc().toIso8601String(),
        'actionKey': draft.actionKey,
        'objectKey': 'owner',
        'scopeKey': 'owner_private',
        'sourceMessageId': messageId,
        'sourceMessageRevision': messageRevision,
        'occurredAt': occurredAt.toUtc().toIso8601String(),
        'evidenceLevel': evidence,
        'initialState': initialState,
      },
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(PromiseOutcome(promiseId: promiseId, state: initialState));
  }

  /// 明确履行（只有真实回执才能 fulfilled）。
  Future<Result<void>> fulfillPromise({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    String? sourceMessageId,
  }) => _promiseState(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    promiseId: promiseId,
    state: 'fulfilled',
    sourceMessageId: sourceMessageId,
  );

  /// 明确失败才记失约；未回复/拒绝授权/取消任务/系统故障不得调用本方法。
  Future<Result<void>> failPromise({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    required String reasonCode,
  }) => _promiseState(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    promiseId: promiseId,
    state: 'failed',
    reasonCode: reasonCode,
  );

  /// 主人取消（不算失约）。
  Future<Result<void>> cancelPromise({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    String reasonCode = 'owner_cancelled',
  }) => _promiseState(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    promiseId: promiseId,
    state: 'cancelled',
    reasonCode: reasonCode,
  );

  /// 结果未知（不算失约，待核）。
  Future<Result<void>> markPromiseUnknown({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    String reasonCode = 'result_unknown',
  }) => _promiseState(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    promiseId: promiseId,
    state: 'unknown',
    reasonCode: reasonCode,
  );

  /// 明确进入待核（投递/结果未知）。
  Future<Result<void>> markPromisePendingReview({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    String reasonCode = 'pending_review',
  }) => _promiseState(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    promiseId: promiseId,
    state: 'pending_review',
    reasonCode: reasonCode,
  );

  Future<Result<void>> _promiseState({
    required String ownerId,
    required String aiProfileId,
    required String promiseId,
    required String state,
    String? reasonCode,
    String? sourceMessageId,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != OrganismBoundaryWillMode.pilot) {
      return err(FailureCode.forbidden, 'Promise decisions are pilot-only');
    }
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) {
      return err(FailureCode.forbidden, 'No active owner-AI direct grant');
    }
    final existing = await _latestEventFor(
      'promise:$promiseId',
      ownerId,
      aiProfileId,
    );
    if (existing == null) {
      return err(FailureCode.notFound, 'Promise not found');
    }
    final result = await events.recordEvent(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'will',
      stableSourceId: 'promise:$promiseId:$state',
      sourceRevision: 1,
      kind: 'will.promise_$state',
      occurredAt: _now,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: grant.revision,
      causeId: sourceMessageId,
      payload: <String, Object?>{
        'promiseId': promiseId,
        'reasonCode': ?reasonCode,
        'sourceMessageId': ?sourceMessageId,
      },
    );
    if (result.isErr) {
      return err(result.failureOrNull!.code, result.failureOrNull!.message);
    }
    return Ok(null);
  }

  // -------------------------------------------------------------------------
  // 撤回与恢复
  // -------------------------------------------------------------------------

  /// 撤回/删除来源：写来源墓碑与水位，使派生候选/边界/意愿/承诺按剩余证据重算。
  /// 开关 off/shadow 也执行（删除效果继续）。已确认的正式约定不被静默取消。
  Future<Result<Map<String, Object?>>> withdrawSource({
    required String ownerId,
    required String aiProfileId,
    required String domain,
    required String stableId,
    String reason = 'source_withdrawn',
  }) async {
    if (domain.trim().isEmpty || stableId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, 'domain/stableId required');
    }
    if (!await _instanceMatches(ownerId, aiProfileId)) {
      return Ok(const <String, Object?>{
        'affectedCandidates': <String>[],
        'boundaryKeys': <String>[],
        'willKeys': <String>[],
        'promiseIds': <String>[],
      });
    }
    final now = _now;
    return _database.transaction((tx) async {
      final seq = (await _watermarkInTx(tx, ownerId)) + 1;
      await _deletions.recordDeletionInTx(
        tx,
        ownerId: ownerId,
        scopeKey: 'organism_initiative',
        kind: DeleteWatermarkKind.memory,
        itemId: memorySourceTombstoneKey(domain, stableId),
        sequence: seq,
      );
      final affected = <String>{};
      final boundaryKeys = <String>{};
      final willKeys = <String>{};
      final promiseIds = <String>{};
      final rows = await tx.query(
        '''SELECT source_domain, stable_source_id, kind, payload FROM organism_events
WHERE owner_id=? AND ai_profile_id=? AND audience='owner_private' ''',
        [ownerId, aiProfileId],
      );
      for (final row in rows) {
        final p = (jsonDecode(row['payload']! as String) as Map)
            .cast<String, Object?>();
        final sourceMessageId = p['sourceMessageId'] as String?;
        if (sourceMessageId != stableId) continue;
        switch (row['source_domain']) {
          case 'commitment_candidate':
            if (row['kind'] == 'commitment_candidate.proposed') {
              final id = p['candidateId'] as String?;
              if (id != null) affected.add(id);
            }
          case 'boundary':
            if (row['kind'] == 'boundary.set') {
              final key = p['key'] as String?;
              if (key != null) boundaryKeys.add(key);
            }
          case 'will':
            if (row['kind'] == 'will.refused') {
              final key = p['key'] as String?;
              if (key != null) willKeys.add(key);
            } else if (row['kind'] == 'will.promise_made') {
              final id = p['promiseId'] as String?;
              if (id != null) promiseIds.add(id);
            }
        }
      }
      final result = await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'commitment_candidate',
        stableSourceId: 'cand-withdrawn:$domain:$stableId',
        sourceRevision: 1,
        kind: 'commitment_candidate.withdrawn',
        occurredAt: now,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: await _epochInTx(tx, ownerId, aiProfileId),
        payload: <String, Object?>{
          'domain': domain,
          'stableId': stableId,
          'affectedCandidates': affected.toList()..sort(),
          'boundaryKeys': boundaryKeys.toList()..sort(),
          'willKeys': willKeys.toList()..sort(),
          'promiseIds': promiseIds.toList()..sort(),
          'reason': reason,
        },
      );
      if (result.isErr) {
        throw StateError(
          'Withdraw event conflict: ${result.failureOrNull!.message}',
        );
      }
      return Ok(<String, Object?>{
        'affectedCandidates': affected.toList()..sort(),
        'boundaryKeys': boundaryKeys.toList()..sort(),
        'willKeys': willKeys.toList()..sort(),
        'promiseIds': promiseIds.toList()..sort(),
      });
    });
  }

  // -------------------------------------------------------------------------
  // 投影与决策
  // -------------------------------------------------------------------------

  /// 重放候选、边界、意愿与承诺；无有效授权 → 零候选。
  Future<InitiativeProjection> projectForInstance({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) return InitiativeProjection.empty;
    final ledgerEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final tombs = await _tombstonedSourceKeys(ownerId);
    return projectInitiative(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      events: ledgerEvents,
      now: _now,
      currentAuthEpoch: grant.revision,
      tombstonedSourceKeys: tombs,
    );
  }

  /// 决策：对象/动作/范围必须完全匹配；撤权 → authorization_required。
  Future<BoundaryDecision> decideForInstance({
    required String ownerId,
    required String aiProfileId,
    required String actionKey,
    String objectKey = 'owner',
    String scopeKey = 'owner_private',
  }) async {
    final grant = await _activeGrant(ownerId, aiProfileId);
    final projection = grant == null
        ? InitiativeProjection.empty
        : await projectForInstance(ownerId: ownerId, aiProfileId: aiProfileId);
    return decideInitiative(
      projection: projection,
      actionKey: actionKey,
      objectKey: objectKey,
      scopeKey: scopeKey,
      now: _now,
      authorizationActive: grant != null,
    );
  }

  // -------------------------------------------------------------------------
  // 内部
  // -------------------------------------------------------------------------

  Future<OrganismEvent?> _latestEventFor(
    String stableSourceId,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      stableSourceId: stableSourceId,
    );
    return rows.isEmpty ? null : rows.last;
  }

  Future<int> _watermarkInTx(Tx tx, String ownerId) async {
    final rows = await tx.query(
      'SELECT sequence FROM owner_delete_watermarks WHERE owner_id=? AND scope_key=? AND kind=?',
      [ownerId, 'organism_initiative', DeleteWatermarkKind.memory.name],
    );
    return rows.isEmpty ? 0 : (rows.single['sequence'] as int? ?? 0);
  }

  Future<int> _epochInTx(Tx tx, String ownerId, String aiProfileId) async {
    final rows = await tx.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [ownerId, aiProfileId],
    );
    return rows.isEmpty ? 0 : (rows.single['revision'] as int? ?? 0);
  }
}
