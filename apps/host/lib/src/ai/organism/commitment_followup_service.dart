/// 约定追问投影的宿主服务（PR-1 提交 C）。
///
/// 职责边界：
/// * 读"当前合法约定状态"（`companion_commitments` 当前有效排期代次）→ 事实；
/// * 事件账本对齐（[OrganismEventStore]；开关 off 的实例不采集）；
/// * 追问候选 = 纯函数投影（[projectCommitmentFollowups]）+ 已追问根集合 +
///   删除水位/撤权屏蔽；
/// * 提交事务内复验（[followupCommitVerdictInTx]）与唯一占位
///   （[markFollowupAskedInTx]：`organism_commitment_followups` 主键 = 根 id，
///   只挂根、不挂代次，改期不重新发放次数）；
/// * 关闭 / 非试点实例废弃试点遗留待发正文（[discardPendingPilotBodies]）。
///
/// 不调用模型、不发消息、不消耗配额；所有写操作只发生在调用方事务或事件账本
/// 自己的事务里。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../companion/companion_support.dart';
import 'commitment_followup_projection.dart';
import 'organism_commitment_switch.dart';
import 'organism_events.dart';

/// 约定追问投影服务。
final class OrganismCommitmentFollowups {
  OrganismCommitmentFollowups({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required OrganismCommitmentSwitch config,
    OrganismEventStore? events,
    this.grantActiveInTx,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       config = config,
       events = events ?? OrganismEventStore(database: database, clock: clock);

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;

  /// 开关配置（解析自 `JINGYU_ORGANISM_COMMITMENT_PROJECTION`）。
  final OrganismCommitmentSwitch config;

  /// 事件账本（只追加 + 只读重放）。
  final OrganismEventStore events;

  /// 可选授权探针（组合根注入 `OwnerAiDirectConsent.resolveForAiInTx`）；
  /// 未注入时退化为同口径 SQL（owner_ai_direct_grants + 直连会话 + 账号状态）。
  final Future<bool> Function(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  })?
  grantActiveInTx;

  /// 该实例上的有效模式（pilot 只对匹配的 owner + ai 生效，其余按 off）。
  OrganismCommitmentMode modeFor({
    required String ownerId,
    required String aiProfileId,
  }) => config.effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId);

  // ---------------------------------------------------------------------------
  // 采集：约定状态变更事件（业务事务内挂点）
  // ---------------------------------------------------------------------------

