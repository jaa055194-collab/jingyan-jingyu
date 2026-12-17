/// R3/W1 室内空间清单（宿主/three 同源宿主帧）。
///
/// 单一来源是 [interiorManifestJson]（由网页包生成器产出并写入
/// `interior_manifest_data.g.dart`）。运行时只做严格解析与查询，不再做坐标换算：
/// 清单坐标已经是宿主/three.js 的 Y-up 地面坐标 (x, z)，即 Blender `(x,y,z)`
/// 经 `(x,z,-y)` 映射后的结果。旧房序、9×9/9×6 回退盒与中文房名猜测不在此模型内。
library;

export 'interior_manifest_data.g.dart';

import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'interior_manifest_data.g.dart';

/// 一端坐标（Y 为竖直向上；地面平面为 x/z）。
class InteriorPoint {
  const InteriorPoint(this.x, this.y, this.z);

  final double x;
  final double y;
  final double z;

  bool get isFinite => x.isFinite && y.isFinite && z.isFinite;

  double distanceTo(InteriorPoint other) {
    final dx = x - other.x;
    final dy = y - other.y;
    final dz = z - other.z;
    return math.sqrt(dx * dx + dy * dy + dz * dz);
  }
}

/// 坐标契约：Blender Z-up `(x,y,z)` ↔ 宿主/three Y-up `(x,z,-y)`。
///
/// 清单落盘值即宿主值；这两个函数用于源/宿主关键点往返校验与外部数据导入，
/// 运行时读取清单不得再次调用（否则会二次翻转）。
abstract final class InteriorCoordinate {
  static InteriorPoint blenderToHost(double x, double y, double z) =>
      InteriorPoint(x, z, y == 0 ? 0 : -y);

  static ({double x, double y, double z}) hostToBlender(InteriorPoint p) =>
      (x: p.x, y: p.z == 0 ? 0 : -p.z, z: p.y);
}

class InteriorRoom {
  const InteriorRoom({
    required this.id,
    required this.name,
    required this.floor,
    required this.minX,
    required this.maxX,
    required this.minZ,
    required this.maxZ,
    required this.anchor,
  });

  final String id;
  final String name;
  final String floor;
  final double minX;
  final double maxX;
  final double minZ;
  final double maxZ;
  final InteriorPoint anchor;

  bool contains(double x, double z) =>
      x >= minX && x <= maxX && z >= minZ && z <= maxZ;

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'floor': floor,
        'minX': minX,
        'maxX': maxX,
        'minZ': minZ,
        'maxZ': maxZ,
        'anchor': {'x': anchor.x, 'z': anchor.z},
      };
}

class InteriorFurniture {
  const InteriorFurniture({
    required this.id,
    required this.asset,
    required this.room,
    required this.minX,
    required this.maxX,
    required this.minZ,
    required this.maxZ,
    required this.height,
  });

  final String id;
  final String asset;
  final String room;
  final double minX;
  final double maxX;
  final double minZ;
  final double maxZ;
  final double height;
}

class InteriorDoor {
  const InteriorDoor({
    required this.id,
    required this.kind,
    required this.connects,
    required this.hinge,
    required this.dir,
    required this.width,
    required this.center,
    required this.sides,
    required this.openDeg,
    required this.leafNode,
  });

  final String id;

  /// `door`（带轴铰链门，openDeg 非 0）或 `arch`（常开洞，openDeg null）。
  final String kind;
  final List<String> connects;

  /// 门板转轴（host 坐标地面点）。
  final InteriorPoint hinge;

  /// 关闭时门板从铰链延伸的单位方向（地面 x/z）。
  final InteriorPoint dir;
  final double width;

  /// 门洞中心（铰链 + dir * width / 2）。
  final InteriorPoint center;

  /// 每个非 outside 连接房间一侧的室内安全锚点。
  final Map<String, InteriorPoint> sides;
  final double? openDeg;
  final String? leafNode;

  bool get isHinged => kind == 'door';

  bool get isArch => kind == 'arch';
}

class InteriorAnchors {
  const InteriorAnchors({
    required this.entryRoomId,
    required this.entry,
    required this.rooms,
    required this.doorSides,
  });

  final String entryRoomId;
  final InteriorPoint entry;
  final Map<String, InteriorPoint> rooms;
  final Map<String, Map<String, InteriorPoint>> doorSides;
}

