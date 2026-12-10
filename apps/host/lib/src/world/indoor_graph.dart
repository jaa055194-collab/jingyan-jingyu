/// v2.1 §9.5/E6 室内 entry 星型图：宿主从持久化布局确定性生成。
///
/// 一期不引入真实墙体邻接，采用 entry 星型拓扑（`research/v2-ai-world.md` §4.3）：
/// `entry`（玄关/门口内侧）↔ 每房间 `idoor-<i>`（房门内侧）↔ `room-<i>`（房间锚点）。
/// 房间之间移动一律经 entry 中转，边只存在于门洞语义上，**不可能穿墙**。
/// 节点 id 用索引，避免 roomId ≤64 时拼接超长；roomId↔节点映射由本对象维护。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'layout_store.dart';
import 'pathfinding.dart';

/// entry 星型室内图。
final class IndoorStarGraph {
  IndoorStarGraph._({
    required this.spaceId,
    required this.graph,
    required this.entryId,
    required Map<String, String> roomToDoor,
    required Map<String, String> roomToNode,
    required Map<String, String> nodeToRoom,
  })  : _roomToDoor = roomToDoor,
        _roomToNode = roomToNode,
        _nodeToRoom = nodeToRoom;

  final String spaceId;
  final WaypointGraph graph;
  final String entryId;
  final Map<String, String> _roomToDoor;
  final Map<String, String> _roomToNode;
  final Map<String, String> _nodeToRoom;

  Iterable<String> get roomIds => _roomToNode.keys;

  String? roomNode(String roomId) => _roomToNode[roomId];

  String? doorNode(String roomId) => _roomToDoor[roomId];

  String? roomOfNode(String nodeId) => _nodeToRoom[nodeId];

  /// 图规模（entry + 每房间 idoor/room）。
  int get nodeCount => _roomToNode.length * 2 + 1;

  /// 房间 → 房间的确定性路径（经 entry 中转）。未知房间返回 notFound。
  Result<Path> pathBetween(String fromRoomId, String toRoomId) {
    final from = _roomToNode[fromRoomId];
    final to = _roomToNode[toRoomId];
    if (from == null || to == null) {
      return err(FailureCode.notFound, 'room not found');
    }
    return findPath(graph, from: from, to: to);
  }
}

/// 从布局的房间列表确定性生成 entry 星型图。
///
/// 坐标约定（home-local 临时框架，与 `room_generator.dart` 的 x=roomIndex*4.0 对齐）：
/// `entry` 在 (0,0,0.5)，第 i 个房间锚点在 (i*4.0,0,3.0)、房门内侧在 (i*4.0,0,0.5)。
Result<IndoorStarGraph> buildIndoorStarGraph({
  required String spaceId,
  required List<RoomLayout> rooms,
}) {
  if (spaceId.isEmpty || spaceId.length > 64) {
    return err(FailureCode.invalidArgument, 'bad space id');
  }
  if (rooms.length > 32) {
    return err(FailureCode.invalidArgument, 'too many rooms for indoor graph');
  }
  const entryId = 'entry';
  final nodes = <Waypoint>[
    const Waypoint(id: entryId, spaceId: 'home-local', x: 0, y: 0, z: 0.5),
  ];
  final edges = <WaypointEdge>[];
  final roomToDoor = <String, String>{};
  final roomToNode = <String, String>{};
  final nodeToRoom = <String, String>{};

  for (var index = 0; index < rooms.length; index++) {
    final room = rooms[index];
    if (room.roomId.isEmpty || room.roomId.length > 64) {
      return err(FailureCode.invalidArgument, 'bad room id');
    }
    if (roomToNode.containsKey(room.roomId)) {
      return err(FailureCode.invalidArgument, 'duplicate room id');
    }
    final idoor = 'idoor-$index';
    final node = 'room-$index';
    final x = index * 4.0;
    nodes
      ..add(Waypoint(id: idoor, spaceId: 'home-local', x: x, y: 0, z: 0.5))
      ..add(Waypoint(id: node, spaceId: 'home-local', x: x, y: 0, z: 3.0));
    edges
      ..add(WaypointEdge(entryId, idoor, bidirectional: true))
      ..add(WaypointEdge(idoor, node, bidirectional: true));
    roomToDoor[room.roomId] = idoor;
    roomToNode[room.roomId] = node;
    nodeToRoom[node] = room.roomId;
    nodeToRoom[idoor] = room.roomId;
  }

  final built = WaypointGraph.build(nodes: nodes, edges: edges);
  if (built.isErr) return Err(built.failureOrNull!);
  return Ok(IndoorStarGraph._(
    spaceId: spaceId,
    graph: built.value,
    entryId: entryId,
    roomToDoor: roomToDoor,
    roomToNode: roomToNode,
    nodeToRoom: nodeToRoom,
  ));
}