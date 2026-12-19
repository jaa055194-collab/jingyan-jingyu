/// R3/W4 活动点位与可行路径规划（纯数据/纯函数，无 IO、无模型）。
///
/// 建模口径：
/// * **不新造坐标**：动作对齐点复用 W1 canonical manifest 的房间安全锚点
///   （`room:<roomId>` 节点）；门前等待点复用门洞本侧安全锚点
///   （`door:<doorId>:<roomId>` 节点）。两者都在清单边界内、在房间/门侧安全区，
///   因此 A* 结果不是“节点序列看起来对”，而是从已确认位置出发、经真实门洞拓扑
///   到可站立对齐点的连续路径。
/// * **占用点是逻辑资源**（`spot:<activity>:<roomId>`），不是可穿越的几何节点；
///   W4 只做抽象占位/释放，W5 的座位/灯/拿放实体不在此处预建。
/// * **门状态实时参与**：可通行图只含 `open` 铰链门 + `arch`；无法实际到达时退回
///   结构图找出第一道阻断门：`closed` → 走到本侧门前等待点（`waitAtDoor`），
///   `locked` → 不可等待的阻断（`blocked/door_locked`）。等待与重算由状态机有界处理。
library;

import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

import 'activity_mapping.dart';
import 'door_occupancy.dart';
import 'doors.dart';
import 'indoor_graph.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';
import 'pathfinding.dart';

/// 一项活动在某个候选房间里的可执行锚点。
final class ActivityAnchor {
  const ActivityAnchor({
    required this.activity,
    required this.roomId,
    required this.alignNodeId,
    required this.position,
    required this.fallbackIndex,
  });

  final String activity;
  final String roomId;

  /// A* 对齐终点：复用 `room:<roomId>` 安全房间锚点。
  final String alignNodeId;

  /// 对齐点宿主坐标（地面 x/z，来自 canonical manifest 安全锚点）。
  final InteriorPoint position;

  /// 0 = 主房间；>0 = 映射表里的第 N 个回退房间。
  final int fallbackIndex;

  /// 抽象占用点资源键（逻辑占位，不是几何节点）。
  String get spotId => 'spot:$activity:$roomId';

  String get id => spotId;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'activity': activity,
    'roomId': roomId,
    'alignNodeId': alignNodeId,
    'x': position.x,
    'z': position.z,
    'fallbackIndex': fallbackIndex,
  };
}

/// 由布局 + canonical manifest + 活动映射表确定性生成的活动锚点目录。
final class ActivityAnchorCatalog {
  ActivityAnchorCatalog._({
    required this.spaceId,
    required this.layout,
    required this.manifest,
    required this.structuralGraph,
    required Map<String, List<ActivityAnchor>> byActivity,
  }) : _byActivity = byActivity;

  final String spaceId;
  final SpaceLayout layout;
  final InteriorManifest manifest;

  /// 所有铰链门按可通行处理的结构图；仅用于识别第一道阻断门/门前等待点，
  /// 绝不用于宣称可通行路径。
  final IndoorGraph structuralGraph;

  final Map<String, List<ActivityAnchor>> _byActivity;

