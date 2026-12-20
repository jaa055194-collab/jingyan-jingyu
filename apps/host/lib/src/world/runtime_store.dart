/// R3/W5 每空间运行态（`world_space_runtime`，迁移 918）：
/// * `recovery_generation`：宿主每次启动恢复对该空间 +1（与进程 `epoch` 正交）；
/// * `recovered_at`：最近一次恢复时刻；
/// * 主人在线信号：WebSocket 连接计数 + `owner_last_seen_at`（TTL 见
///   `DatabaseVisitAccessPolicy.hostPresentTtl`）。
///
/// 无行时 `read` 返回 null（拜访策略据此保持旧的「账号未禁用≈在场」近似）。
library;

import '../storage/database.dart';

/// 空间运行态快照。
class SpaceRuntime {
  const SpaceRuntime({
    required this.spaceId,
    required this.generation,
    this.recoveredAt,
    this.ownerOnline = false,
    this.ownerConnections = 0,
    this.ownerLastSeenAt,
  });

  final String spaceId;
  final int generation;
  final DateTime? recoveredAt;
  final bool ownerOnline;
  final int ownerConnections;
  final DateTime? ownerLastSeenAt;
}

abstract interface class SpaceRuntimeStore {
  /// 读取运行态；无行返回 null。
  Future<SpaceRuntime?> read(String spaceId);

  /// 当前恢复代次；无行返回 0。
  Future<int> generation(String spaceId);

  /// 主人连接建立：计数 +1、在线=1、刷新 last_seen。
  Future<void> ownerConnectionOpened({
    required String spaceId,
    required DateTime now,
  });

  /// 主人连接关闭：计数 -1（下限 0）；归零则离线；刷新 last_seen。
  Future<void> ownerConnectionClosed({
    required String spaceId,
    required DateTime now,
  });

  /// tick 节流刷新：仍有活跃连接的空间刷新 last_seen（避免 TTL 误判离线）。
  Future<void> touchConnectedOwners({
    required DateTime now,
    required Duration staleAfter,
  });

  /// 启动恢复：代次 +1、recovered_at=now、连接清零离线。返回新代次。
  Future<int> bumpRecoveryGeneration({
    required String spaceId,
    required DateTime now,
  });
}

/// 进程内实现（默认装配/纯内存测试）。
class InMemorySpaceRuntimeStore implements SpaceRuntimeStore {
  final Map<String, SpaceRuntime> _bySpace = <String, SpaceRuntime>{};

  @override
  Future<SpaceRuntime?> read(String spaceId) async => _bySpace[spaceId];

  @override
  Future<int> generation(String spaceId) async => _bySpace[spaceId]?.generation ?? 0;

  @override
  Future<void> ownerConnectionOpened({
    required String spaceId,
    required DateTime now,
  }) async {
    final current = _bySpace[spaceId];
    _bySpace[spaceId] = SpaceRuntime(
      spaceId: spaceId,
      generation: current?.generation ?? 0,
      recoveredAt: current?.recoveredAt,
      ownerOnline: true,
      ownerConnections: (current?.ownerConnections ?? 0) + 1,
      ownerLastSeenAt: now.toUtc(),
    );
  }

  @override
  Future<void> ownerConnectionClosed({
    required String spaceId,
    required DateTime now,
  }) async {
    final current = _bySpace[spaceId];
    if (current == null) return;
    final connections = current.ownerConnections > 1
        ? current.ownerConnections - 1
        : 0;
    _bySpace[spaceId] = SpaceRuntime(
      spaceId: spaceId,
      generation: current.generation,
      recoveredAt: current.recoveredAt,
      ownerOnline: connections > 0,
      ownerConnections: connections,
      ownerLastSeenAt: now.toUtc(),
    );
  }

  @override
  Future<void> touchConnectedOwners({
    required DateTime now,
    required Duration staleAfter,
  }) async {
    for (final entry in _bySpace.entries.toList(growable: false)) {
      final runtime = entry.value;
      if (runtime.ownerConnections <= 0) continue;
      final last = runtime.ownerLastSeenAt;
      if (last != null && now.toUtc().difference(last) < staleAfter) continue;
      _bySpace[entry.key] = SpaceRuntime(
        spaceId: runtime.spaceId,
        generation: runtime.generation,
        recoveredAt: runtime.recoveredAt,
        ownerOnline: runtime.ownerOnline,
        ownerConnections: runtime.ownerConnections,
        ownerLastSeenAt: now.toUtc(),
      );
    }
  }