/// 解析并校验后的室内清单。只从生成的 canonical JSON 构建。
class InteriorManifest {
  InteriorManifest._({
    required this.version,
    required this.sha256Hex,
    required this.rooms,
    required this.doors,
    required this.furniture,
    required this.anchors,
    required this.entryAnchor,
  });

  final int version;
  final String sha256Hex;
  final Map<String, InteriorRoom> rooms;
  final Map<String, InteriorDoor> doors;
  final List<InteriorFurniture> furniture;
  final InteriorAnchors anchors;
  final InteriorPoint entryAnchor;

  static const int supportedVersion = 3;
  static const int expectedRoomCount = 12;
  static const int expectedHingedDoorCount = 9;
  static const int expectedArchCount = 4;
  static const int expectedFurnitureCount = 56;

  static InteriorManifest? _canonical;

  /// 宿主实际使用的 canonical 清单（解析一次，校验 SHA-256 与完整契约）。
  static InteriorManifest get canonical => _canonical ??= parse(interiorManifestJson);

  static String sha256OfJson(String json) =>
      sha256.convert(utf8.encode(json)).toString();

  static InteriorManifest parse(String json, {String? expectedSha256}) {
    final actualSha = sha256OfJson(json);
    final expected = expectedSha256 ?? (json == interiorManifestJson ? interiorManifestSha256 : null);
    if (expected == null) {
      throw const FormatException('interior manifest checksum is required');
    }
    if (actualSha != expected) {
      throw const FormatException('interior manifest checksum mismatch');
    }
    final Object? raw;
    try {
      raw = jsonDecode(json);
    } on FormatException {
      throw const FormatException('interior manifest is not valid JSON');
    }
    if (raw is! Map<String, Object?>) {
      throw const FormatException('interior manifest is not an object');
    }
    if (raw['version'] != supportedVersion) {
      throw FormatException('unsupported interior manifest version ${raw['version']}');
    }
    final counts = raw['counts'];
    if (counts is! Map<String, Object?> ||
        counts['rooms'] != expectedRoomCount ||
        counts['hingedDoors'] != expectedHingedDoorCount ||
        counts['arches'] != expectedArchCount ||
        counts['furniture'] != expectedFurnitureCount) {
      throw const FormatException('interior manifest counts do not match the W1 contract');
    }

    double numOf(Object? value, String field) {
      if (value is! num || !value.isFinite) throw FormatException('bad $field');
      return value.toDouble();
    }

    Map<String, Object?> objOf(Object? value, String field) {
      if (value is! Map<String, Object?>) throw FormatException('bad $field');
      return value;
    }

    List<Object?> listOf(Object? value, String field) {
      if (value is! List<Object?>) throw FormatException('bad $field');
      return value;
    }

    InteriorPoint pointOf(Object? value, {bool requireGround = true}) {
      final m = objOf(value, 'point');
      if (requireGround) return InteriorPoint(numOf(m['x'], 'point.x'), 0, numOf(m['z'], 'point.z'));
      return InteriorPoint(
        numOf(m['x'], 'point.x'),
        numOf(m['y'], 'point.y'),
        numOf(m['z'], 'point.z'),
      );
    }

    final anchorsRaw = objOf(raw['anchors'], 'anchors');
    final anchorRoomsRaw = objOf(anchorsRaw['rooms'], 'anchors.rooms');
    final rooms = <String, InteriorRoom>{};
    final roomsRaw = listOf(raw['rooms'], 'rooms');
    if (roomsRaw.length != expectedRoomCount) {
      throw const FormatException('interior manifest room count mismatch');
    }
    for (final r in roomsRaw) {
      final m = objOf(r, 'room');
      final id = m['id'];
      if (id is! String || id.isEmpty || rooms.containsKey(id)) {
        throw FormatException('bad or duplicate room id $id');
      }
      final room = InteriorRoom(
        id: id,
        name: m['name'] is String ? m['name']! as String : id,
        floor: m['floor'] is String ? m['floor']! as String : 'wood',
        minX: numOf(m['minX'], 'room.minX'),
        maxX: numOf(m['maxX'], 'room.maxX'),
        minZ: numOf(m['minZ'], 'room.minZ'),
        maxZ: numOf(m['maxZ'], 'room.maxZ'),
        anchor: pointOf(anchorRoomsRaw[id]),
      );
      if (room.maxX <= room.minX || room.maxZ <= room.minZ) {
        throw FormatException('room $id has invalid bounds');
      }
      if (!room.contains(room.anchor.x, room.anchor.z)) {
        throw FormatException('room $id anchor is outside its bounds');
      }
      rooms[id] = room;
    }

    final doors = <String, InteriorDoor>{};
    final doorsRaw = listOf(raw['doors'], 'doors');
    for (final d in doorsRaw) {
      final m = objOf(d, 'door');
      final id = m['id'];
      if (id is! String || id.isEmpty || doors.containsKey(id)) {
        throw FormatException('bad or duplicate door id $id');
      }
      final kind = m['kind'];
      if (kind != 'door' && kind != 'arch') throw FormatException('door $id has bad kind');
      final connectsRaw = listOf(m['connects'], 'door.connects');
      if (connectsRaw.length != 2 || connectsRaw.any((c) => c is! String)) {
        throw FormatException('door $id has bad connects');
      }
      final connects = connectsRaw.cast<String>().toList(growable: false);
      if (connects[0] == connects[1]) throw FormatException('door $id self-connects');
      for (final c in connects) {
        if (c != 'outside' && !rooms.containsKey(c)) {
          throw FormatException('door $id connects unknown room $c');
        }
      }
      final hinge = pointOf(m['hinge']);
      final dir = pointOf(m['dir']);
      final width = numOf(m['width'], 'door.width');
      if (width <= 0 || (dir.x.abs() + dir.z.abs() - 1).abs() > 1e-6) {
        throw FormatException('door $id has bad geometry');
      }
      final openRaw = m['openDeg'];
      final double? openDeg;
      if (kind == 'arch') {
        if (openRaw != null) throw FormatException('opening $id must have null openDeg');
        openDeg = null;
      } else {
        if (openRaw is! num || !openRaw.isFinite || openRaw == 0 || openRaw.abs() > 90) {
          throw FormatException('hinged door $id needs a non-zero openDeg within ±90');
        }
        openDeg = openRaw.toDouble();
      }
      final leaf = m['leafNode'];
      if (kind == 'door' && (leaf is! String || leaf.isEmpty)) {
        throw FormatException('hinged door $id needs leafNode');
      }
      if (kind == 'arch' && leaf != null) {
        throw FormatException('opening $id must not have a leafNode');
      }
      final center = InteriorPoint(hinge.x + dir.x * width / 2, 0, hinge.z + dir.z * width / 2);
      doors[id] = InteriorDoor(
        id: id,
        kind: kind as String,
        connects: connects,
        hinge: hinge,
        dir: dir,
        width: width,
        center: center,
        sides: const <String, InteriorPoint>{},
        openDeg: openDeg,
        leafNode: leaf is String ? leaf : null,
      );
    }
    final hinged = doors.values.where((d) => d.isHinged).length;
    final arches = doors.values.where((d) => d.isArch).length;
    if (hinged != expectedHingedDoorCount || arches != expectedArchCount) {
      throw const FormatException('interior manifest door counts do not match W1');
    }

    final furniture = <InteriorFurniture>[];
    final furnitureIds = <String>{};
    for (final f in listOf(raw['furniture'], 'furniture')) {
      final m = objOf(f, 'furniture');
      final id = m['id'];
      if (id is! String || id.isEmpty || !furnitureIds.add(id)) {
        throw FormatException('bad or duplicate furniture id $id');
      }
      final room = m['room'];
      if (room is! String || !rooms.containsKey(room)) {
        throw FormatException('furniture $id references unknown room $room');
      }
      final minX = numOf(m['minX'], 'furniture.minX');
      final maxX = numOf(m['maxX'], 'furniture.maxX');
      final minZ = numOf(m['minZ'], 'furniture.minZ');
      final maxZ = numOf(m['maxZ'], 'furniture.maxZ');
      if (maxX <= minX || maxZ <= minZ) throw FormatException('furniture $id has bad footprint');
      furniture.add(InteriorFurniture(
        id: id,
        asset: m['asset'] is String ? m['asset']! as String : '',
        room: room,
        minX: minX,
        maxX: maxX,
        minZ: minZ,
        maxZ: maxZ,
        height: numOf(m['height'], 'furniture.height'),
      ));
    }
    if (furniture.length != expectedFurnitureCount) {
      throw const FormatException('interior manifest furniture count mismatch');
    }

    final entryRaw = objOf(anchorsRaw['entry'], 'anchors.entry');
    final entryRoom = entryRaw['roomId'];
    if (entryRoom is! String || !rooms.containsKey(entryRoom)) {
      throw const FormatException('entry anchor references unknown room');
    }
    final entry = pointOf(entryRaw);
    if (!rooms[entryRoom]!.contains(entry.x, entry.z)) {
      throw const FormatException('entry anchor is outside its room');
    }
    final roomAnchors = <String, InteriorPoint>{};
    final anchorRooms = objOf(anchorsRaw['rooms'], 'anchors.rooms');
    for (final id in rooms.keys) {
      final p = pointOf(anchorRooms[id]);
      if (!rooms[id]!.contains(p.x, p.z)) {
        throw FormatException('anchor for room $id is outside its bounds');
      }
      roomAnchors[id] = p;
    }
    final doorSides = <String, Map<String, InteriorPoint>>{};
    final anchorDoors = objOf(anchorsRaw['doors'], 'anchors.doors');
    for (final door in doors.values) {
      final a = objOf(anchorDoors[door.id], 'anchors.doors.${door.id}');
      final centerRaw = pointOf(a['center']);
      if ((centerRaw.x - door.center.x).abs() > 1e-9 || (centerRaw.z - door.center.z).abs() > 1e-9) {
        throw FormatException('door ${door.id} anchor centre mismatch');
      }
      final sidesRaw = objOf(a['sides'], 'door.sides');
      final sides = <String, InteriorPoint>{};
      for (final roomId in door.connects) {
        if (roomId == 'outside') continue;
        final p = pointOf(sidesRaw[roomId]);
        if (!rooms[roomId]!.contains(p.x, p.z)) {
          throw FormatException('door ${door.id}/$roomId anchor is outside its room');
        }
        sides[roomId] = p;
      }
      doorSides[door.id] = sides;
      doors[door.id] = InteriorDoor(
        id: door.id,
        kind: door.kind,
        connects: door.connects,
        hinge: door.hinge,
        dir: door.dir,
        width: door.width,
        center: door.center,
        sides: sides,
        openDeg: door.openDeg,
        leafNode: door.leafNode,
      );
    }
    final anchors = InteriorAnchors(
      entryRoomId: entryRoom,
      entry: entry,
      rooms: Map<String, InteriorPoint>.unmodifiable(roomAnchors),
      doorSides: Map<String, Map<String, InteriorPoint>>.unmodifiable(doorSides),
    );
    return InteriorManifest._(
      version: supportedVersion,
      sha256Hex: actualSha,
      rooms: Map<String, InteriorRoom>.unmodifiable(rooms),
      doors: Map<String, InteriorDoor>.unmodifiable(doors),
      furniture: List<InteriorFurniture>.unmodifiable(furniture),
      anchors: anchors,
      entryAnchor: entry,
    );
  }

