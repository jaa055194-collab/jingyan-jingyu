/// FR-37 拜访权限的真实实现：只读查询现有 social 关系表（好友/拉黑/账号可用），
/// 以及 world 自有的 `world_reception_settings`（迁移 907，AI 接待开关）。
///
/// 该策略直接读 `friendships` / `account_blocks` / `account` 表，不 import social 模块
/// 实现文件（遵守模块间只经接口交互的分层规则）。若 social 日后提供正式策略端口，
/// 可用注入的 `VisitAccessPolicy` 替换本类。
///
/// `aiReceivesWhileAbsent` 读取按主人持久化的接待开关（默认开、可关），由
/// `SqliteReceptionSettingsStore` 与路由层写入；未配置过的主人返回默认值 true。
///
/// 契约缺口（未在本切片伪造）：
/// * `isHostPresent`：R3/W5 起优先读 `world_space_runtime`（主人 WebSocket 连接
///   计数 + last_seen TTL）；**无 runtime 行时**保持旧的「账号存在且未禁用」近似
///   以兼容既有测试/未接线连接回调的装配。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'presence.dart';

class DatabaseVisitAccessPolicy implements VisitAccessPolicy {
  DatabaseVisitAccessPolicy({
    required this.database,
    this.clock = const SystemClock(),
    this.hostPresentTtl = const Duration(seconds: 60),
  });

  final Database database;
  final Clock clock;

  /// 主人在线 last_seen 允许的陈旧窗口（连接存活期间由 tick 节流刷新）。
  final Duration hostPresentTtl;

  bool? _hasReceptionTable;
  bool? _hasRuntimeTable;

  static List<String> _pair(String a, String b) =>
      a.compareTo(b) < 0 ? [a, b] : [b, a];

  Future<bool> _active(String accountId) async {
    final rows = await database.query(
      'SELECT 1 FROM account WHERE id = ? AND disabled = 0',
      [accountId],
    );
    return rows.isNotEmpty;
  }

  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async {
    if (visitorId == hostOwnerId) return false;
    if (!await _active(visitorId) || !await _active(hostOwnerId)) return false;
    if (await isBlocked(visitorId, hostOwnerId)) return false;
    final rows = await database.query(
      'SELECT 1 FROM friendships WHERE account_low = ? AND account_high = ?',
      _pair(visitorId, hostOwnerId),
    );
    return rows.isNotEmpty;
  }

  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async {
    // 阻断沿 AI→operator 继承：拉黑某人等于拉黑其名下 AI，反之亦然（C-5）。
    final rows = await database.query(
      '''
WITH left_ids(id) AS (
  SELECT ? UNION SELECT operator_id FROM ai_operator WHERE ai_id = ?
),
right_ids(id) AS (
  SELECT ? UNION SELECT operator_id FROM ai_operator WHERE ai_id = ?
)
SELECT 1 FROM account_blocks
WHERE (blocker IN (SELECT id FROM left_ids) AND target IN (SELECT id FROM right_ids))
   OR (blocker IN (SELECT id FROM right_ids) AND target IN (SELECT id FROM left_ids))
LIMIT 1
''',
      [visitorId, visitorId, hostOwnerId, hostOwnerId],
    );
    return rows.isNotEmpty;
  }

  @override
  Future<bool> isHostPresent(String hostOwnerId) async {
    final hasRuntime =
        _hasRuntimeTable ??
        (await database.query(
          "SELECT 1 FROM sqlite_master WHERE type='table' "
          "AND name='world_space_runtime'",
        )).isNotEmpty;
    _hasRuntimeTable = hasRuntime;
    if (!hasRuntime) return _active(hostOwnerId);
    // 房主空间 = 房主的 home_space_id（未登记时回退账号 id）。
    var spaceId = hostOwnerId;
    final homeRows = await database.query(
      'SELECT home_space_id FROM world_presence WHERE resident_id = ?',
      [hostOwnerId],
    );
    if (homeRows.isNotEmpty && homeRows.single['home_space_id'] is String) {
      spaceId = homeRows.single['home_space_id'] as String;
    }
    final runtimeRows = await database.query(
      'SELECT owner_online, owner_last_seen_at, owner_connections '
      'FROM world_space_runtime WHERE space_id = ?',
      [spaceId],
    );
    if (runtimeRows.isEmpty) {
      // 无 runtime 行：保持旧的「账号未禁用≈在场」近似（兼容既有装配/测试）。
      return _active(hostOwnerId);
    }
    final row = runtimeRows.single;
    if ((row['owner_online'] as int? ?? 0) != 1) return false;
    final rawSeen = row['owner_last_seen_at'];
    if (rawSeen is! String) return false;
    final lastSeen = DateTime.tryParse(rawSeen)?.toUtc();
    if (lastSeen == null) return false;
    return !clock.now().toUtc().difference(lastSeen).isNegative &&
        clock.now().toUtc().difference(lastSeen) <= hostPresentTtl;
  }

  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async {
    // 接待开关表由 world 迁移 907 提供；只跑 social/accounts 迁移的库没有该表，
    // 此时按需求默认值「接待开」处理（与 life_presence 的探测方式一致）。
    final hasTable =
        _hasReceptionTable ??
        (await database.query(
          "SELECT 1 FROM sqlite_master WHERE type='table' "
          "AND name='world_reception_settings'",
        )).isNotEmpty;
    _hasReceptionTable = hasTable;
    if (!hasTable) return true;
    final rows = await database.query(
      'SELECT ai_receives_while_absent FROM world_reception_settings '
      'WHERE owner_id = ?',
      [hostOwnerId],
    );
    if (rows.isEmpty) return true;
    return (rows.single['ai_receives_while_absent'] as int? ?? 1) != 0;
  }

  /// 公共/街区 presence 的可见性（v2.1 §5.6）：本人、本人名下 AI、好友及其
  /// 名下 AI 可见；任何方向拉黑（沿 AI→operator 继承）不可见；其余 fail-closed。
  ///
  /// 读表失败一律按不可见处理，避免策略异常把室内/街区记录泄露出去。
  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async {
    if (viewerId == residentId) return true;
    try {
      if (!await _active(viewerId) || !await _active(residentId)) return false;
      if (await isBlocked(viewerId, residentId)) return false;
      if (await _isOperatedBy(residentId, viewerId)) return true;
      if (await areFriends(viewerId, residentId)) return true;
      // 好友名下的 AI 居民：沿 ai_operator 继承（与拉黑继承同一张表）。
      final rows = await database.query(
        'SELECT operator_id FROM ai_operator WHERE ai_id = ?',
        [residentId],
      );
      for (final row in rows) {
        final operator = row['operator_id'];
        if (operator is! String) continue;
        if (operator == viewerId) return true;
        if (await areFriends(viewerId, operator)) return true;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  Future<bool> _isOperatedBy(String aiId, String operatorId) async {
    final rows = await database.query(
      'SELECT 1 FROM ai_operator WHERE ai_id = ? AND operator_id = ?',
      [aiId, operatorId],
    );
    return rows.isNotEmpty;
  }
}
