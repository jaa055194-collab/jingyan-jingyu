/// R3/W5 室内碰撞/占用几何基元（宿主单一来源；`walk.dart` 与交互落点复验共用）。
///
/// 与 W1/W3/W4 完全同口径：
/// * 玩家/家具碰撞半径 `0.3m`（`DoorOccupancyGeometry.playerRadius`）：家具 AABB
///   外扩 0.3m 后不可站立/不可再放重叠物件；
/// * 门洞占用区由 `DoorOccupancyGeometry.thresholdFor` 给出（门洞跨度两端各外扩
///   0.3m、垂直门洞方向 ±0.75m）；
/// * 房间盒来自 canonical manifest（`InteriorRoom.minX/maxX/minZ/maxZ`）。
library;

import 'door_occupancy.dart';
import 'interior_manifest.dart';

/// 轴对齐占地（中心 + 半宽/半深）。
class IndoorFootprint {
  const IndoorFootprint({
    required this.x,
    required this.z,
    required this.halfW,
    required this.halfD,
  });

  final double x;
  final double z;
  final double halfW;
  final double halfD;

  double get minX => x - halfW;
  double get maxX => x + halfW;
  double get minZ => z - halfD;
  double get maxZ => z + halfD;
}

abstract final class IndoorCollision {
  static const double radius = DoorOccupancyGeometry.playerRadius;

  /// 点是否落在家具 AABB 外扩 0.3m 内（行走不可进入）。
  static bool pointInFurniture(InteriorFurniture item, double x, double z) =>
      pointInFootprint(
        IndoorFootprint(
          x: (item.minX + item.maxX) / 2,
          z: (item.minZ + item.maxZ) / 2,
          halfW: (item.maxX - item.minX) / 2,
          halfD: (item.maxZ - item.minZ) / 2,
        ),
        x,
        z,
      );

  /// 点是否落在给定占地外扩 0.3m 内。
  static bool pointInFootprint(IndoorFootprint a, double x, double z) =>
      x >= a.minX - radius &&
      x <= a.maxX + radius &&
      z >= a.minZ - radius &&
      z <= a.maxZ + radius;

  /// 两个占地是否在各自外扩 0.3m 后相交（AABB 重叠，闭区间）。
  static bool footprintsOverlap(IndoorFootprint a, IndoorFootprint b) =>
      a.maxX + radius >= b.minX &&
      a.minX - radius <= b.maxX &&
      a.maxZ + radius >= b.minZ &&
      a.minZ - radius <= b.maxZ;

  /// 点是否贴墙/越界：点必须位于房间盒内且距墙 ≥0.3m。
  static bool pointInsideRoomWithMargin(
    InteriorRoom room,
    double x,
    double z,
  ) =>
      x >= room.minX + radius &&
      x <= room.maxX - radius &&
      z >= room.minZ + radius &&
      z <= room.maxZ - radius;

  /// 整个占地是否落在房间盒内（不要求中心距墙；中心另按 0.3m 余量校验）。
  static bool footprintInsideRoom(InteriorRoom room, IndoorFootprint footprint) =>
      footprint.minX >= room.minX &&
      footprint.maxX <= room.maxX &&
      footprint.minZ >= room.minZ &&
      footprint.maxZ <= room.maxZ;

  /// 点是否落入任一 canonical 门洞占用区。
  static bool pointInDoorZone(
    InteriorManifest manifest,
    double x,
    double z, {
    String? ignoreDoorId,
  }) {
    for (final door in manifest.doors.values) {
      if (door.id == ignoreDoorId) continue;
      final threshold = DoorOccupancyGeometry.thresholdFor(
        door.id,
        manifest: manifest,
      );
      if (threshold != null && threshold.contains(x, z)) return true;
    }
    return false;
  }

  /// 占地（中心 + 4 角 + 4 边中点采样）是否与任一门洞占用区相交。
  static bool footprintInDoorZone(
    InteriorManifest manifest,
    IndoorFootprint footprint,
  ) {
    final samples = <({double x, double z})>[
      (x: footprint.x, z: footprint.z),
      (x: footprint.minX, z: footprint.minZ),
      (x: footprint.minX, z: footprint.maxZ),
      (x: footprint.maxX, z: footprint.minZ),
      (x: footprint.maxX, z: footprint.maxZ),
      (x: footprint.minX, z: footprint.z),
      (x: footprint.maxX, z: footprint.z),
      (x: footprint.x, z: footprint.minZ),
      (x: footprint.x, z: footprint.maxZ),
    ];
    for (final sample in samples) {
      if (pointInDoorZone(manifest, sample.x, sample.z)) return true;
    }
    return false;
  }
}
