/// v2.1 §9.5/E6 AI 世界状态：快照构建器 / 室内星型图 / 决策 schema / 上下文段。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/world/ai_world_decision.dart';
import 'package:jingyu_host/src/ai/world/world_context.dart';
import 'package:jingyu_host/src/world/indoor_graph.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/snapshot.dart';
import 'package:jingyu_host/world_snapshot_port.dart';
import 'package:test/test.dart';

RoomLayout _room(String id, {int furniture = 2}) => RoomLayout(
      roomId: id,
      name: '房间$id',
      furniture: [
        for (var i = 0; i < furniture; i++)
          FurniturePlacement(
            itemId: '${id}_item_$i',
            assetId: 'preset:modern:$i',
            x: i.toDouble(),
            y: 0,
            z: 0,
            rotation: 0,
          ),
      ],
    );

SpaceLayout _layout(int version, List<RoomLayout> rooms) => SpaceLayout(
      spaceId: 'owner_a',
      version: version,
      style: RoomStyle.modern,
      mainColor: null,
      rooms: rooms,
      updatedAt: DateTime.utc(2026, 12, 11),
    );

SpaceLayout _manifestLayout({bool reversed = false}) {
  final manifest = InteriorManifest.canonical;
  final ids = manifest.roomIds;
  final ordered = reversed ? ids.reversed.toList(growable: false) : ids;
  return SpaceLayout(
    spaceId: 'owner_a',
    version: 3,
    style: RoomStyle.modern,
    mainColor: null,
    rooms: [
      for (final id in ordered) _room(id, furniture: 1),
    ],
    updatedAt: DateTime.utc(2026, 12, 11),
    format: SpaceLayoutFormat.manifest,
    manifestVersion: manifest.version,
    manifestSha256: manifest.sha256Hex,
  );
}

PresenceRecord _record(
  String id, {
  String space = 'owner_a',
  PresenceMotion motion = PresenceMotion.idle,
  String? cellId,
}) =>
    PresenceRecord(
      residentId: id,
      spaceId: space,
      position: Position(cellId == null ? 0 : 1, 0, 2),
      motion: motion,
      updatedAt: DateTime.utc(2026, 12, 11),
      cellId: cellId,
    );

