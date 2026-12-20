/// R3/W5 固定动作落点/站点推导与复验（纯函数，可独立单测）。
///
/// 校验顺序稳定（契约 §4）：
/// `room_not_found` → `out_of_room`（不在房间盒内或贴墙 <0.3m）→
/// `door_zone_blocked`（落入门洞占用区）→ `furniture_collision`（不可搬家具 AABB
/// 外扩 0.3m 相交）→ `object_overlap`（其它在地可搬物 AABB 外扩 0.3m 相交）。
/// 宿主推导站点/坐点时找不到任何合法候选返回 `no_landing`。
///
/// 不信任客户端落点：`item.place` 的 `target` 必须经本文件复验；`seat.sit` 的
/// 坐点/站点由宿主按对象当前姿态推导。
library;

import 'dart:math' as math;

import 'interact_actions.dart';
import 'interactable_catalog.dart';
import 'indoor_collision.dart';
import 'interior_manifest.dart';

/// 目录对象在某一时刻的姿态投影（用于碰撞/落点）。
class InteractPose {
  const InteractPose({
    required this.objectId,
    required this.kind,
    required this.roomId,
    required this.state,
    required this.x,
    required this.z,
    required this.halfW,
    required this.halfD,
    required this.isMovable,
    required this.isSeat,
    this.yaw = 0,
  });

  final String objectId;
  final String kind;
  final String roomId;
  final String state;
  final double x;
  final double z;
  final double yaw;
  final double halfW;
  final double halfD;
  final bool isMovable;
  final bool isSeat;

  /// 被持有（held）的物件不在「地面碰撞集」里。
  bool get onGround => state != WorldObjectState.held;

  IndoorFootprint get footprint =>
      IndoorFootprint(x: x, z: z, halfW: halfW, halfD: halfD);
}

/// 固定交互距离上限（米）：actor 到对象/落点。
const double maxInteractDistance = 1.5;

/// 点到 AABB 的最短距离（在盒内/边上为 0）。
double distanceToFootprint(
  double x,
  double z, {
  required double centerX,
  required double centerZ,
  required double halfW,
  required double halfD,
}) {
  final dx = math.max(0.0, (x - centerX).abs() - halfW);
  final dz = math.max(0.0, (z - centerZ).abs() - halfD);
  return math.sqrt(dx * dx + dz * dz);
}

class InteractLanding {
  InteractLanding({InteriorManifest? manifest})
    : manifest = manifest ?? InteriorManifest.canonical {
    for (final item in this.manifest.furniture) {
      if (!InteractableCatalog.movableAssets.contains(item.asset)) {
        _staticFurniture.add(item);
      }
    }
  }

  final InteriorManifest manifest;
  final List<InteriorFurniture> _staticFurniture = <InteriorFurniture>[];

  /// 不可搬家具（静态障碍；快照/恢复/行走共用 manifest 默认位置）。
  List<InteriorFurniture> get staticFurniture =>
      List<InteriorFurniture>.unmodifiable(_staticFurniture);

  /// 复验一个占地落点（`item.place` 的 target；也用于恢复合法性检查的严格版）。
  ///
  /// 返回 null 表示通过；否则为稳定原因码。
  String? validatePlacement({
    required String roomId,
    required double x,
    required double z,
    required double halfW,
    required double halfD,
    required String objectId,
    Iterable<InteractPose> dynamicPoses = const <InteractPose>[],
  }) {
    final room = manifest.rooms[roomId];
    if (room == null) return WorldInteractReason.roomNotFound;
    final footprint = IndoorFootprint(
      x: x,
      z: z,
      halfW: halfW,
      halfD: halfD,
    );
    if (!IndoorCollision.pointInsideRoomWithMargin(room, x, z) ||
        !IndoorCollision.footprintInsideRoom(room, footprint)) {
      return WorldInteractReason.outOfRoom;
    }
    if (IndoorCollision.footprintInDoorZone(manifest, footprint)) {
      return WorldInteractReason.doorZoneBlocked;
    }
    for (final item in _staticFurniture) {
      final other = IndoorFootprint(
        x: (item.minX + item.maxX) / 2,
        z: (item.minZ + item.maxZ) / 2,
        halfW: (item.maxX - item.minX) / 2,
        halfD: (item.maxZ - item.minZ) / 2,
      );
      if (IndoorCollision.footprintsOverlap(footprint, other)) {
        return WorldInteractReason.furnitureCollision;
      }
    }
    for (final pose in dynamicPoses) {
      if (!pose.isMovable || !pose.onGround) continue;
      if (pose.objectId == objectId) continue;
      // 只比较同一房间的在地物件（跨房间盒不重叠；仍以房间为界避免误撞）。
      if (pose.roomId != roomId) continue;
      if (IndoorCollision.footprintsOverlap(footprint, pose.footprint)) {
        return WorldInteractReason.objectOverlap;
      }
    }
    return null;
  }

