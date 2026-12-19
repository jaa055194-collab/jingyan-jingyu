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

import 'package:jingyu_core/jingyu_core.dart';

import 'activity_mapping.dart';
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

/// 一次到活动锚点的路径规划结果。
final class ActionRoutePlan {
  const ActionRoutePlan({
    required this.anchor,
    required this.fromNodeId,
    required this.waypointIds,
    required this.cost,
    required this.status,
    this.doorId,
    this.waitNodeId,
    this.failureReason,
  });

  final ActivityAnchor anchor;
  final String fromNodeId;

  /// `ready`：完整可行路径（终点=对齐点）；`waitAtDoor`：走到本侧门前等待点；
  /// `blocked`：不可执行（`locked`/`no_route`/`invalid_start`），不据此移动。
  final List<String> waypointIds;
  final double cost;
  final ActionRouteStatus status;

  /// 阻断/等待的铰链门 id。
  final String? doorId;

  /// 门前等待锚点（本侧门锚点）；路径最后节点。
  final String? waitNodeId;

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
      return ActionRoutePlan(
        anchor: anchor,
        fromNodeId: fromNodeId,
        waypointIds: const <String>[],
        cost: 0,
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
      return ActionRoutePlan(
        anchor: anchor,
        fromNodeId: fromNodeId,
        waypointIds: const <String>[],
        cost: 0,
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
          return ActionRoutePlan(
            anchor: anchor,
            fromNodeId: fromNodeId,
            waypointIds: const <String>[],
            cost: 0,
            status: ActionRouteStatus.blocked,
            failureReason: 'no_route',
          );
        }
      }
      return ActionRoutePlan(
        anchor: anchor,
        fromNodeId: fromNodeId,
        waypointIds: List<String>.unmodifiable(direct.value.waypointIds),
        cost: direct.value.cost,
        status: ActionRouteStatus.ready,
      );
    }

    final structuralRoute = findPath(
      structural.graph,
      from: fromNodeId,
      to: anchor.alignNodeId,
    );
    if (structuralRoute.isErr) {
      return ActionRoutePlan(
        anchor: anchor,
        fromNodeId: fromNodeId,
        waypointIds: const <String>[],
        cost: 0,
        status: ActionRouteStatus.blocked,
        failureReason: 'no_route',
      );
    }
    final ids = structuralRoute.value.waypointIds;
    final partial = <String>[ids.first];
    var partialCost = 0.0;
    for (var i = 1; i < ids.length; i++) {
      final previous = ids[i - 1];
      final next = ids[i];
      final previousNode = structural.graph.node(previous)!;
      final nextNode = structural.graph.node(next)!;
      final doorId = structural.doorOfNode(previous);
      final crossesDoor =
          doorId != null && structural.doorOfNode(next) == doorId;
      if (crossesDoor) {
        final status = doorStatus(doorId);
        if (status != DoorStatus.open) {
          final planStatus = status == DoorStatus.locked
              ? ActionRouteStatus.blocked
              : ActionRouteStatus.waitAtDoor;
          return ActionRoutePlan(
            anchor: anchor,
            fromNodeId: fromNodeId,
            waypointIds: List<String>.unmodifiable(partial),
            cost: partialCost,
            status: planStatus,
            doorId: doorId,
            waitNodeId: previous,
            failureReason: status == DoorStatus.locked ? 'door_locked' : null,
          );
        }
      }
      partialCost += previousNode.distanceTo(nextNode);
      partial.add(next);
    }
    // 结构路径可达但可通行图不可达却没有定位到阻断门（异常布局/门状态回调不一致）：
    // 保守返回 blocked，不给出未验证路径。
    return ActionRoutePlan(
      anchor: anchor,
      fromNodeId: fromNodeId,
      waypointIds: const <String>[],
      cost: 0,
      status: ActionRouteStatus.blocked,
      failureReason: 'no_route',
    );
  }
}