void main() {
  group('WorldSnapshot 构建器', () {
    test('房间/家具/在场者/可达为 fact|derived，家具语义缺失进 unknown', () {
      final snapshot = buildWorldSnapshot(WorldSnapshotInput(
        selfRecord: _record('ai_1', cellId: 'study'),
        layout: _manifestLayout(),
        occupants: [
          _record('ai_1', motion: PresenceMotion.sit, cellId: 'study'),
          _record('owner_a'),
        ],
        visits: const <VisitSession>[],
        asOf: DateTime.utc(2026, 12, 11),
        roles: const {'owner_a': 'owner', 'ai_1': 'own_ai'},
        activity: 'reading',
      ));
      final json = snapshot.toJson();
      expect(json['kind'], 'world_snapshot');
      expect((json['home']! as Map)['rooms'], hasLength(12));
      expect(snapshot.reachableRooms, hasLength(12));
      expect(snapshot.selfRoomId, 'study');
      expect(
        snapshot.unknown.any((u) => u['reason'] == 'asset_semantics_missing'),
        isTrue,
      );
      final occupants = json['occupants']! as List;
      expect(occupants.first, containsPair('residentId', 'ai_1'));
      expect(occupants.first, containsPair('role', 'own_ai'));
    });

    test('有界：超房间/家具/在场者上限被截断并记 unknown', () {
      final rooms = [
        for (var i = 0; i < WorldSnapshotLimits.maxRooms + 3; i++)
          _room('r$i', furniture: WorldSnapshotLimits.maxFurniturePerRoom + 5),
      ];
      final occupants = [
        for (var i = 0; i < WorldSnapshotLimits.maxOccupants + 4; i++)
          _record('p$i'),
      ];
      final snapshot = buildWorldSnapshot(WorldSnapshotInput(
        selfRecord: _record('p0'),
        layout: _layout(1, rooms),
        occupants: occupants,
        visits: const <VisitSession>[],
        asOf: DateTime.utc(2026, 12, 11),
      ));
      expect(snapshot.rooms.length, WorldSnapshotLimits.maxRooms);
      expect(snapshot.occupants.length, WorldSnapshotLimits.maxOccupants);
      expect(snapshot.rooms.first.furniture.length,
          WorldSnapshotLimits.maxFurniturePerRoom);
      expect(snapshot.rooms.first.truncatedFurniture, 5);
      expect(snapshot.unknown.any((u) => u['field'] == 'home.rooms'), isTrue);
      expect(utf8.encode(buildWorldContext(snapshot)).length,
          lessThanOrEqualTo(worldContextMaxBytes));
    });
  });

  group('室内 manifest 门洞图', () {
    test('入口可达 12 区，书房到 LDK 经走廊与两侧门锚点', () {
      final graph = buildIndoorGraph(spaceId: 'owner_a', layout: _manifestLayout()).value;
      for (final roomId in graph.roomIds) {
        expect(graph.pathFromEntry(roomId).isOk, isTrue, reason: roomId);
      }
      final path = graph.pathBetween('study', 'ldk').value;
      expect(path.waypointIds.first, graph.roomNode('study'));
      expect(path.waypointIds.last, graph.roomNode('ldk'));
      expect(path.waypointIds, contains('door:study:study'));
      expect(path.waypointIds, contains('door:study:corridor'));
      expect(path.waypointIds, contains('room:corridor'));
      expect(path.waypointIds, contains('door:ldk_corridor:corridor'));
      expect(path.waypointIds, contains('door:ldk_corridor:ldk'));
      expect(path.waypointIds, isNot(contains('entry')));
      expect(path.cost, greaterThan(0));
    });

    test('布局房间重排/改中文名不改变节点坐标或路径；legacy 不猜路径', () {
      final graph = buildIndoorGraph(spaceId: 'owner_a', layout: _manifestLayout()).value;
      final reversed = buildIndoorGraph(spaceId: 'owner_a', layout: _manifestLayout(reversed: true)).value;
      expect(reversed.positionOf('room:study'), isNotNull);
      expect(reversed.positionOf('room:study')!.x, graph.positionOf('room:study')!.x);
      expect(reversed.positionOf('room:study')!.z, graph.positionOf('room:study')!.z);
      expect(reversed.pathBetween('study', 'ldk').value.waypointIds,
          graph.pathBetween('study', 'ldk').value.waypointIds);
      expect(graph.pathBetween('study', 'attic').isErr, isTrue);
      final legacy = buildIndoorGraph(
        spaceId: 'owner_a',
        layout: _layout(1, [_room('room-1')]),
      );
      expect(legacy.isErr, isTrue);
      expect(legacy.failureOrNull?.code, FailureCode.invalidArgument);
    });
  });

  group('AiWorldDecision 严格解码', () {
    Map<String, Object?> validItem() => {
          'start': '12:00',
          'end': '13:00',
          'activity': 'cooking',
          'destination': {'kind': 'room', 'roomId': 'room-3'},
          'note': '做顿午饭',
        };

    test('合法决策解析 items', () {
      final result = decodeAiWorldDecision({'items': [validItem()]});
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      final item = result.value.items.single;
      expect(item.activity.name, 'cooking');
      expect(item.roomId, 'room-3');
      expect(item.startMinute, 720);
      expect(item.endMinute, 780);
    });

    test('非法活动/坐标字段/room 缺 roomId 的 item 整条丢弃', () {
      final result = decodeAiWorldDecision({
        'items': [
          {
            'start': '12:00',
            'end': '13:00',
            'activity': 'flying',
            'destination': {'kind': 'room', 'roomId': 'r'},
          },
          {...validItem(), 'x': 1.0},
          {
            'start': '12:00',
            'end': '13:00',
            'activity': 'reading',
            'destination': {'kind': 'room'},
          },
          validItem(),
        ],
      });
      expect(result.isOk, isTrue);
      expect(result.value.items.length, 1);
      expect(result.value.items.single.activity.name, 'cooking');
    });

    test('无合法项且无 visitIntent 返回错误', () {
      final result = decodeAiWorldDecision({
        'items': [
          {'start': 'bad', 'end': '13:00', 'activity': 'reading'},
        ],
      });
      expect(result.isErr, isTrue);
    });

    test('visitIntent 合法保留、非法 location 丢弃', () {
      final ok = decodeAiWorldDecision({
        'items': [validItem()],
        'visitIntent': {'hostOwnerId': 'friend_b', 'location': 'yard'},
      });
      expect(ok.value.visitIntent?['location'], 'yard');
      final bad = decodeAiWorldDecision({
        'items': [validItem()],
        'visitIntent': {'hostOwnerId': 'friend_b', 'location': 'teleport'},
      });
      expect(bad.value.visitIntent, isNull);
    });
  });

  group('WorldContext 构建器', () {
    test('包含事实/派生/意向/未知与措辞纪律，且有界 ≤1024', () {
      final snapshot = buildWorldSnapshot(WorldSnapshotInput(
        selfRecord: _record('ai_1', cellId: 'room-1'),
        layout: _layout(2, [_room('room-1'), _room('room-2', furniture: 0)]),
        occupants: [_record('owner_a')],
        visits: const <VisitSession>[],
        asOf: DateTime.utc(2026, 12, 11),
        roles: const {'owner_a': 'owner'},
        activity: 'reading',
        intent: {'activity': 'reading', 'roomId': 'room-2'},
      ));
      final text = buildWorldContext(snapshot);
      expect(text, contains('事实'));
      expect(text, contains('派生'));
      expect(text, contains('意向'));
      expect(text, contains('措辞纪律'));
      expect(utf8.encode(text).length, lessThanOrEqualTo(worldContextMaxBytes));
    });

    test('超长快照整行取舍后仍保留措辞纪律尾部', () {
      final manyRooms = [
        for (var i = 0; i < WorldSnapshotLimits.maxRooms; i++)
          RoomLayout(
            roomId: 'room-$i',
            name: '很长的房间名字' * 6,
            furniture: [
              for (var j = 0; j < WorldSnapshotLimits.maxFurniturePerRoom; j++)
                FurniturePlacement(itemId: 'item-$i-$j', assetId: 'asset'),
            ],
          ),
      ];
      final big = buildWorldSnapshot(WorldSnapshotInput(
        selfRecord: _record('ai'),
        layout: _layout(1, manyRooms),
        occupants: const [],
        visits: const [],
        asOf: DateTime.utc(2026, 12, 11),
      ));
      final text = buildWorldContext(big);
      expect(utf8.encode(text).length, lessThanOrEqualTo(worldContextMaxBytes));
      expect(text, contains('措辞纪律'));
      // Whole lines only: every kept line starts with a known label; no line
      // is cut mid-way by the byte budget.
      const prefixes = <String>[
        '【世界快照',
        '事实：',
        '派生：',
        '意向',
        '动作只读投影',
        '动作证据：',
        '未知',
        '措辞纪律',
      ];
      for (final line in text.trimRight().split('\n')) {
        expect(
          prefixes.any(line.startsWith),
          isTrue,
          reason: line,
        );
      }
    });

    test('emoji/中文多字节按 UTF-8 字节预算整行取舍，不切坏码点', () {
      final snapshot = buildWorldSnapshot(WorldSnapshotInput(
        selfRecord: _record('ai_1', cellId: 'room-1'),
        layout: _layout(1, [
          RoomLayout(
            roomId: 'room-1',
            name: '花房🌸很长的房间名' * 8,
            furniture: [
              for (var i = 0; i < WorldSnapshotLimits.maxFurniturePerRoom; i++)
                FurniturePlacement(itemId: 'item-🌸-$i', assetId: 'asset'),
            ],
          ),
        ]),
        occupants: [_record('owner_🌸')],
        visits: const <VisitSession>[],
        asOf: DateTime.utc(2026, 12, 11),
        roles: const {'owner_🌸': 'owner'},
        activity: '养花🌸',
      ));
      final text = buildWorldContext(snapshot);
      final bytes = utf8.encode(text).length;
      expect(bytes, lessThanOrEqualTo(worldContextMaxBytes));
      // Decoding back succeeds: no half surrogate / broken multi-byte sequence.
      expect(utf8.decode(utf8.encode(text)), text);
      expect(text, contains('措辞纪律'));
      expect(text, contains('事实：你现在在空间'));
      expect(text, contains('养花🌸'));
    });
  });

  group('WorldSnapshotService（实现中立端口）', () {
    test('从内存 presence+layout 生成快照', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
      final presence = InMemoryPresenceService(clock: clock);
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      await layouts.save(
        spaceId: 'owner_a',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: [_room('room-1'), _room('room-2')],
      );
      await presence.registerResident(residentId: 'ai_1', homeSpaceId: 'owner_a');
      await presence.move(
        residentId: 'ai_1',
        spaceId: 'owner_a',
        position: const Position(1, 0, 2),
        motion: PresenceMotion.sit,
        location: VisitLocation.indoor,
        cellId: 'room-1',
      );
      final service = WorldSnapshotService(
        presence: presence,
        layouts: layouts,
        clock: clock,
      );
      final WorldSnapshotPort port = service;
      final result = await port.snapshotFor(
        ownerId: 'owner_a',
        selfResidentId: 'ai_1',
        activity: 'reading',
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      final snapshot = result.value;
      expect(snapshot.selfSpaceId, 'owner_a');
      expect(snapshot.selfRoomId, 'room-1');
      expect(snapshot.selfMotion, 'sit');
      expect(snapshot.rooms.length, 2);
      expect(snapshot.occupants.single.residentId, 'ai_1');
      expect(snapshot.activity, 'reading');
    });
  });
}