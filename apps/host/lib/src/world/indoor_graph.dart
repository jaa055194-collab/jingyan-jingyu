/// R3/W1 室内 manifest 图：宿主从同源清单确定性派生，不再按房间下标造 `index*4`
/// 的旧房序，也不再使用 9×9/9×6 回退盒。
///
/// 节点只来自清单：
/// * `entry`：入口锚点（入户门内侧起点）；
/// * `room:<roomId>`：每个房间的安全房间锚点；
/// * `door:<doorId>:<roomId>`：每个门/洞在每个连接房间一侧的安全锚点。
/// 边只存在于「房间锚点 ↔ 本房间门侧锚点」和「同一门洞的两侧锚点」；因此路径只能
/// 经门/洞穿越，且布局 rooms 的顺序、名称或客户端上传坐标都不会改变路径与坐标。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'interior_manifest.dart';
import 'layout_store.dart';
import 'pathfinding.dart';

/// 室内门洞图（复用现有 WaypointGraph/A*；不引入物理/连续碰撞）。
final class IndoorGraph {
  IndoorGraph._({
    required this.spaceId,
    required this.manifest,
    required this.graph,
    required this.entryId,
    required this.nodes,
    required this.nodeRoom,
    required this.nodeDoor,
  });

  final String spaceId;
  final InteriorManifest manifest;
  final WaypointGraph graph;
  final String entryId;

  /// 节点 id -> 清单宿主坐标（与 [graph] 节点一一对应）。
  final Map<String, InteriorPoint> nodes;
  final Map<String, String> nodeRoom;
  final Map<String, String> nodeDoor;

  Iterable<String> get roomIds => manifest.rooms.keys;

  String roomNode(String roomId) => 'room:$roomId';

  String doorSideNode(String doorId, String roomId) => 'door:$doorId:$roomId';

  String? roomOfNode(String nodeId) => nodeRoom[nodeId];

  String? doorOfNode(String nodeId) => nodeDoor[nodeId];

  /// 节点坐标（宿主帧，已经是 x/z 地面坐标）。
  InteriorPoint? positionOf(String nodeId) => nodes[nodeId];

  /// 房间 -> 房间的确定性路径（可能经门洞与中继房间）。
  Result<Path> pathBetween(String fromRoomId, String toRoomId) {
    if (!manifest.rooms.containsKey(fromRoomId) || !manifest.rooms.containsKey(toRoomId)) {
      return err(FailureCode.notFound, 'room not found');
    }
    return findPath(graph, from: roomNode(fromRoomId), to: roomNode(toRoomId));
  }

  /// 从入口到目标房间的路径。
  Result<Path> pathFromEntry(String toRoomId) {
    if (!manifest.rooms.containsKey(toRoomId)) {
      return err(FailureCode.notFound, 'room not found');
    }
    return findPath(graph, from: entryId, to: roomNode(toRoomId));
  }
}

/// 从持久化房间布局 + canonical manifest 构建室内图。
///
/// 布局必须携带 manifest 格式与同一摘要；房间集合必须恰好覆盖清单 12 区（顺序不敏感，
/// 名称与 bounds 不参与几何）。不满足返回 `invalidArgument` / `conflict`，不猜测旧布局。
///
/// R3/W3 门状态感知（[doorOpen]）：
/// * 仅有 `arch`（常开洞）与「开启的铰链门」允许跨越门洞——`door:<id>:A` ↔
///   `door:<id>:B` 对侧边只在门可通行时加入；
/// * `doorOpen == null` 表示门状态未知（独立单测/未接线）：所有铰链门按可通行
///   处理，保持 W1 行为；传入 `doorOpen` 后，返回 false 的铰链门只保留
///   「房间锚点 ↔ 本房间门侧锚点」的到达边，门洞两侧不再连通，A* 只能绕行其它
///   开启门/拱洞；若被关闭门切断则房间间无路径（`notFound`）。
/// * 关闭门的门侧锚点仍可作为本房间内的可达终点（房间内走到门口），但不穿越。
Result<IndoorGraph> buildIndoorGraph({
  required String spaceId,
  required SpaceLayout layout,
  InteriorManifest? manifest,
  bool Function(String doorId)? doorOpen,
}) {
  if (spaceId.isEmpty || spaceId.length > 64) {
    return err(FailureCode.invalidArgument, 'bad space id');
  }
  final canonical = manifest ?? InteriorManifest.canonical;
  final layoutError = validateManifestBackedLayout(
    layout.rooms,
    format: layout.format,
    manifestVersion: layout.manifestVersion,
    manifestSha256: layout.manifestSha256,
    manifest: canonical,
  );
  if (layoutError != null) return Err<IndoorGraph>(layoutError);

  final nodes = <String, InteriorPoint>{
    'entry': canonical.entryAnchor,
  };
  final nodeRoom = <String, String>{};
  final nodeDoor = <String, String>{};

  for (final id in canonical.roomIds) {
    nodes['room:$id'] = canonical.rooms[id]!.anchor;
    nodeRoom['room:$id'] = id;
  }
  for (final door in canonical.doors.values) {
    for (final roomId in door.connects) {
      if (roomId == 'outside') continue;
      final anchor = door.sides[roomId];
      if (anchor == null) {
        return err(FailureCode.invalidArgument, 'door ${door.id} missing $roomId anchor');
      }
      final id = 'door:${door.id}:$roomId';
      nodes[id] = anchor;
      nodeRoom[id] = roomId;
      nodeDoor[id] = door.id;
    }
  }

  final edges = <WaypointEdge>[];
  final entryRoom = canonical.anchors.entryRoomId;
  edges.add(WaypointEdge('entry', 'room:$entryRoom', bidirectional: true));
  for (final door in canonical.doors.values) {
    final sides = door.connects.where((c) => c != 'outside').toList(growable: false);
    for (final roomId in sides) {
      edges.add(WaypointEdge('room:$roomId', 'door:${door.id}:$roomId', bidirectional: true));
    }
    // R3/W3：铰链门可通行性由权威门状态决定；arch 常开；doorOpen 缺省=未知→放行。
    final passable = door.isArch || doorOpen == null || doorOpen(door.id);
    if (sides.length == 2 && passable) {
      edges.add(WaypointEdge(
        'door:${door.id}:${sides[0]}',
        'door:${door.id}:${sides[1]}',
        bidirectional: true,
      ));
    }
  }

  final waypoints = <Waypoint>[
    for (final entry in nodes.entries)
      Waypoint(
        id: entry.key,
        spaceId: 'home-local',
        x: entry.value.x,
        y: entry.value.y,
        z: entry.value.z,
      ),
  ];
  final built = WaypointGraph.build(nodes: waypoints, edges: edges);
  if (built.isErr) return Err<IndoorGraph>(built.failureOrNull!);
  return Ok(IndoorGraph._(
    spaceId: spaceId,
    manifest: canonical,
    graph: built.value,
    entryId: 'entry',
    nodes: Map<String, InteriorPoint>.unmodifiable(nodes),
    nodeRoom: Map<String, String>.unmodifiable(nodeRoom),
    nodeDoor: Map<String, String>.unmodifiable(nodeDoor),
  ));
}