  /// 复验一个角色站立点（0.3m 墙距 + 门洞占用区 + 家具/在地物件外扩 0.3m）。
  String? validateStandPoint({
    required String roomId,
    required double x,
    required double z,
    String? ignoreObjectId,
    Iterable<InteractPose> dynamicPoses = const <InteractPose>[],
  }) {
    final room = manifest.rooms[roomId];
    if (room == null) return WorldInteractReason.roomNotFound;
    if (!IndoorCollision.pointInsideRoomWithMargin(room, x, z)) {
      return WorldInteractReason.outOfRoom;
    }
    if (IndoorCollision.pointInDoorZone(manifest, x, z)) {
      return WorldInteractReason.doorZoneBlocked;
    }
    for (final item in _staticFurniture) {
      if (IndoorCollision.pointInFurniture(item, x, z)) {
        return WorldInteractReason.furnitureCollision;
      }
    }
    for (final pose in dynamicPoses) {
      if (!pose.isMovable || !pose.onGround) continue;
      if (pose.objectId == ignoreObjectId) continue;
      if (pose.roomId != roomId) continue;
      if (IndoorCollision.pointInFootprint(pose.footprint, x, z)) {
        return WorldInteractReason.objectOverlap;
      }
    }
    return null;
  }

  /// 由对象当前姿态推导一个合法站点（固定候选顺序，确定性、可重复）。
  ///
  /// 16 方向 × 两圈（半径 = max(半宽,半深)+0.3+0.35 与再外扩 0.35）；返回首个
  /// 合法点；全部被占/越界/门洞/贴墙则返回 null（调用方回 `no_landing`）。
  /// 同对象同场景下 `seat.sit` 与 `seat.stand` 推导出同一站点。
  ({double x, double z})? deriveStandPoint({
    required InteractableObject object,
    required InteractPose pose,
    required String roomId,
    Iterable<InteractPose> dynamicPoses = const <InteractPose>[],
  }) {
    final room = manifest.rooms[roomId];
    if (room == null) return null;
    final base =
        math.max(pose.halfW, pose.halfD) + IndoorCollision.radius + 0.35;
    for (final radius in <double>[base, base + 0.35]) {
      for (var i = 0; i < 16; i++) {
        final angle = i * math.pi / 8; // 从 +x 逆时针；确定性顺序
        final x = pose.x + radius * math.cos(angle);
        final z = pose.z + radius * math.sin(angle);
        if (validateStandPoint(
              roomId: roomId,
              x: x,
              z: z,
              ignoreObjectId: object.objectId,
              dynamicPoses: dynamicPoses,
            ) ==
            null) {
          return (x: x, z: z);
        }
      }
    }
    return null;
  }

  /// 恢复/安全点检查：点是否是该空间房间内的合法站立点。
  bool isLegalPoint({
    required String roomId,
    required double x,
    required double z,
    Iterable<InteractPose> dynamicPoses = const <InteractPose>[],
  }) =>
      validateStandPoint(
        roomId: roomId,
        x: x,
        z: z,
        dynamicPoses: dynamicPoses,
      ) ==
      null;
}