  /// 校验布局必须是 manifest-backed；不满足返回错误，不按旧房序猜。
  static Result<ActivityAnchorCatalog> forLayout({
    required String spaceId,
    required SpaceLayout layout,
    InteriorManifest? manifest,
  }) {
    final canonical = manifest ?? InteriorManifest.canonical;
    final layoutError = validateManifestBackedLayout(
      layout.rooms,
      format: layout.format,
      manifestVersion: layout.manifestVersion,
      manifestSha256: layout.manifestSha256,
      manifest: canonical,
    );
    if (layoutError != null) return Err<ActivityAnchorCatalog>(layoutError);
    final structural = buildIndoorGraph(
      spaceId: spaceId,
      layout: layout,
      manifest: canonical,
      doorOpen: (_) => true,
    );
    if (structural.isErr) {
      return Err<ActivityAnchorCatalog>(structural.failureOrNull!);
    }
    final graph = structural.value;
    final roomIds = <String>{for (final room in layout.rooms) room.roomId};
    final byActivity = <String, List<ActivityAnchor>>{};
    for (final mapping in worldActivityMappings.values) {
      final anchors = <ActivityAnchor>[];
      for (var index = 0; index < mapping.candidateRoomIds.length; index++) {
        final roomId = mapping.candidateRoomIds[index];
        final room = canonical.rooms[roomId];
        if (room == null || !roomIds.contains(roomId)) continue;
        final nodeId = 'room:$roomId';
        final node = graph.graph.node(nodeId);
        if (node == null) continue;
        if ((node.x - room.anchor.x).abs() > 1e-9 ||
            (node.z - room.anchor.z).abs() > 1e-9) {
          return err(
            FailureCode.invalidArgument,
            'align anchor mismatch for $roomId',
          );
        }
        // 安全锚点必须在房间 bounds 内且不落在家具包围盒内部。
        if (!room.contains(room.anchor.x, room.anchor.z)) {
          return err(
            FailureCode.invalidArgument,
            'align anchor outside room $roomId',
          );
        }
        for (final furniture in canonical.furniture.where(
          (item) => item.room == roomId,
        )) {
          final inside =
              room.anchor.x > furniture.minX &&
              room.anchor.x < furniture.maxX &&
              room.anchor.z > furniture.minZ &&
              room.anchor.z < furniture.maxZ;
          if (inside) {
            return err(
              FailureCode.invalidArgument,
              'align anchor blocked by furniture ${furniture.id}',
            );
          }
        }
        anchors.add(
          ActivityAnchor(
            activity: mapping.activity,
            roomId: roomId,
            alignNodeId: nodeId,
            position: room.anchor,
            fallbackIndex: index,
          ),
        );
      }
      byActivity[mapping.activity] = List<ActivityAnchor>.unmodifiable(anchors);
    }
    return Ok(
      ActivityAnchorCatalog._(
        spaceId: spaceId,
        layout: layout,
        manifest: canonical,
        structuralGraph: graph,
        byActivity: Map<String, List<ActivityAnchor>>.unmodifiable(byActivity),
      ),
    );
  }

  /// 该活动的候选锚点（主房间在前，回退在后）；未知活动返回空列表。
  List<ActivityAnchor> candidatesFor(String activity) =>
      _byActivity[activity] ?? const <ActivityAnchor>[];

  String roomNode(String roomId) => 'room:$roomId';

  String get entryNodeId => structuralGraph.entryId;

  /// 当前房间对应的图节点；未知/空房间返回 null。
  String? nodeForRoom(String? roomId) => roomId == null
      ? null
      : structuralGraph.graph.node('room:$roomId') == null
      ? null
      : 'room:$roomId';

  /// 节点所属房间（用于事实投影中的“已确认房间”）。
  String? roomOfNode(String? nodeId) =>
      nodeId == null ? null : structuralGraph.roomOfNode(nodeId);
}

enum ActionRouteStatus { ready, waitAtDoor, blocked }

/// 实际行走折线上的一个点（含绕家具的局部避障点；不是新图节点）。
final class ActionRoutePoint {
  const ActionRoutePoint(this.x, this.y, this.z);

  final double x;
  final double y;
  final double z;

  Map<String, Object?> toJson() => <String, Object?>{'x': x, 'y': y, 'z': z};
}

/// 角色身体半径（米）：家具包围盒外扩该安全距离后不可穿越。
const double actionBodyClearance = 0.25;

const double _wallMargin = 0.15;
const double _navGridStep = 0.25;

/// 一次到活动锚点的路径规划结果。
final class ActionRoutePlan {
  const ActionRoutePlan({
    required this.anchor,
    required this.fromNodeId,
    required this.waypointIds,
    required this.polyline,
    required this.nodeDistances,
    required this.cost,
    required this.status,
    this.doorId,
    this.waitNodeId,
    this.waitPoint,
    this.failureReason,
  });

  final ActivityAnchor anchor;
  final String fromNodeId;

  /// `ready`：完整可行路径（终点=对齐点）；`waitAtDoor`：走到本侧门前等待点；
  /// `blocked`：不可执行（`locked`/`no_route`/`invalid_start`），不据此移动。
  final List<String> waypointIds;

  /// 实际行走折线（节点之间可能包含绕家具的局部避障点）；连续段不压家具
  /// （家具包围盒外扩 [actionBodyClearance]）。空路径时为空。
  final List<ActionRoutePoint> polyline;

  /// 每个 `waypointIds[i]` 在折线上的累计里程（用于到达节点确认与门洞复核）。
  final List<double> nodeDistances;

  final double cost;
  final ActionRouteStatus status;

  /// 阻断/等待的铰链门 id。
  final String? doorId;

