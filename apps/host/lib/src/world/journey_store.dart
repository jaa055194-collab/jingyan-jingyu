/// R3/W5 行程持久化（`world_journeys`，迁移 916）：宿主重启后不续走，但保留
/// 「进行中行程存在过」的事实（`recovery_state='recovered_host_restart'`）供启动
/// 恢复结算与 `GET /recovery` 返回给本人。
///
/// `WorldJourneyService` 可选注入 [JourneyStore]；null 时保持旧的纯内存行为。
library;

import '../storage/database.dart';

/// 一行行程记录（`world_journeys`）。
class JourneyRecord {
  const JourneyRecord({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.homeSpaceId,
    required this.kind,
    required this.location,
    required this.status,
    required this.active,
    required this.distance,
    required this.pathJson,
    required this.createdAt,
    required this.updatedAt,
    this.direction = 1,
    this.activeMs = 0,
    this.checkpointId,
    this.destinationRoomId,
    this.visitId,
    this.recoveryState,
    this.endedAt,
  });

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final String homeSpaceId;

  /// `visit` / `stroll` / `roomMove`。
  final String kind;

  /// `yard` / `indoor`。
  final String location;
  final String status;
  final String? destinationRoomId;
  final String? visitId;
  final bool active;
  final double distance;

  /// R3/W5：返程方向（1=去程，-1=返程）与累计活跃毫秒（停机冻结里程）。
  final int direction;
  final int activeMs;

  /// R3/W5：最后经过的路线节点（checkpoint；恢复只续可验证路线）。
  final String? checkpointId;
  final String pathJson;
  final String? recoveryState;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? endedAt;
}

/// 行程存储契约（SQLite 实现在 `sqlite_journey_store.dart`）。
abstract interface class JourneyStore {
  /// 写入/更新一行（active=true 时受 resident 唯一 active 索引约束）。
  Future<void> save(JourneyRecord record);

  /// 读取全部 active 行程（有界；稳定按创建时间）。
  Future<List<JourneyRecord>> active();
}

class SqliteJourneyStore implements JourneyStore {
  SqliteJourneyStore({required this.database});

  final Database database;

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static DateTime? _time(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

  static JourneyRecord? _parse(Map<String, Object?> row) {
    final journeyId = row['journey_id'];
    final residentId = row['resident_id'];
    final hostOwnerId = row['host_owner_id'];
    final homeSpaceId = row['home_space_id'];
    final kind = row['kind'];
    final location = row['location'];
    final status = row['status'];
    final activeRaw = row['active'];
    final distanceRaw = row['distance'];
    final directionRaw = row['direction'];
    final activeMsRaw = row['active_ms'];
    final pathJson = row['path_json'];
    final createdAt = _time(row['created_at']);
    final updatedAt = _time(row['updated_at']);
    if (journeyId is! String ||
        residentId is! String ||
        hostOwnerId is! String ||
        homeSpaceId is! String ||
        kind is! String ||
        location is! String ||
        status is! String ||
        activeRaw is! int ||
        distanceRaw is! num ||
        pathJson is! String ||
        createdAt == null ||
        updatedAt == null) {
      return null;
    }
    return JourneyRecord(
      journeyId: journeyId,
      residentId: residentId,
      hostOwnerId: hostOwnerId,
      homeSpaceId: homeSpaceId,
      kind: kind,
      location: location,
      status: status,
      destinationRoomId: row['destination_room_id'] as String?,
      visitId: row['visit_id'] as String?,
      active: activeRaw == 1,
      distance: distanceRaw.toDouble(),
      direction: directionRaw is int && directionRaw != 0 ? directionRaw : 1,
      activeMs: activeMsRaw is int && activeMsRaw >= 0 ? activeMsRaw : 0,
      checkpointId: row['checkpoint_id'] as String?,
      pathJson: pathJson,
      recoveryState: row['recovery_state'] as String?,
      createdAt: createdAt,
      updatedAt: updatedAt,
      endedAt: _time(row['ended_at']),
    );
  }

  @override
  Future<void> save(JourneyRecord record) async {
    await database.execute(
      'INSERT INTO world_journeys('
      'journey_id, resident_id, host_owner_id, home_space_id, kind, location, '
      'status, destination_room_id, visit_id, active, distance, direction, '
      'active_ms, checkpoint_id, path_json, '
      'recovery_state, created_at, updated_at, ended_at'
      ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) '
      'ON CONFLICT(journey_id) DO UPDATE SET '
      'status=excluded.status, destination_room_id=excluded.destination_room_id, '
      'visit_id=excluded.visit_id, active=excluded.active, '
      'distance=excluded.distance, direction=excluded.direction, '
      'active_ms=excluded.active_ms, checkpoint_id=excluded.checkpoint_id, '
      'path_json=excluded.path_json, '
      'recovery_state=excluded.recovery_state, updated_at=excluded.updated_at, '
      'ended_at=excluded.ended_at',
      [
        record.journeyId,
        record.residentId,
        record.hostOwnerId,
        record.homeSpaceId,
        record.kind,
        record.location,
        record.status,
        record.destinationRoomId,
        record.visitId,
        record.active ? 1 : 0,
        record.distance,
        record.direction,
        record.activeMs,
        record.checkpointId,
        record.pathJson,
        record.recoveryState,
        _iso(record.createdAt),
        _iso(record.updatedAt),
        record.endedAt == null ? null : _iso(record.endedAt!),
      ],
    );
  }

  @override
  Future<List<JourneyRecord>> active() async {
    final rows = await database.query(
      'SELECT * FROM world_journeys WHERE active = 1 ORDER BY created_at, journey_id',
    );
    final out = <JourneyRecord>[];
    for (final row in rows) {
      final parsed = _parse(row);
      if (parsed != null) out.add(parsed);
    }
    return List<JourneyRecord>.unmodifiable(out);
  }
}