  @override
  Future<int> bumpRecoveryGeneration({
    required String spaceId,
    required DateTime now,
  }) async {
    final current = _bySpace[spaceId];
    final next = (current?.generation ?? 0) + 1;
    _bySpace[spaceId] = SpaceRuntime(
      spaceId: spaceId,
      generation: next,
      recoveredAt: now.toUtc(),
      ownerOnline: false,
      ownerConnections: 0,
      ownerLastSeenAt: null,
    );
    return next;
  }
}

/// SQLite 实现（`world_space_runtime`）。
class SqliteSpaceRuntimeStore implements SpaceRuntimeStore {
  SqliteSpaceRuntimeStore({required this.database});

  final Database database;

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static DateTime? _time(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

  static SpaceRuntime? _parse(Map<String, Object?> row) {
    final spaceId = row['space_id'];
    final generation = row['recovery_generation'];
    if (spaceId is! String || generation is! int || generation < 0) return null;
    return SpaceRuntime(
      spaceId: spaceId,
      generation: generation,
      recoveredAt: _time(row['recovered_at']),
      ownerOnline: (row['owner_online'] as int? ?? 0) == 1,
      ownerConnections: row['owner_connections'] as int? ?? 0,
      ownerLastSeenAt: _time(row['owner_last_seen_at']),
    );
  }

  @override
  Future<SpaceRuntime?> read(String spaceId) async {
    final rows = await database.query(
      'SELECT * FROM world_space_runtime WHERE space_id = ?',
      [spaceId],
    );
    if (rows.isEmpty) return null;
    return _parse(rows.single);
  }

  @override
  Future<int> generation(String spaceId) async {
    final rows = await database.query(
      'SELECT recovery_generation FROM world_space_runtime WHERE space_id = ?',
      [spaceId],
    );
    if (rows.isEmpty) return 0;
    return rows.single['recovery_generation'] as int? ?? 0;
  }

  @override
  Future<void> ownerConnectionOpened({
    required String spaceId,
    required DateTime now,
  }) async {
    await database.execute(
      'INSERT INTO world_space_runtime('
      'space_id, recovery_generation, recovered_at, owner_online, '
      'owner_connections, owner_last_seen_at'
      ') VALUES(?,0,NULL,1,1,?) '
      'ON CONFLICT(space_id) DO UPDATE SET '
      'owner_connections = world_space_runtime.owner_connections + 1, '
      'owner_online = 1, owner_last_seen_at = excluded.owner_last_seen_at',
      [spaceId, _iso(now)],
    );
  }

  @override
  Future<void> ownerConnectionClosed({
    required String spaceId,
    required DateTime now,
  }) async {
    await database.execute(
      'UPDATE world_space_runtime SET '
      'owner_online = CASE WHEN owner_connections > 1 THEN 1 ELSE 0 END, '
      'owner_connections = MAX(owner_connections - 1, 0), '
      'owner_last_seen_at = ? WHERE space_id = ?',
      [_iso(now), spaceId],
    );
  }

  @override
  Future<void> touchConnectedOwners({
    required DateTime now,
    required Duration staleAfter,
  }) async {
    final threshold = now.toUtc().subtract(staleAfter);
    await database.execute(
      'UPDATE world_space_runtime SET owner_last_seen_at = ? '
      'WHERE owner_connections > 0 '
      'AND (owner_last_seen_at IS NULL OR owner_last_seen_at <= ?)',
      [_iso(now), _iso(threshold)],
    );
  }

  @override
  Future<int> bumpRecoveryGeneration({
    required String spaceId,
    required DateTime now,
  }) async {
    await database.execute(
      'INSERT INTO world_space_runtime('
      'space_id, recovery_generation, recovered_at, owner_online, '
      'owner_connections, owner_last_seen_at'
      ') VALUES(?,1,?,0,0,NULL) '
      'ON CONFLICT(space_id) DO UPDATE SET '
      'recovery_generation = world_space_runtime.recovery_generation + 1, '
      'recovered_at = excluded.recovered_at, '
      'owner_online = 0, owner_connections = 0, owner_last_seen_at = NULL',
      [spaceId, _iso(now)],
    );
    return generation(spaceId);
  }
}