  /// 门前等待锚点（本侧门锚点）；路径最后节点。
  final String? waitNodeId;

  /// 等门时真正停留的门前等待点：在 W3 门洞占用区（半深 0.75m）之外，
  /// 与 0.6m 门侧穿越锚点分开，避免等待中的居民挡住关门/延迟关门。
  final ActionRoutePoint? waitPoint;

  /// `blocked` 时的稳定原因码。
  final String? failureReason;

  bool get isReady => status == ActionRouteStatus.ready;

  bool get isWaitAtDoor => status == ActionRouteStatus.waitAtDoor;

  Map<String, Object?> toJson() => <String, Object?>{
    'anchorId': anchor.id,
    'activity': anchor.activity,
    'targetRoomId': anchor.roomId,
    'fromNodeId': fromNodeId,
    'waypointIds': waypointIds,
    'cost': cost,
    'status': status.name,
    if (doorId != null) 'doorId': doorId,
    if (waitNodeId != null) 'waitNodeId': waitNodeId,
    if (waitPoint != null) 'waitPoint': waitPoint!.toJson(),
    if (failureReason != null) 'failureReason': failureReason,
  };
}

/// 以实时门状态在真实室内拓扑上规划到活动对齐点的路径。
final class ActionRoutePlanner {
  ActionRoutePlanner(this.catalog);

  final ActivityAnchorCatalog catalog;

  /// 规划 [fromNodeId] → [anchor.alignNodeId]。
  ///
  /// 1. 先用当前门状态（仅 `open` 铰链门 + `arch`）跑 A*；成功即 `ready`。
  /// 2. 不成功时在结构图上找最短结构路径，定位第一道非 open 的门：
  ///    * `closed` → 返回本侧门前等待点的部分路径（`waitAtDoor`）；
  ///    * `locked` → 返回 `blocked`/`door_locked`，不给出可执行通行路径。
  /// 3. 结构上不可达/起点非法 → `blocked`/`no_route` 或 `invalid_start`。
  ActionRoutePlan plan({
    required String fromNodeId,
    required ActivityAnchor anchor,
    required DoorStatus Function(String doorId) doorStatus,
  }) {
    final structural = catalog.structuralGraph;
    if (structural.graph.node(fromNodeId) == null) {
      return _emptyPlan(
        anchor,
        fromNodeId,
        status: ActionRouteStatus.blocked,
        failureReason: 'invalid_start',
      );
    }
    final actualBuilt = buildIndoorGraph(
      spaceId: catalog.spaceId,
      layout: catalog.layout,
      manifest: catalog.manifest,
      doorOpen: (doorId) => doorStatus(doorId) == DoorStatus.open,
    );
    if (actualBuilt.isErr) {
      return _emptyPlan(
        anchor,
        fromNodeId,
        status: ActionRouteStatus.blocked,
        failureReason: 'no_route',
      );
    }
    final direct = findPath(
      actualBuilt.value.graph,
      from: fromNodeId,
      to: anchor.alignNodeId,
    );
    if (direct.isOk) {
      for (final id in direct.value.waypointIds) {
        if (actualBuilt.value.graph.node(id) == null) {
          return _emptyPlan(
            anchor,
            fromNodeId,
            status: ActionRouteStatus.blocked,
            failureReason: 'no_route',
          );
        }
      }
      return _buildPlan(
        anchor,
        fromNodeId,
        direct.value.waypointIds,
        status: ActionRouteStatus.ready,
      );
    }

    final structuralRoute = findPath(
      structural.graph,
      from: fromNodeId,
      to: anchor.alignNodeId,
    );
    if (structuralRoute.isErr) {
      return _emptyPlan(
        anchor,
        fromNodeId,
        status: ActionRouteStatus.blocked,
        failureReason: 'no_route',
      );
    }
    final ids = structuralRoute.value.waypointIds;
    final partial = <String>[ids.first];
    for (var i = 1; i < ids.length; i++) {
      final previous = ids[i - 1];
      final next = ids[i];
      final doorId = structural.doorOfNode(previous);
      final crossesDoor =
          doorId != null && structural.doorOfNode(next) == doorId;
      if (crossesDoor) {
        final status = doorStatus(doorId);
        if (status != DoorStatus.open) {
          final planStatus = status == DoorStatus.locked
              ? ActionRouteStatus.blocked
              : ActionRouteStatus.waitAtDoor;
          return _buildPlan(
            anchor,
            fromNodeId,
            partial,
            status: planStatus,
            doorId: doorId,
            waitNodeId: previous,
            failureReason: status == DoorStatus.locked ? 'door_locked' : null,
          );
        }
      }
      partial.add(next);
    }
    // 结构路径可达但可通行图不可达却没有定位到阻断门（异常布局/门状态回调不一致）：
    // 保守返回 blocked，不给出未验证路径。
    return _emptyPlan(
      anchor,
      fromNodeId,
      status: ActionRouteStatus.blocked,
      failureReason: 'no_route',
    );
  }

