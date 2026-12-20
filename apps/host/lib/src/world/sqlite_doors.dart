/// R3/W3 门状态 SQLite 持久化（`world_doors`，迁移 912，append-only）。
///
/// 语义与内存 [DoorRegistry] 一致，另加：
/// * 宿主启动/重启时 [loadPersisted] 把已落库门状态（含 open/closed、单调
///   revision、pendingClose 与发起人）加载进缓存；读接口同步读缓存，写接口
///   （[set]）先确保已加载再走基类串行逻辑并落库。
/// * `revision` 落库为单调对象版本：每次真实变化 +1，重开数据库后继续递增，
///   不会因重启回到 0/1。
/// * 损坏行（非法 state/非正 revision/非法时间）跳过，不阻塞宿主启动；缺省
///   门状态仍为 closed（revision 0）。
library;

import '../storage/database.dart';
import 'doors.dart';

class SqliteDoorRegistry extends DoorRegistry {
  SqliteDoorRegistry({required this.database, super.clock});

  final Database database;
  final Map<String, DoorState> _cache = <String, DoorState>{};
  bool _loaded = false;
  Future<void>? _loading;

  static const String _columns =
      'space_id, door_id, state, revision, pending_close, '
      'pending_requested_by, updated_at';

  @override
  DoorState read({required String spaceId, required String doorId}) =>
      _cache[DoorRegistry.keyOf(spaceId, doorId)] ??
      DoorState(
        spaceId: spaceId,
        doorId: doorId,
        status: DoorStatus.closed,
        revision: 0,
        updatedAt: clock.now().toUtc(),
      );

  @override
  List<DoorState> list(String spaceId) {
    final list = _cache.values.where((state) => state.spaceId == spaceId).toList()
      ..sort((a, b) => a.doorId.compareTo(b.doorId));
    return List<DoorState>.unmodifiable(list);
  }

  @override
  List<DoorState> all() => List<DoorState>.unmodifiable(_cache.values);

  @override
  List<DoorState> pendingDoors() => List<DoorState>.unmodifiable(
    _cache.values.where((state) => state.pendingClose),
  );

  /// 从 `world_doors` 读取全部门状态到缓存；幂等、并发调用共享同一次加载。
  @override
  Future<void> loadPersisted() async {
    if (_loaded) return;
    final pending = _loading;
    if (pending != null) {
      await pending;
      return;
    }
    final future = _load();
    _loading = future;
    try {
      await future;
    } finally {
      _loading = null;
    }
  }

  Future<void> _load() async {
    final rows = await database.query(
      'SELECT $_columns FROM world_doors ORDER BY space_id, door_id',
    );
    final loaded = <String, DoorState>{};
    for (final row in rows) {
      final state = _parseRow(row);
      if (state == null) continue;
      loaded[DoorRegistry.keyOf(state.spaceId, state.doorId)] = state;
    }
    _cache
      ..clear()
      ..addAll(loaded);
    _loaded = true;
  }

  DoorState? _parseRow(Map<String, Object?> row) {
    final spaceId = row['space_id'];
    final doorId = row['door_id'];
    final rawState = row['state'];
    final revision = row['revision'];
    final pendingRaw = row['pending_close'];
    final requestedBy = row['pending_requested_by'];
    final updatedRaw = row['updated_at'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        doorId is! String ||
        doorId.isEmpty ||
        rawState is! String ||
        revision is! int ||
        revision < 1 ||
        pendingRaw is! int ||
        updatedRaw is! String) {
      return null;
    }
    final status = DoorStatus.tryParse(rawState);
    final updated = DateTime.tryParse(updatedRaw);
    if (status == null || updated == null || !updated.isUtc) return null;
    final pending = pendingRaw == 1;
    return DoorState(
      spaceId: spaceId,
      doorId: doorId,
      status: status,
      revision: revision,
      updatedAt: updated,
      pendingClose: pending,
      pendingRequestedBy: pending && requestedBy is String && requestedBy.isNotEmpty
          ? requestedBy
          : null,
      pendingSince: pending ? updated : null,
    );
  }

  /// 写路径先确保缓存已加载（避免未 `start()` 的进程用空缓存覆盖持久化状态）。
  @override
  Future<DoorOutcome> set({
    required String spaceId,
    required String doorId,
    bool? open,
    bool? locked,
    int? expectedRevision,
    bool? pendingClose,
    String? pendingRequestedBy,
  }) async {
    await loadPersisted();
    return super.set(
      spaceId: spaceId,
      doorId: doorId,
      open: open,
      locked: locked,
      expectedRevision: expectedRevision,
      pendingClose: pendingClose,
      pendingRequestedBy: pendingRequestedBy,
    );
  }

  @override
  Future<void> persist(DoorState state) async {
    await database.execute(
      'INSERT INTO world_doors($_columns) VALUES(?,?,?,?,?,?,?) '
      'ON CONFLICT(space_id, door_id) DO UPDATE SET '
      'state=excluded.state, revision=excluded.revision, '
      'pending_close=excluded.pending_close, '
      'pending_requested_by=excluded.pending_requested_by, '
      'updated_at=excluded.updated_at',
      [
        state.spaceId,
        state.doorId,
        state.status.wire,
        state.revision,
        state.pendingClose ? 1 : 0,
        state.pendingRequestedBy,
        state.updatedAt.toUtc().toIso8601String(),
      ],
    );
    _cache[DoorRegistry.keyOf(state.spaceId, state.doorId)] = state;
  }
}
