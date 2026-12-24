import 'package:jingyu_core/jingyu_core.dart';

import '../../../world_snapshot_port.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../organism/life_short_term_projection.dart';
import '../organism/organism_commitment_switch.dart';
import '../organism/organism_events.dart';

/// PR-2B 起只读：从 organism 事件账本重放生活事实，投影出短期 P2（当前心情 /
/// 能量 / 近期关注话题），外加世界快照的「当前所在」。
///
/// **绝不再写人格修订、不写水位**：存储层人格卡不再承载动态短期状态；存量旧卡
/// 上的动态键由 `filterStoredDynamicP2` 在提示读取处统一滤除（未知一律省略）。
///
/// 撤权后存量事件不得复活为投影：仅当当前存在有效直连授权、且最新事件的授权代次
/// 与当前授权代次一致时才返回非空投影。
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

  void attachWorldSnapshotPort(WorldSnapshotPort? port) =>
      _worldSnapshots = port;

  /// 返回 (owner, ai) 当前的短期 P2 投影。
  ///
  /// 只有 `pilot:<ownerId>:<aiProfileId>` 完全匹配的实例才注入投影（与 PR-1
  /// 的灰度语义一致）：`off` 不采集也不注入；`shadow` 只登记事件、可重放，
  /// **不改变提示**；pilot 未匹配的实例一律按 off。无有效授权、已撤权（授权代次
  /// 变化）或无窗口内新鲜事实时返回空 map。「当前所在」仅在解析得到世界快照
  /// 房间名时出现；未知一律省略。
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
    final events = await this.events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'life',
    );
    if (events.isEmpty) return const <String, String>{};
    // 撤权/重新授权后旧代次事件一律不复活。
    if (events.last.authEpoch != grant.revision) {
      return const <String, String>{};
    }
    final facts = replayLifeFacts(events);
    final projected = Map<String, String>.of(
      projectLifeShortTerm(facts: facts, observedAt: clock.now()),
    );
    if (projected.isEmpty) return const <String, String>{};
    final location = await _worldLocationFact(ownerId, grant.aiAccountId);
    if (location != null) projected['当前所在'] = location;
    return Map<String, String>.unmodifiable(projected);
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

  /// 该 AI 当前所在房间的事实标签（房间名，≤32 字）。未知一律 null，不编造。
  Future<String?> _worldLocationFact(String owner, String aiAccount) async {
    final port = _worldSnapshots;
    if (port == null) return null;
    try {
      final snapshot = await port.snapshotFor(
        ownerId: owner,
        selfResidentId: aiAccount,
      );
      if (snapshot.isErr) return null;
      final roomId = snapshot.value.selfRoomId;
      if (roomId == null || roomId.isEmpty) return null;
      for (final room in snapshot.value.rooms) {
        if (room.roomId == roomId) {
          if (room.name.isEmpty) return null;
          final runes = room.name.runes;
          return runes.length <= 32
              ? room.name
              : String.fromCharCodes(runes.take(32));
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