  ActionRoutePlan _emptyPlan(
    ActivityAnchor anchor,
    String fromNodeId, {
    required ActionRouteStatus status,
    String? failureReason,
  }) => ActionRoutePlan(
    anchor: anchor,
    fromNodeId: fromNodeId,
    waypointIds: const <String>[],
    polyline: const <ActionRoutePoint>[],
    nodeDistances: const <double>[],
    cost: 0,
    status: status,
    failureReason: failureReason,
  );

  /// 把节点路径展开为避障折线：同房间的「房间/对齐锚点 ↔ 门侧锚点」直线段若
  /// 穿过家具（外扩角色半径），在房间内做确定性网格 A* 绕行；门洞穿越段保持
  /// 原有门拓扑，不绕路、不穿家具。
  ActionRoutePlan _buildPlan(
    ActivityAnchor anchor,
    String fromNodeId,
    List<String> waypointIds, {
    required ActionRouteStatus status,
    String? doorId,
    String? waitNodeId,
    String? failureReason,
  }) {
    if (waypointIds.isEmpty) {
      return ActionRoutePlan(
        anchor: anchor,
        fromNodeId: fromNodeId,
        waypointIds: const <String>[],
        polyline: const <ActionRoutePoint>[],
        nodeDistances: const <double>[],
        cost: 0,
        status: status,
        doorId: doorId,
        waitNodeId: waitNodeId,
        failureReason: failureReason,
      );
    }
    final graph = catalog.structuralGraph.graph;
    final nodes = <Waypoint>[
      for (final id in waypointIds) graph.node(id)!,
    ];
    // 门前等待：等待点取门洞占用区（0.75m）之外的门前点，而非 0.6m 门侧穿越锚点；
    // 实际折线停在等待点，穿门由开门后的续算从该点经穿越锚点完成。
    final waitPoint = status == ActionRouteStatus.waitAtDoor &&
            doorId != null &&
            waitNodeId != null
        ? _waitPointOutsideDoor(doorId, waitNodeId)
        : null;
    final polyline = <ActionRoutePoint>[
      ActionRoutePoint(nodes.first.x, nodes.first.y, nodes.first.z),
    ];
    final nodeDistances = <double>[0];
    var total = 0.0;
    void appendPoints(List<ActionRoutePoint> extra) {
      for (final point in extra) {
        final previous = polyline.last;
        total += _distance2D(previous.x, previous.z, point.x, point.z);
        polyline.add(point);
      }
    }

    if (waitPoint != null) {
      if (nodes.length == 1) {
        final waitWaypoint = Waypoint(
          id: 'wait:$doorId:${catalog.roomOfNode(waitNodeId) ?? 'room'}',
          spaceId: nodes.first.spaceId,
          x: waitPoint.x,
          y: waitPoint.y,
          z: waitPoint.z,
        );
        appendPoints(_segmentTo(nodes.first, waitWaypoint));
      } else {
        for (var i = 1; i < nodes.length - 1; i++) {
          appendPoints(_segmentTo(nodes[i - 1], nodes[i]));
          nodeDistances.add(total);
        }
        final lastAnchor = nodes[nodes.length - 2];
        final waitWaypoint = Waypoint(
          id: 'wait:$doorId:${catalog.roomOfNode(waitNodeId) ?? 'room'}',
          spaceId: lastAnchor.spaceId,
          x: waitPoint.x,
          y: waitPoint.y,
          z: waitPoint.z,
        );
        appendPoints(_segmentTo(lastAnchor, waitWaypoint));
        nodeDistances.add(total);
      }
    } else {
      for (var i = 1; i < nodes.length; i++) {
        appendPoints(_segmentTo(nodes[i - 1], nodes[i]));
        nodeDistances.add(total);
      }
    }
    return ActionRoutePlan(
      anchor: anchor,
      fromNodeId: fromNodeId,
      waypointIds: List<String>.unmodifiable(waypointIds),
      polyline: List<ActionRoutePoint>.unmodifiable(polyline),
      nodeDistances: List<double>.unmodifiable(nodeDistances),
      cost: total,
      status: status,
      doorId: doorId,
      waitNodeId: waitNodeId,
      waitPoint: waitPoint,
      failureReason: failureReason,
    );
  }

