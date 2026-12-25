import 'package:jingyu_core/jingyu_core.dart';

import '../../../world_snapshot_port.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../context/activity_evidence.dart';
import '../context/presence_facts.dart';
import '../organism/life_short_term_projection.dart';
import '../organism/organism_commitment_switch.dart';
import '../organism/organism_events.dart';
import '../organism/world_action_projection.dart';

/// PR-2B/2C-3 只读：从 organism 事件账本重放生活事实，投影出短期 P2（当前心情 /
/// 能量 / 近期关注话题），并独立投影世界快照的房间/在场者与世界动作的「当前动作」。
/// 房间不依赖生活事实是否新鲜；房间、当前动作、在场者分别核验、分别省略。
///
/// **绝不再写人格修订、不写水位**：存储层人格卡不再承载动态短期状态；存量旧卡
/// 上的动态键由 `filterStoredDynamicP2` 在提示读取处统一滤除（未知一律省略）。
///
/// 撤权后存量事件不得复活为投影：仅当当前存在有效直连授权、且最新事件的授权代次
/// 与当前授权代次一致时才重放生活事实；旧代次事件不影响独立的在场投影。
final class LifePersonaSync {
  LifePersonaSync({
    required this.database,
    required this.cipher,
    required this.clock,
    OrganismCommitmentSwitch? config,
    OrganismEventStore? events,
  }) : config = config ?? OrganismCommitmentSwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock);

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final OrganismCommitmentSwitch config;
  final OrganismEventStore events;

  WorldSnapshotPort? _worldSnapshots;
  ActivityEvidencePort? _activityEvidence;
  WorldActionProjection? _worldActions;

  void attachWorldSnapshotPort(WorldSnapshotPort? port) =>
      _worldSnapshots = port;

  /// 独立接线：世界动作证据端口（当前权威状态/阶段/时间窗）与世界动作账本投影。
  /// 任一未挂载或失败只省略对应字段，不影响房间/在场者/生活短期事实。
  void attachActivityEvidence(ActivityEvidencePort? port) =>
      _activityEvidence = port;

  void attachWorldActionProjection(WorldActionProjection? projection) =>
      _worldActions = projection;

  /// 返回 (owner, ai) 当前的短期 P2 投影。
  ///
  /// 只有 `pilot:<ownerId>:<aiProfileId>` 完全匹配的实例才注入投影（与 PR-1
  /// 的灰度语义一致）：`off` 不采集也不注入；`shadow` 只登记事件、可重放，
  /// **不改变提示**；pilot 未匹配的实例一律按 off。无有效授权或已撤权时返回空
  /// map；没有新鲜生活事实时仍返回当前合法房间/在场者。「当前所在」「当前动作」
  /// 「在场者」分别独立核验，未知/失败一律省略。
  Future<Map<String, String>> projectedShortTerm({
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (config.effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) !=
        OrganismCommitmentMode.pilot) {
      return const <String, String>{};
    }
    // 有效授权 + 当前授权代次 + AI 账号（世界快照端口需要）。
    final grant = await _activeGrant(ownerId, aiProfileId);
    if (grant == null) return const <String, String>{};
    final projected = <String, String>{};
    final events = await this.events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'life',
    );
    // 撤权/重新授权后旧代次事件一律不复活。没有新鲜生活事实（或只有旧代次
    // 事件）时只跳过心情/能量/关注话题，绝不提前返回而丢掉独立的在场事实。
    if (events.isNotEmpty && events.last.authEpoch == grant.revision) {
      final facts = replayLifeFacts(events);
      projected.addAll(
        projectLifeShortTerm(facts: facts, observedAt: clock.now()),
      );
    }
    projected.addAll(await _presenceFacts(ownerId, aiProfileId, grant));
    return Map<String, String>.unmodifiable(projected);
  }

  /// 房间/在场者来自世界快照，当前动作来自世界动作账本投影 + 当前权威状态；
  /// 三者分别核验、分别失败退化为省略。房间不依赖生活事实是否新鲜。
  Future<Map<String, String>> _presenceFacts(
    String ownerId,
    String aiProfileId,
    ({int revision, String aiAccountId}) grant,
  ) async {
    WorldSnapshot? snapshot;
    final port = _worldSnapshots;
    if (port != null) {
      try {
        final result = await port.snapshotFor(
          ownerId: ownerId,
          selfResidentId: grant.aiAccountId,
          roles: <String, String>{ownerId: 'owner'},
        );
        if (result.isOk) snapshot = result.value;
      } catch (_) {
        // World snapshot is optional presence evidence; omission never fails a reply.
      }
    }

    CurrentActivityEvidence? current;
    final evidence = _activityEvidence;
    if (evidence != null) {
      try {
        current = await evidence.current(
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          aiAccountId: grant.aiAccountId,
        );
      } catch (_) {
        current = null;
      }
    }

    PresenceActionEvidence? projectedAction;
    final projection = _worldActions;
    if (current != null && projection != null) {
      try {
        final facts = await projection.project(
          ownerId: ownerId,
          aiProfileId: aiProfileId,
        );
        for (final fact in facts) {
          final operation = fact.payload['operation'];
          final activity = fact.payload['activity'];
          if (fact.stableSourceId == current.stableSourceId &&
              operation is String &&
              activity is String) {
            projectedAction = PresenceActionEvidence(
              stableSourceId: fact.stableSourceId,
              operation: operation,
              activity: activity,
              state: fact.state,
              sourceRevision: fact.sourceRevision,
              instanceSeq: fact.instanceSeq,
              occurredAt: fact.occurredAt,
            );
            break;
          }
        }
      } catch (_) {
        projectedAction = null;
      }
    }

    final facts = projectPresenceFacts(
      now: clock.now().toUtc(),
      snapshot: snapshot,
      currentActivity: current,
      projectedAction: projectedAction,
    );
    return facts.toShortTermP2();
  }

  Future<({int revision, String aiAccountId})?> _activeGrant(
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await database.query(
      '''
SELECT g.revision AS revision, g.ai_account_id AS ai_account FROM owner_ai_direct_grants g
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
    final revision = rows.single['revision'] as int? ?? 0;
    final account = rows.single['ai_account'] as String;
    return (revision: revision, aiAccountId: account);
  }

}
