/// R3/W3 门洞占用区几何（单一来源：`InteriorManifest.canonical` 的 canonical doors）。
///
/// 用途：关门时判定「门洞阈值区内是否仍有居民」——占用时延迟关门（门保持
/// open + `pendingClose`），清空后由 tick 自动落 closed。
///
/// 几何定义（宿主/three 同一套地面 x/z 坐标；不再换算）：
/// * 门洞线：从 `hinge` 沿 `dir` 延伸 `width` 的线段（`center` 为中点）；
/// * **占用区**（Lead 决策：门洞跨度两端各外扩 `spanMargin = 0.3m`，垂直门洞
///   方向为门线两侧各 `zoneHalfDepth = 0.75m` 的带）：
///   - 沿门洞方向（`dir`）：`[-0.3, width + 0.3]`；
///   - 垂直门洞方向：`|depth| <= 0.75m`。
///
/// 因而站在门侧安全锚点（距门线 0.6m）、门框边缘或门扇中点的居民都算「在门洞
/// 里」，门不会被夹着人关掉；离门线超过 0.75m（或沿门宽方向超出 0.3m）即视为
/// 已离开。只有 canonical manifest 中存在的 `doorId` 才有占用区；旧/非清单门 id
///（如测试里的 `front`）不参与延迟关门，直接按普通开关处理。
library;

import 'interior_manifest.dart';

/// 一个门洞的占用区（门洞跨度 + 两端/两侧外扩）。
class DoorThreshold {
  const DoorThreshold({
    required this.doorId,
    required this.hingeX,
    required this.hingeZ,
    required this.dirX,
    required this.dirZ,
    required this.width,
    this.halfDepth = DoorOccupancyGeometry.zoneHalfDepth,
    this.endMargin = DoorOccupancyGeometry.spanMargin,
  });

  final String doorId;
  final double hingeX;
  final double hingeZ;

  /// 关闭时门板从铰链延伸的单位方向（地面 x/z）。
  final double dirX;
  final double dirZ;

  /// 门洞宽度（米）。
  final double width;

  /// 垂直门洞方向的半深（0.75m）。
  final double halfDepth;

  /// 沿门洞方向两端的余量（0.3m）。
  final double endMargin;

  /// 点是否落在占用区内。沿门洞方向从前端 `-endMargin` 到后端 `width+endMargin`；
  /// 横向 `|depth| <= halfDepth`。边界闭区间。
  bool contains(double x, double z) {
    final rx = x - hingeX;
    final rz = z - hingeZ;
    final along = rx * dirX + rz * dirZ;
    if (along < -endMargin || along > width + endMargin) return false;
    // 垂直方向分量：n = (-dirZ, dirX)。
    final depth = -rx * dirZ + rz * dirX;
    return depth.abs() <= halfDepth;
  }

  /// 占用区轴对齐包围盒（诊断/测试用）。
  ({double minX, double maxX, double minZ, double maxZ}) get bounds {
    final p0x = hingeX - endMargin * dirX;
    final p0z = hingeZ - endMargin * dirZ;
    final p1x = hingeX + (width + endMargin) * dirX;
    final p1z = hingeZ + (width + endMargin) * dirZ;
    final ox = -dirZ * halfDepth;
    final oz = dirX * halfDepth;
    final xs = [p0x + ox, p0x - ox, p1x + ox, p1x - ox];
    final zs = [p0z + oz, p0z - oz, p1z + oz, p1z - oz];
    return (
      minX: xs.reduce((a, b) => a < b ? a : b),
      maxX: xs.reduce((a, b) => a > b ? a : b),
      minZ: zs.reduce((a, b) => a < b ? a : b),
      maxZ: zs.reduce((a, b) => a > b ? a : b),
    );
  }
}

abstract final class DoorOccupancyGeometry {
  /// 玩家碰撞半径（米）：室内行走家具/门洞穿越的边界外扩；与占用区跨度外扩
  /// 同一口径（0.3m）。
  static const double playerRadius = 0.3;

  /// 占用区沿门洞方向两端的余量（米）。
  static const double spanMargin = 0.3;

  /// 占用区垂直门洞方向的半深（米）：门线两侧各 0.75m。
  static const double zoneHalfDepth = 0.75;

  /// canonical manifest 中 [doorId] 的占用区；未知门返回 null。
  static DoorThreshold? thresholdFor(
    String doorId, {
    InteriorManifest? manifest,
  }) {
    final door = (manifest ?? InteriorManifest.canonical).doors[doorId];
    if (door == null) return null;
    return DoorThreshold(
      doorId: door.id,
      hingeX: door.hinge.x,
      hingeZ: door.hinge.z,
      dirX: door.dir.x,
      dirZ: door.dir.z,
      width: door.width,
    );
  }
}