  /// 门侧 0.6m 锚点在 W3 门洞占用区（0.75m 半深）内；等待点沿门法线外移到
  /// 1.2m（并在必要时更远），且必须在房间 bounds 内、不压家具、不在占用区。
  ActionRoutePoint? _waitPointOutsideDoor(String doorId, String waitNodeId) {
    final structural = catalog.structuralGraph;
    final node = structural.graph.node(waitNodeId);
    final door = catalog.manifest.doors[doorId];
    if (node == null || door == null) return null;
    final roomId = structural.roomOfNode(waitNodeId);
    final room = roomId == null ? null : catalog.manifest.rooms[roomId];
    if (room == null) return null;
    final center = door.center;
    final dx = node.x - center.x;
    final dz = node.z - center.z;
    final length = math.sqrt(dx * dx + dz * dz);
    final obstacles = <_Rect>[
      for (final furniture in catalog.manifest.furniture)
        if (furniture.room == roomId)
          _Rect(
            furniture.minX,
            furniture.maxX,
            furniture.minZ,
            furniture.maxZ,
          ),
    ];
    final threshold = DoorOccupancyGeometry.thresholdFor(
      doorId,
      manifest: catalog.manifest,
    );
    if (length > 1e-9) {
      for (final distance in const <double>[1.2, 1.5, 1.8, 2.4, 3.0]) {
        final candidate = ActionRoutePoint(
          center.x + dx / length * distance,
          0,
          center.z + dz / length * distance,
        );
        if (!room.contains(candidate.x, candidate.z)) continue;
        if (_pointInObstacles(candidate, obstacles, actionBodyClearance)) {
          continue;
        }
        if (threshold != null && threshold.contains(candidate.x, candidate.z)) {
          continue;
        }
        return candidate;
      }
    }
    final fallback = ActionRoutePoint(room.anchor.x, 0, room.anchor.z);
    if (_pointInObstacles(fallback, obstacles, actionBodyClearance)) return null;
    if (threshold != null && threshold.contains(fallback.x, fallback.z)) {
      return null;
    }
    return fallback;
  }

  List<ActionRoutePoint> _segmentTo(Waypoint from, Waypoint to) {
    final end = ActionRoutePoint(to.x, to.y, to.z);
    final structural = catalog.structuralGraph;
    final roomId = structural.roomOfNode(from.id);
    final toRoom = structural.roomOfNode(to.id) ?? roomId;
    if (roomId == null || roomId != toRoom) return <ActionRoutePoint>[end];
    final room = catalog.manifest.rooms[roomId];
    if (room == null) return <ActionRoutePoint>[end];
    final obstacles = <_Rect>[
      for (final furniture in catalog.manifest.furniture)
        if (furniture.room == roomId)
          _Rect(
            furniture.minX,
            furniture.maxX,
            furniture.minZ,
            furniture.maxZ,
          ),
    ];
    if (obstacles.isEmpty) return <ActionRoutePoint>[end];
    final start = ActionRoutePoint(from.x, from.y, from.z);
    if (!_segmentHitsAny(start, end, obstacles, actionBodyClearance)) {
      return <ActionRoutePoint>[end];
    }
    final detour = _detourInRoom(room, obstacles, start, end);
    if (detour == null || detour.length < 2) return <ActionRoutePoint>[end];
    return detour.sublist(1);
  }

