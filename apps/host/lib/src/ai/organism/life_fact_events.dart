/// PR-2B：生活域事实 → organism 事件账本（提交 A）。
///
/// 生活引擎的每条活动行 / 离线 gap 行，在生活事实自己的提交事务内同步登记为
/// `organism_events` 的一条 `life` 域事件：stable_source_id = 活动行 id（insert-only，
/// 不可变），source_revision = 1，重放按 instance_seq。写入前复验实例归属、
/// `owner_private` 受众、用途（生活短期投影）与授权代次（有效 owner↔AI 直连授权，
/// 探针与约定域共用 `OwnerAiDirectConsent.resolveForAiInTx`）；无授权 / 已撤权实例
/// 写零事件，生活业务行本身不受影响。
///
/// 载荷只含结构化标签（活动 / 心情 / 能量整数）；绝不包含叙事文本、房间或位置名。
/// 同键异内容 → StateError，回滚整个业务事务，与生活事实写入保持原子。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../life/life_engine.dart';
import '../life/life_rules.dart';
import '../../storage/database.dart';
import 'organism_commitment_switch.dart';
import 'organism_events.dart';

/// 生活域事件常量。
abstract final class OrganismLifeEvents {
  static const String lifeDomain = 'life';
  static const String activityKind = 'life.activity';
  static const String gapKind = 'life.gap';
}

/// 授权探针签名（与约定域 `OrganismCommitmentFollowups.grantActiveInTx` 一致）。
typedef LifeGrantActiveInTx =
    Future<bool> Function(
      Tx tx, {
      required String ownerId,
      required String aiProfileId,
    });

/// 生活域事实事件登记器：在生活事务内调用，全部 IO 走传入的 [Tx]。
final class LifeFactEventRecorder {
  LifeFactEventRecorder({
    required Database database,
    required Clock clock,
    required OrganismCommitmentSwitch config,
    OrganismEventStore? events,
    this.grantActiveInTx,
  }) : config = config,
       events = events ?? OrganismEventStore(database: database, clock: clock);

  /// 独立的生活域开关（`JINGYU_ORGANISM_LIFE_PROJECTION`）。
  final OrganismCommitmentSwitch config;
  final OrganismEventStore events;

  /// I6 授权探针；null 时退化为与约定域同口径的 SQL 校验。
  final LifeGrantActiveInTx? grantActiveInTx;

  /// 记录一条生活事实对应的事件；off / 无授权时静默跳过。
  Future<void> recordLifeFactInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required LifeRecord record,
  }) async {
    // 1) 实例解析：owner + ai_profile 的规范映射必须唯一成立。
    if (!await _instanceMatchesInTx(tx, ownerId, aiProfileId)) return;
    // 2) 开关（含 pilot 实例匹配）；off 实例零采集。
    if (config.effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) ==
        OrganismCommitmentMode.off) {
      return;
    }
    // 3) I6 采集准入：有效直连授权；撤权立即退出。
    if (!await _grantActive(tx, ownerId, aiProfileId)) return;
    final kind = switch (record.kind) {
      LifeRecordKind.activity => OrganismLifeEvents.activityKind,
      LifeRecordKind.gap => OrganismLifeEvents.gapKind,
    };
    // 4) 载荷：只有结构化标签，绝不写叙事文本或位置。
    final payload = <String, Object?>{
      if (record.state case final state?) ...<String, Object?>{
        'activity': lifeActivityLabels[state.activity],
        'mood': lifeMoodLabels[state.mood],
        'energy': state.energy,
      },
    };
    final result = await events.recordEventInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: OrganismLifeEvents.lifeDomain,
      stableSourceId: record.id,
      sourceRevision: 1, // activity_log 行 insert-only，不可变，永远 revision 1。
      kind: kind,
      occurredAt: record.at.toUtc(),
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: await _authEpochInTx(tx, ownerId, aiProfileId),
      payload: payload,
    );
    if (result.isErr) {
      throw StateError(
        'Organism life event conflict: ${result.failureOrNull!.code.name}',
      );
    }
  }

  Future<bool> _instanceMatchesInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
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

  Future<bool> _grantActive(Tx tx, String ownerId, String aiProfileId) async {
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

  Future<int> _authEpochInTx(Tx tx, String ownerId, String aiProfileId) async {
    final rows = await tx.query(
      'SELECT revision FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [ownerId, aiProfileId],
    );
    return rows.isEmpty ? 0 : (rows.single['revision'] as int? ?? 0);
  }

  Future<bool> _tableExistsInTx(Tx tx, String name) async {
    final rows = await tx.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
      [name],
    );
    return rows.isNotEmpty;
  }
}