  /// 房间 id 的稳定排序（与布局 rooms 顺序无关）。
  List<String> get roomIds => rooms.keys.toList(growable: false);

  InteriorRoom? roomContaining(double x, double z) {
    for (final room in rooms.values) {
      if (room.contains(x, z)) return room;
    }
    return null;
  }

  /// 从入口锚点按“房间锚点 ↔ 门侧锚点 ↔ 对侧门侧锚点”可达的房间集合。
  List<String> reachableRooms() {
    final visitedRooms = <String>{};
    final visitedDoors = <String>{};
    final queue = <String>[anchors.entryRoomId];
    visitedRooms.add(anchors.entryRoomId);
    while (queue.isNotEmpty) {
      final roomId = queue.removeAt(0);
      for (final door in doors.values) {
        if (visitedDoors.contains(door.id) || !door.connects.contains(roomId)) continue;
        if (!door.sides.containsKey(roomId)) continue;
        visitedDoors.add(door.id);
        for (final next in door.connects) {
          if (next != 'outside' && visitedRooms.add(next)) queue.add(next);
        }
      }
    }
    return rooms.keys.where(visitedRooms.contains).toList(growable: false);
  }

  /// 门轴关键点汇总（证据/测试用）。
  Map<String, Object?> doorAxisSummary() => {
        'doors': doors.length,
        'hinged': doors.values.where((d) => d.isHinged).length,
        'arches': doors.values.where((d) => d.isArch).length,
        'angles': {for (final d in doors.values) d.id: d.openDeg},
      };
}