  /// 在单个房间内用 0.25m 网格 A* 绕过家具，再做直线可见性简化。
  List<ActionRoutePoint>? _detourInRoom(
    InteriorRoom room,
    List<_Rect> obstacles,
    ActionRoutePoint start,
    ActionRoutePoint end,
  ) {
    final minX = room.minX + _wallMargin;
    final maxX = room.maxX - _wallMargin;
    final minZ = room.minZ + _wallMargin;
    final maxZ = room.maxZ - _wallMargin;
    if (maxX <= minX || maxZ <= minZ) return null;
    final cols = ((maxX - minX) / _navGridStep).floor() + 1;
    final rows = ((maxZ - minZ) / _navGridStep).floor() + 1;
    final xs = <double>[for (var c = 0; c < cols; c++) minX + c * _navGridStep];
    final zs = <double>[for (var r = 0; r < rows; r++) minZ + r * _navGridStep];
    final free = List<bool>.filled(cols * rows, false);
    bool isFree(double x, double z) {
      if (x < minX - 1e-9 ||
          x > maxX + 1e-9 ||
          z < minZ - 1e-9 ||
          z > maxZ + 1e-9) {
        return false;
      }
      for (final rect in obstacles) {
        if (x >= rect.minX - actionBodyClearance &&
            x <= rect.maxX + actionBodyClearance &&
            z >= rect.minZ - actionBodyClearance &&
            z <= rect.maxZ + actionBodyClearance) {
          return false;
        }
      }
      return true;
    }

    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        final idx = r * cols + c;
        free[idx] = isFree(xs[c], zs[r]);
      }
    }
    if (!free.contains(true)) return null;

    int? nearestReachable(ActionRoutePoint point) {
      int? best;
      var bestDistance = double.infinity;
      for (var r = 0; r < rows; r++) {
        for (var c = 0; c < cols; c++) {
          final idx = r * cols + c;
          if (!free[idx]) continue;
          final candidate = ActionRoutePoint(xs[c], 0, zs[r]);
          final d = _distance2D(point.x, point.z, candidate.x, candidate.z);
          if (d >= bestDistance) continue;
          if (_segmentHitsAny(point, candidate, obstacles, actionBodyClearance)) {
            continue;
          }
          best = idx;
          bestDistance = d;
        }
      }
      return best;
    }

    final startIdx = nearestReachable(start);
    final endIdx = nearestReachable(end);
    if (startIdx == null || endIdx == null) return null;
    final cellCount = cols * rows;
    final gScore = List<double>.filled(cellCount, double.infinity);
    final fScore = List<double>.filled(cellCount, double.infinity);
    final parent = List<int>.filled(cellCount, -1);
    final closed = List<bool>.filled(cellCount, false);
    final heap = _MinHeap();
    gScore[startIdx] = 0;
    final startH = _distance2D(
      xs[startIdx % cols],
      zs[startIdx ~/ cols],
      xs[endIdx % cols],
      zs[endIdx ~/ cols],
    );
    fScore[startIdx] = startH;
    heap.push(startIdx, fScore[startIdx]);
    const directions = <(int, int)>[
      (1, 0),
      (-1, 0),
      (0, 1),
      (0, -1),
      (1, 1),
      (1, -1),
      (-1, 1),
      (-1, -1),
    ];
    while (heap.isNotEmpty) {
      final current = heap.pop();
      if (closed[current]) continue;
      closed[current] = true;
      if (current == endIdx) break;
      final cr = current ~/ cols;
      final cc = current % cols;
      for (final (dc, dr) in directions) {
        final nc = cc + dc;
        final nr = cr + dr;
        if (nc < 0 || nc >= cols || nr < 0 || nr >= rows) continue;
        final next = nr * cols + nc;
        if (!free[next] || closed[next]) continue;
        if (dc != 0 && dr != 0) {
          if (!free[cr * cols + nc] || !free[nr * cols + cc]) continue;
        }
        final fromPoint = ActionRoutePoint(xs[cc], 0, zs[cr]);
        final toPoint = ActionRoutePoint(xs[nc], 0, zs[nr]);
        if (_segmentHitsAny(
          fromPoint,
          toPoint,
          obstacles,
          actionBodyClearance,
        )) {
          continue;
        }
        final stepCost = _distance2D(
          fromPoint.x,
          fromPoint.z,
          toPoint.x,
          toPoint.z,
        );
        final tentative = gScore[current] + stepCost;
        if (tentative + 1e-9 < gScore[next]) {
          gScore[next] = tentative;
          final h = _distance2D(
            xs[nc],
            zs[nr],
            xs[endIdx % cols],
            zs[endIdx ~/ cols],
          );
          fScore[next] = tentative + h;
          parent[next] = current;
          heap.push(next, fScore[next]);
        }
      }
    }
    if (parent[endIdx] == -1 && startIdx != endIdx) return null;
    final cellIndices = <int>[];
    var cursor = endIdx;
    while (cursor != -1) {
      cellIndices.add(cursor);
      if (cursor == startIdx) break;
      cursor = parent[cursor];
    }
    if (cellIndices.last != startIdx) return null;
    final raw = <ActionRoutePoint>[
      start,
      for (final idx in cellIndices.reversed) ActionRoutePoint(xs[idx % cols], 0, zs[idx ~/ cols]),
      end,
    ];
    // 直线可见性简化：保留首尾，跳过能直线直达的中间点。
    final smoothed = <ActionRoutePoint>[raw.first];
    var i = 0;
    while (i < raw.length - 1) {
      var j = raw.length - 1;
      while (j > i + 1 &&
          _segmentHitsAny(raw[i], raw[j], obstacles, actionBodyClearance)) {
        j--;
      }
      smoothed.add(raw[j]);
      i = j;
    }
    return smoothed;
  }
}