  /// 约定域写入口的宿主事件出口（与 `CommitmentService.onCommitmentEvent`
  /// 同签名）。必须在业务事务内调用，只使用传入的 [tx]。
  ///
  /// off 实例（含 pilot 未匹配的实例）不采集，直接返回；没有 `ai_profile`
  /// 映射的 AI 账号不属于任何 organism 实例，同样不采集。同键异内容抛出，
  /// 让业务事务整体回滚而不是静默丢事件。
  Future<void> recordCommitmentEventInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String commitmentId,
    required String transition,
    required int revision,
    required String status,
    required int scheduleGeneration,
    required String scheduleId,
    required String startsAt,
    String? endsAt,
    required int utcOffsetMinutes,
    String? causeId,
    DateTime? occurredAt,
  }) async {
    final profileId = await _profileIdForAccountInTx(tx, aiAccountId);
    if (profileId == null) return;
    if (modeFor(ownerId: ownerAccountId, aiProfileId: profileId) ==
        OrganismCommitmentMode.off) {
      return;
    }
    // I6 采集准入（GPT 2026-12-24 收口点 1 裁决）：shadow 与 pilot 共用同一道
    // 授权门禁。写入事件就是持久化采集，所以必须在写入前校验：有效直连授权、
    // 实例归属、owner 私聊 scope；无授权 / 已撤权 / 授权不明确 → 零新增事件。
    if (!await _grantActiveInTx(
      tx,
      ownerId: ownerAccountId,
      aiProfileId: profileId,
    )) {
      return;
    }
    final sourceIds = await _sourceMessageIdsInTx(tx, commitmentId);
    final result = await events.recordEventInTx(
      tx,
      ownerId: ownerAccountId,
      aiProfileId: profileId,
      sourceDomain: OrganismCommitmentEvents.companionDomain,
      stableSourceId: commitmentId,
      sourceRevision: revision,
      kind: OrganismCommitmentEvents.kindFor(transition),
      causeId: causeId,
      occurredAt: occurredAt ?? _clock.now().toUtc(),
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: await _authEpochInTx(tx, ownerAccountId, profileId),
      payload: commitmentEventPayload(
        status: status,
        revision: revision,
        scheduleGeneration: scheduleGeneration,
        scheduleId: scheduleId,
        startsAt: startsAt,
        endsAt: endsAt,
        utcOffsetMinutes: utcOffsetMinutes,
        sourceMessageIds: sourceIds,
      ),
    );
    if (result.isErr) {
      throw StateError(
        'Organism commitment event conflict: ${result.failureOrNull!.code.name}',
      );
    }
  }

  /// 把业务行当前状态回填/对齐进事件账本（幂等）。
  ///
  /// 用于开关打开前已存在的约定、以及错过挂点的历史数据；只补记缺失的
  /// `(根, revision)` 事件，不改写既有事件。off 实例不做任何事。
  Future<int> syncCommitmentEvents({
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (modeFor(ownerId: ownerId, aiProfileId: aiProfileId) ==
        OrganismCommitmentMode.off) {
      return 0;
    }
    return _database.transaction((tx) async {
      final account = await _accountForProfileInTx(tx, aiProfileId);
      if (account == null) return 0;
      if (!await _grantActiveInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      )) {
        return 0;
      }
      // 重新授权后使用新授权代次，禁止补采未授权期间的经历：事件账本里一旦
      // 存在旧代次（authEpoch < 当前代次），说明期间发生过撤权，本次不回填；
      // 之后只有业务事务里的新变更（带新代次）才会进入账本。
      final currentEpoch = await _authEpochInTx(tx, ownerId, aiProfileId);
      final olderEpoch = await tx.query(
        'SELECT 1 FROM organism_events WHERE owner_id=? AND ai_profile_id=? '
        'AND auth_epoch<? LIMIT 1',
        [ownerId, aiProfileId, currentEpoch],
      );
      if (olderEpoch.isNotEmpty) return 0;
      // 回填边界（GPT 收口点 1）：只补记"授权生效之后"发生的变更，未授权期间
      // 的经历不补采。授权时间取直连授权行的 updated_at（代次递增时递增）。
      final authorizedSinceMs = await _grantUpdatedAtMsInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      final rows = await tx.query(
        'SELECT * FROM companion_commitments '
        'WHERE owner_account_id=? AND ai_account_id=? ORDER BY id',
        [ownerId, account],
      );
      var recorded = 0;
      for (final row in rows) {
        final root = row['id']! as String;
        final revision = row['revision']! as int;
        final rowUpdatedMs =
            DateTime.tryParse(
              row['updated_at'] as String? ?? '',
            )?.millisecondsSinceEpoch ??
            0;
        if (rowUpdatedMs < authorizedSinceMs) continue;
        final already = await tx.query(
          'SELECT 1 FROM organism_events WHERE owner_id=? AND ai_profile_id=? '
          'AND source_domain=? AND stable_source_id=? AND source_revision=?',
          [
            ownerId,
            aiProfileId,
            OrganismCommitmentEvents.companionDomain,
            root,
            revision,
          ],
        );
        if (already.isNotEmpty) continue;
        final status = row['status']! as String;
        final transition = switch (status) {
          'candidate' => 'candidate',
          'confirmed' => 'confirmed',
          'cancelled' => 'cancelled',
          'completed' => 'completed',
          _ => null,
        };
        if (transition == null) continue;
        final generation = row['schedule_generation']! as int;
        final updatedAt =
            DateTime.tryParse(row['updated_at'] as String? ?? '') ??
            _clock.now().toUtc();
        final result = await events.recordEventInTx(
          tx,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          sourceDomain: OrganismCommitmentEvents.companionDomain,
          stableSourceId: root,
          sourceRevision: revision,
          kind: OrganismCommitmentEvents.kindFor(transition),
          occurredAt: updatedAt,
          evidenceLevel: 'owner_action',
          audience: 'owner_private',
          authEpoch: await _authEpochInTx(tx, ownerId, aiProfileId),
          payload: commitmentEventPayload(
            status: status,
            revision: revision,
            scheduleGeneration: generation,
            scheduleId: '$root-g$generation',
            startsAt: row['starts_at']! as String,
            endsAt: row['ends_at'] as String?,
            utcOffsetMinutes: row['utc_offset_minutes']! as int,
            sourceMessageIds: _decodeIds(row['source_message_ids']),
          ),
        );
        if (result.isErr) {
          throw StateError('Organism commitment event sync conflict');
        }
        if (!result.value.duplicate) recorded++;
      }
      return recorded;
    });
  }

  // ---------------------------------------------------------------------------
  // 投影：当前有效追问候选
  // ---------------------------------------------------------------------------

  /// 当前可追问候选（只读；off 实例返回空）。
  ///
  /// 候选顺序：锚点早的优先，其次按根 id。每条根至多一条。
  Future<List<CommitmentFollowupCandidate>> candidates({
    required String ownerId,
    required String aiProfileId,
    required DateTime now,
  }) async {
    if (modeFor(ownerId: ownerId, aiProfileId: aiProfileId) ==
        OrganismCommitmentMode.off) {
      return const <CommitmentFollowupCandidate>[];
    }
    return _database.transaction((tx) async {
      final account = await _accountForProfileInTx(tx, aiProfileId);
      if (account == null) return const <CommitmentFollowupCandidate>[];
      // 撤权立即退出候选：没有有效的 owner↔AI 直连授权就不产生主动追问。
      if (!await _grantActiveInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      )) {
        return const <CommitmentFollowupCandidate>[];
      }
      final facts = await _factsInTx(
        tx,
        ownerId: ownerId,
        aiAccountId: account,
        aiProfileId: aiProfileId,
      );
      // 只认"当前授权代次下观察到的事实"：撤权后重新授权使用新代次，旧代次
      // 事件不复活旧候选；未授权期间的业务变更也不会被补采成候选依据。
      final currentEpoch = await _authEpochInTx(tx, ownerId, aiProfileId);
      final observed = await _currentEpochFactKeysInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        currentEpoch: currentEpoch,
      );
      final authorizedFacts = [
        for (final fact in facts)
          if (observed.contains('${fact.rootCommitmentId}@${fact.revision}'))
            fact,
      ];
      final asked = await _askedRootSetInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
      final blocked = await _blockedRootsInTx(
        tx,
        ownerId: ownerId,
        facts: facts,
      );
      return projectCommitmentFollowups(
        facts: authorizedFacts,
        askedRootIds: asked,
        blockedRootIds: blocked,
        observedAt: now,
      );
    });
  }

  /// 当前合法约定事实（业务行口径；标题已解密）。诊断 / 一致性测试用。
  Future<List<CommitmentFollowupFact>> factsFor({
    required String ownerId,
    required String aiProfileId,
  }) async => _database.transaction((tx) async {
    final account = await _accountForProfileInTx(tx, aiProfileId);
    if (account == null) return const <CommitmentFollowupFact>[];
    return _factsInTx(
      tx,
      ownerId: ownerId,
      aiAccountId: account,
      aiProfileId: aiProfileId,
    );
  });

  /// 由事件重放折叠出的约定事实（只读；零外部动作）。一致性测试用。
  Future<List<CommitmentFollowupFact>> replayedFactsFor({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final log = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: OrganismCommitmentEvents.companionDomain,
    );
    return replayCommitmentFacts(log);
  }

  /// 已成功追问的根集合（按根，不按代次）。
  Future<Set<String>> askedRootsFor({
    required String ownerId,
    required String aiProfileId,
  }) async => _database.transaction(
    (tx) => _askedRootSetInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId),
  );

  // ---------------------------------------------------------------------------
  // 投递事务内：复验 + 唯一占位
  // ---------------------------------------------------------------------------

  /// 提交事务内复验一个约定追问引用是否仍然有效。
  ///
  /// 返回 null 表示仍有效、可以发送；否则返回稳定终态 reason（调用方据此把
  /// 槽位标记为 terminal，丢弃正文、释放配额、不写占位）：
  /// * `cancelled_followup`：约定已取消 / 完成 / 不再是 confirmed；
  /// * `superseded_followup`：已改期（代次不再匹配）或锚点不再满足；
  /// * `revoked_followup`：实例不处于 pilot（开关关闭 / 不匹配）或授权不活跃；
  /// * `expired_followup_source_deleted`：依据被删 / 删除水位命中 / 约定已不存在；
  /// * `failed_followup_already_asked`：该根已成功追问过（唯一占位拒绝）。
  ///
  /// 只读传入的 [tx]；不写库、不发消息、不消耗配额。
  Future<String?> followupCommitVerdictInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required String ref,
    required DateTime now,
  }) async {
    final parsed = parseCommitmentFollowupRef(ref);
    if (parsed == null) return 'failed_followup_invalid_ref';
    if (modeFor(ownerId: ownerId, aiProfileId: aiProfileId) !=
        OrganismCommitmentMode.pilot) {
      return 'revoked_followup';
    }
    final account = await _accountForProfileInTx(tx, aiProfileId);
    if (account == null) return 'revoked_followup';
    if (!await _grantActiveInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    )) {
      return 'revoked_followup';
    }
    if (await _askedRootInTx(tx, parsed.rootCommitmentId)) {
      return 'failed_followup_already_asked';
    }
    final row = (await tx.query(
      'SELECT * FROM companion_commitments '
      'WHERE id=? AND owner_account_id=? AND ai_account_id=?',
      [parsed.rootCommitmentId, ownerId, account],
    )).firstOrNull;
    if (row == null) return 'expired_followup_source_deleted';
    final status = row['status'] as String;
    if (status != 'confirmed') return 'cancelled_followup';
    if (row['schedule_generation'] as int != parsed.scheduleGeneration) {
      return 'superseded_followup';
    }
    final startsAt = DateTime.tryParse(row['starts_at'] as String? ?? '');
    if (startsAt == null) return 'failed_followup_invalid_fact';
    final endsRaw = row['ends_at'];
    final endsAt = endsRaw is String ? DateTime.tryParse(endsRaw) : null;
    if ((endsAt ?? startsAt).toUtc().isAfter(now.toUtc())) {
      return 'superseded_followup';
    }
    final fact = CommitmentFollowupFact(
      rootCommitmentId: parsed.rootCommitmentId,
      status: status,
      scheduleGeneration: row['schedule_generation'] as int,
      scheduleId: '${parsed.rootCommitmentId}-g${row['schedule_generation']}',
      revision: row['revision']! as int,
      startsAt: startsAt.toUtc(),
      endsAt: endsAt?.toUtc(),
      updatedAt:
          DateTime.tryParse(row['updated_at'] as String? ?? '') ??
          DateTime.utc(1970),
      sourceMessageIds: _decodeIds(row['source_message_ids']),
    );
    final blocked = await _blockedRootsInTx(
      tx,
      ownerId: ownerId,
      facts: [fact],
    );
    if (blocked.contains(parsed.rootCommitmentId)) {
      return 'expired_followup_source_deleted';
    }
    // I6：候选必须是在当前授权代次下被观察到的事实；撤权后重新授权使用新
    // 代次，旧代次的候选不复活（须有新代次下的业务变更才重新进入候选）。
    final currentEpoch = await _authEpochInTx(tx, ownerId, aiProfileId);
    final observed = await _currentEpochFactKeysInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      currentEpoch: currentEpoch,
    );
    if (!observed.contains('${fact.rootCommitmentId}@${fact.revision}')) {
      return 'revoked_followup';
    }
    return null;
  }

  /// 提交事务内写"已追问"唯一占位 + 追问事件。
  ///
  /// `organism_commitment_followups` 主键 = rootCommitmentId：同一根第二次插入
  /// 被忽略并返回 false（调用方必须回滚/抛错，绝不发送第二条追问）。只挂根、
  /// 不挂代次——改期推进 `schedule_generation` 不会重置它。
  ///
  /// 必须在消息写入的同一个事务里调用；返回 false 或抛出都由调用方回滚。
  Future<bool> markFollowupAskedInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required String ref,
    String? slotId,
    String? messageId,
    required DateTime askedAt,
  }) async {
    final parsed = parseCommitmentFollowupRef(ref);
    if (parsed == null) return false;
    final account = await _accountForProfileInTx(tx, aiProfileId);
    if (account == null) return false;
    final row = (await tx.query(
      'SELECT schedule_generation FROM companion_commitments '
      'WHERE id=? AND owner_account_id=? AND ai_account_id=?',
      [parsed.rootCommitmentId, ownerId, account],
    )).firstOrNull;
    if (row == null) return false;
    final generation = row['schedule_generation']! as int;
    if (generation != parsed.scheduleGeneration) return false;
    final scheduleId = '${parsed.rootCommitmentId}-g$generation';
    final inserted = await tx.execute(
      'INSERT OR IGNORE INTO organism_commitment_followups '
      '(root_commitment_id, owner_id, ai_profile_id, schedule_generation, '
      'schedule_id, slot_id, message_id, asked_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [
        parsed.rootCommitmentId,
        ownerId,
        aiProfileId,
        generation,
        scheduleId,
        slotId,
        messageId,
        askedAt.toUtc().toIso8601String(),
      ],
    );
    if (inserted != 1) return false;
    final result = await events.recordEventInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: OrganismCommitmentEvents.followupDomain,
      stableSourceId: parsed.rootCommitmentId,
      sourceRevision: OrganismCommitmentEvents.followupAskedSourceRevision,
      kind: OrganismCommitmentEvents.followupAskedKind,
      causeId: slotId,
      occurredAt: askedAt,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: await _authEpochInTx(tx, ownerId, aiProfileId),
      payload: <String, Object?>{
        'rootCommitmentId': parsed.rootCommitmentId,
        'scheduleGeneration': generation,
        'scheduleId': scheduleId,
        'slotId': slotId,
        'messageId': messageId,
      },
    );
    if (result.isErr) {
      throw StateError('Organism followup event conflict');
    }
    return true;
  }

  /// 已追问根数（诊断 / 测试）。
  Future<int> askedCount(String rootCommitmentId) async =>
      (await _database.query(
            'SELECT COUNT(*) AS c FROM organism_commitment_followups '
            'WHERE root_commitment_id=?',
            [rootCommitmentId],
          )).single['c']!
          as int;

  // ---------------------------------------------------------------------------
  // 开关关闭 / 非试点：废弃试点遗留待发正文
  // ---------------------------------------------------------------------------

  /// 关闭 / 旁路 / 不匹配实例 / 已撤权实例：清掉试点期间保留的追问待发正文
  /// （sealed body），使旧稿不会被投递；槽位本身保留，下一轮按当前开关的路径
  /// 重新生成。
  ///
  /// 撤权时立即作废待发正文（GPT 2026-12-24 收口点 1 裁决）：pilot 实例一旦
  /// 授权不活跃，与 off 实例同样清理；重新授权后不会复活旧稿。
  ///
  /// 只清 `followup_ref` 指向约定追问的生成/延迟尝试；旧 `life_followups`
  /// 路径保留的正文（R3/T2 静默延后复用）不受影响。返回清理的行数。
  Future<int> discardPendingPilotBodies() async {
    return _database.transaction((tx) async {
      if (!await _tableExistsInTx(tx, 'owner_model_proactive') ||
          !await _tableExistsInTx(tx, 'proactive_attempts') ||
          !await _tableExistsInTx(tx, 'proactive_slots')) {
        return 0;
      }
      final rows = await tx.query(
        'SELECT owner_id, ai_profile_id FROM owner_model_proactive',
      );
      var cleared = 0;
      for (final row in rows) {
        final owner = row['owner_id']! as String;
        final ai = row['ai_profile_id']! as String;
        if (modeFor(ownerId: owner, aiProfileId: ai) ==
                OrganismCommitmentMode.pilot &&
            await _grantActiveInTx(tx, ownerId: owner, aiProfileId: ai)) {
          continue;
        }
        cleared += await tx.execute(
          'UPDATE proactive_attempts SET sealed_body=NULL, '
          'body_expires_at=NULL, followup_ref=NULL '
          "WHERE followup_ref LIKE ? AND outcome IN ('generated','deferred') "
          'AND slot_id IN (SELECT slot_id FROM proactive_slots '
          "WHERE owner_id=? AND ai_profile_id=? AND channel='model_proactive')",
          ['$commitmentFollowupRefPrefix%', owner, ai],
        );
      }
      return cleared;
    });
  }

  // ---------------------------------------------------------------------------
  // 内部读取
  // ---------------------------------------------------------------------------

  Future<List<CommitmentFollowupFact>> _factsInTx(
    Tx tx, {
    required String ownerId,
    required String aiAccountId,
    required String aiProfileId,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM companion_commitments '
      'WHERE owner_account_id=? AND ai_account_id=? ORDER BY id',
      [ownerId, aiAccountId],
    );
    final facts = <CommitmentFollowupFact>[];
    for (final row in rows) {
      final root = row['id']! as String;
      final startsAt = DateTime.tryParse(row['starts_at'] as String? ?? '');
      if (startsAt == null) continue;
      final endsRaw = row['ends_at'];
      final endsAt = endsRaw is String ? DateTime.tryParse(endsRaw) : null;
      final generation = row['schedule_generation'] as int? ?? 1;
      facts.add(
        CommitmentFollowupFact(
          rootCommitmentId: root,
          status: row['status']! as String,
          scheduleGeneration: generation,
          scheduleId: '$root-g$generation',
          revision: row['revision'] as int? ?? 1,
          startsAt: startsAt.toUtc(),
          endsAt: endsAt?.toUtc(),
          title: _titleInTx(
            tx,
            ownerId: ownerId,
            aiAccountId: aiAccountId,
            rootCommitmentId: root,
            sealed: row['title']! as String,
          ),
          sourceMessageIds: _decodeIds(row['source_message_ids']),
          updatedAt:
              DateTime.tryParse(row['updated_at'] as String? ?? '') ??
              DateTime.utc(1970),
        ),
      );
    }
    return facts;
  }

  String _titleInTx(
    Tx tx, {
    required String ownerId,
    required String aiAccountId,
    required String rootCommitmentId,
    required String sealed,
  }) {
    final opened = _cipher.decrypt(
      sealed,
      aad: companionAad('companion_commitments', 'title', [
        ownerId,
        aiAccountId,
        rootCommitmentId,
      ]),
    );
    return opened.isOk ? opened.value : '';
  }

  Future<Set<String>> _askedRootSetInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (!await _tableExistsInTx(tx, 'organism_commitment_followups')) {
      return const <String>{};
    }
    final rows = await tx.query(
      'SELECT root_commitment_id FROM organism_commitment_followups '
      'WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    );
    return {for (final row in rows) row['root_commitment_id']! as String};
  }

  Future<bool> _askedRootInTx(Tx tx, String rootCommitmentId) async {
    if (!await _tableExistsInTx(tx, 'organism_commitment_followups')) {
      return false;
    }
    final rows = await tx.query(
      'SELECT 1 FROM organism_commitment_followups WHERE root_commitment_id=?',
      [rootCommitmentId],
    );
    return rows.isNotEmpty;
  }

  /// 当前授权代次下已观察到的事实键（`<root>@<revision>`）。
  ///
  /// 只有带当前 `auth_epoch` 的约定事件才算"重新授权后的有效候选依据"：
  /// 撤权前的旧代次事件不复活旧候选，未授权期间也不补采。
  Future<Set<String>> _currentEpochFactKeysInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required int currentEpoch,
  }) async {
    if (!await _tableExistsInTx(tx, 'organism_events')) {
      return const <String>{};
    }
    final rows = await tx.query(
      'SELECT stable_source_id, source_revision FROM organism_events '
      'WHERE owner_id=? AND ai_profile_id=? AND source_domain=? '
      'AND auth_epoch=?',
      [
        ownerId,
        aiProfileId,
        OrganismCommitmentEvents.companionDomain,
        currentEpoch,
      ],
    );
    return {
      for (final row in rows)
        '${row['stable_source_id']}@${row['source_revision']}',
    };
  }

  /// 屏蔽根：来源消息被删除（消息墓碑）或约定早于 owner 级清除水位（旧备份
  /// 恢复不得复活已删信息）。
  Future<Set<String>> _blockedRootsInTx(
    Tx tx, {
    required String ownerId,
    required List<CommitmentFollowupFact> facts,
  }) async {
    if (facts.isEmpty) return const <String>{};
    var purgeAt = 0;
    if (await _tableExistsInTx(tx, 'owner_delete_watermarks')) {
      final rows = await tx.query(
        'SELECT sequence FROM owner_delete_watermarks '
        "WHERE owner_id=? AND scope_key='account' AND kind='owner'",
        [ownerId],
      );
      if (rows.isNotEmpty) purgeAt = rows.single['sequence'] as int? ?? 0;
    }
    final tombstoned = <String>{};
    if (await _tableExistsInTx(tx, 'owner_delete_tombstones')) {
      final rows = await tx.query(
        'SELECT item_id FROM owner_delete_tombstones '
        "WHERE owner_id=? AND kind='message'",
        [ownerId],
      );
      tombstoned.addAll(rows.map((row) => row['item_id']! as String));
    }
    final blocked = <String>{};
    for (final fact in facts) {
      if (fact.sourceMessageIds.any(tombstoned.contains)) {
        blocked.add(fact.rootCommitmentId);
        continue;
      }
      if (purgeAt > 0 &&
          fact.updatedAt.toUtc().millisecondsSinceEpoch < purgeAt) {
        blocked.add(fact.rootCommitmentId);
      }
    }
    return blocked;
  }

  Future<bool> _grantActiveInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  }) async {
    final probe = grantActiveInTx;
    if (probe != null) {
      return probe(tx, ownerId: ownerId, aiProfileId: aiProfileId);
    }
    if (!await _tableExistsInTx(tx, 'owner_ai_direct_grants')) return false;
    final rows = await tx.query(
      '''
SELECT g.conversation_id FROM owner_ai_direct_grants g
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
    return rows.length == 1;
  }

  Future<String?> _profileIdForAccountInTx(Tx tx, String aiAccountId) async {
    if (!await _tableExistsInTx(tx, 'ai_profile')) return null;
    final rows = await tx.query(
      'SELECT id FROM ai_profile WHERE account_id=?',
      [aiAccountId],
    );
    return rows.length == 1 ? rows.single['id']! as String : null;
  }

  Future<String?> _accountForProfileInTx(Tx tx, String aiProfileId) async {
    if (!await _tableExistsInTx(tx, 'ai_profile')) return null;
    final rows = await tx.query(
      'SELECT account_id FROM ai_profile WHERE id=?',
      [aiProfileId],
    );
    return rows.length == 1 ? rows.single['account_id']! as String : null;
  }

  Future<int> _authEpochInTx(Tx tx, String ownerId, String aiProfileId) async {
    if (!await _tableExistsInTx(tx, 'owner_ai_direct_grants')) return 0;
    final rows = await tx.query(
      'SELECT revision FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [ownerId, aiProfileId],
    );
    return rows.isEmpty ? 0 : (rows.single['revision'] as int? ?? 0);
  }

  /// 当前有效授权的生效时刻（毫秒）。无授权行返回 0；代次递增时该时刻递增。
  Future<int> _grantUpdatedAtMsInTx(Tx tx, String ownerId, String aiProfileId) async {
    if (!await _tableExistsInTx(tx, 'owner_ai_direct_grants')) return 0;
    final rows = await tx.query(
      'SELECT updated_at FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [ownerId, aiProfileId],
    );
    if (rows.isEmpty) return 0;
    final raw = rows.single['updated_at'];
    return raw is int ? raw : (raw is num ? raw.toInt() : 0);
  }

  Future<List<String>> _sourceMessageIdsInTx(Tx tx, String commitmentId) async {
    final rows = await tx.query(
      'SELECT source_message_ids FROM companion_commitments WHERE id=?',
      [commitmentId],
    );
    if (rows.isEmpty) return const <String>[];
    return _decodeIds(rows.single['source_message_ids']);
  }

  static List<String> _decodeIds(Object? raw) {
    if (raw is! String) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return [
        for (final item in decoded)
          if (item is String) item,
      ];
    } on FormatException {
      return const <String>[];
    }
  }

  static Future<bool> _tableExistsInTx(Tx tx, String name) async {
    final rows = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [name],
    );
    return rows.isNotEmpty;
  }
}