double _distance2D(double ax, double az, double bx, double bz) {
  final dx = ax - bx;
  final dz = az - bz;
  return math.sqrt(dx * dx + dz * dz);
}

final class _Rect {
  const _Rect(this.minX, this.maxX, this.minZ, this.maxZ);
  final double minX;
  final double maxX;
  final double minZ;
  final double maxZ;
}

bool _pointInObstacles(
  ActionRoutePoint point,
  List<_Rect> obstacles,
  double clearance,
) {
  for (final rect in obstacles) {
    if (point.x >= rect.minX - clearance &&
        point.x <= rect.maxX + clearance &&
        point.z >= rect.minZ - clearance &&
        point.z <= rect.maxZ + clearance) {
      return true;
    }
  }
  return false;
}

bool _segmentHitsAny(
  ActionRoutePoint a,
  ActionRoutePoint b,
  List<_Rect> obstacles,
  double clearance,
) {
  for (final rect in obstacles) {
    if (_segmentHitsRect(
      a.x,
      a.z,
      b.x,
      b.z,
      rect.minX - clearance,
      rect.maxX + clearance,
      rect.minZ - clearance,
      rect.maxZ + clearance,
    )) {
      return true;
    }
  }
  return false;
}

bool _segmentHitsRect(
  double ax,
  double az,
  double bx,
  double bz,
  double minX,
  double maxX,
  double minZ,
  double maxZ,
) {
  var tMin = 0.0;
  var tMax = 1.0;
  final dx = bx - ax;
  final dz = bz - az;
  bool clip(double p, double q) {
    if (p.abs() < 1e-12) return q >= 0;
    final r = q / p;
    if (p < 0) {
      if (r > tMax) return false;
      if (r > tMin) tMin = r;
    } else {
      if (r < tMin) return false;
      if (r < tMax) tMax = r;
    }
    return true;
  }

  return clip(-dx, ax - minX) &&
      clip(dx, maxX - ax) &&
      clip(-dz, az - minZ) &&
      clip(dz, maxZ - az) &&
      tMin <= tMax;
}

/// 最小堆（节点索引 + f 值），用于 0.25m 网格 A*。
final class _MinHeap {
  final List<int> _nodes = <int>[];
  final List<double> _scores = <double>[];

  bool get isNotEmpty => _nodes.isNotEmpty;

  void push(int node, double score) {
    _nodes.add(node);
    _scores.add(score);
    var i = _nodes.length - 1;
    while (i > 0) {
      final parent = (i - 1) ~/ 2;
      if (_scores[parent] <= _scores[i]) break;
      _swap(parent, i);
      i = parent;
    }
  }

  int pop() {
    final top = _nodes.first;
    final lastNode = _nodes.removeLast();
    final lastScore = _scores.removeLast();
    if (_nodes.isNotEmpty) {
      _nodes[0] = lastNode;
      _scores[0] = lastScore;
      var i = 0;
      while (true) {
        final left = i * 2 + 1;
        final right = left + 1;
        var smallest = i;
        if (left < _nodes.length && _scores[left] < _scores[smallest]) {
          smallest = left;
        }
        if (right < _nodes.length && _scores[right] < _scores[smallest]) {
          smallest = right;
        }
        if (smallest == i) break;
        _swap(i, smallest);
        i = smallest;
      }
    }
    return top;
  }

  void _swap(int a, int b) {
    final node = _nodes[a];
    _nodes[a] = _nodes[b];
    _nodes[b] = node;
    final score = _scores[a];
    _scores[a] = _scores[b];
    _scores[b] = score;
  }
}
