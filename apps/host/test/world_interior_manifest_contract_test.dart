/// R3/W1 宿主坐标契约与版本化布局格式。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/indoor_graph.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/room_move.dart';
import 'package:test/test.dart';

List<RoomLayout> _uploadedRooms({String namePrefix = '任意中文_'}) {
  final manifest = InteriorManifest.canonical;
  return <RoomLayout>[
    for (final id in manifest.roomIds.reversed)
      RoomLayout(
        roomId: id,
        name: '$namePrefix$id',
        furniture: const <FurniturePlacement>[],
        bounds: const RoomBounds(minX: -1, maxX: 1, minZ: -1, maxZ: 1),
      ),
  ];
}

void main() {
  group('canonical interior manifest', () {
    test('12/9/4/56, checksum and coordinate round-trip', () {
      final manifest = InteriorManifest.canonical;
      expect(manifest.version, 3);
      expect(manifest.rooms, hasLength(12));
      expect(manifest.doors.values.where((d) => d.isHinged), hasLength(9));
      expect(manifest.doors.values.where((d) => d.isArch), hasLength(4));
      expect(manifest.furniture, hasLength(56));
      expect(manifest.sha256Hex, interiorManifestSha256);
      expect(InteriorManifest.sha256OfJson(interiorManifestJson), interiorManifestSha256);
      expect(() => InteriorManifest.parse('$interiorManifestJson '), throwsFormatException);

      final host = InteriorCoordinate.blenderToHost(1.25, 2.5, 3.75);
      expect(host.x, 1.25);
      expect(host.y, 3.75);
      expect(host.z, -2.5);
      final blender = InteriorCoordinate.hostToBlender(host);
      expect(blender.x, 1.25);
      expect(blender.y, 2.5);
      expect(blender.z, 3.75);
      expect(manifest.rooms['ldk']!.minZ, -8);
      expect(manifest.rooms['ldk']!.maxZ, 1);
      expect(manifest.doors['study']!.hinge.x, closeTo(-5.7, 1e-9));
      expect(manifest.doors['study']!.hinge.z, closeTo(2.5, 1e-9));
      expect(manifest.doors['masterbath']!.hinge.x, 9);
      expect(manifest.doors['masterbath']!.hinge.z, closeTo(6.65, 1e-9));
      expect(manifest.furniture.first.minZ, 0.46);
      expect(manifest.furniture.first.maxZ, 0.98);
    });

    test('all 9 hinged doors have a usable axis and entry reaches 12 rooms', () {
      final manifest = InteriorManifest.canonical;
      for (final door in manifest.doors.values.where((d) => d.isHinged)) {
        expect(door.openDeg, isNotNull);
        expect(door.openDeg, isNot(0));
        expect(door.openDeg!.abs(), lessThanOrEqualTo(90));
        expect(door.leafNode, isNotNull);
        expect(door.center.x, closeTo(door.hinge.x + door.dir.x * door.width / 2, 1e-9));
        expect(door.center.z, closeTo(door.hinge.z + door.dir.z * door.width / 2, 1e-9));
      }
      expect(manifest.reachableRooms(), hasLength(12));
      expect(manifest.entryAnchor.x, closeTo(11.9, 1e-9));
      expect(manifest.entryAnchor.z, closeTo(-7, 1e-9));
    });
  });

  group('manifest-backed layout and route graph', () {
    late InMemorySpaceLayoutStore store;
    late InteriorManifest manifest;

    setUp(() {
      store = InMemorySpaceLayoutStore();
      manifest = InteriorManifest.canonical;
    });

    test('format=2 canonicalizes names/bounds and keeps room order independent', () async {
      final saved = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms(),
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
      expect(saved.value.format, SpaceLayoutFormat.manifest);
      expect(saved.value.rooms.map((r) => r.roomId), manifest.roomIds);
      final ldk = saved.value.rooms.firstWhere((r) => r.roomId == 'ldk');
      expect(ldk.name, 'ldk');
      expect(ldk.bounds!.minX, -12.5);
      expect(ldk.bounds!.maxX, 2.5);
      expect(ldk.bounds!.minZ, -8);
      expect(ldk.bounds!.maxZ, 1);
      expect(saved.value.toJson()['manifestSha256'], manifest.sha256Hex);
    });

    test('format=2 rejects wrong checksum, missing rooms and unknown rooms', () async {
      final wrongSha = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms(),
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: '0' * 64,
      );
      expect(wrongSha.failureOrNull?.code, FailureCode.conflict);
      final missing = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms().sublist(1),
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      expect(missing.failureOrNull?.code, FailureCode.invalidArgument);
      final legacyWithIdentity = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms(),
        manifestSha256: manifest.sha256Hex,
      );
      expect(legacyWithIdentity.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('legacy rows stay readable and are never remapped', () async {
      final legacy = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: const <RoomLayout>[
          RoomLayout(roomId: 'room-1', name: '客厅', furniture: []),
        ],
      );
      expect(legacy.isOk, isTrue);
      expect(legacy.value.format, SpaceLayoutFormat.legacy);
      expect(legacy.value.version, 1);
      expect(legacy.value.rooms.single.roomId, 'room-1');
      final graph = buildIndoorGraph(spaceId: 'owner', layout: legacy.value);
      expect(graph.isErr, isTrue);
      expect(graph.failureOrNull?.code, FailureCode.invalidArgument);
      expect(resolveRoomForActivity('reading', legacy.value.rooms), isNull);
    });

    test('room move maps activities by canonical id, never by names', () async {
      final saved = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms(namePrefix: '卧室/书房/厨房/客厅_'),
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      final rooms = saved.value.rooms;
      expect(resolveRoomForActivity('sleeping', rooms), 'master');
      expect(resolveRoomForActivity('reading', rooms), 'study');
      expect(resolveRoomForActivity('cooking', rooms), 'ldk');
      expect(resolveRoomForActivity('waitingForYou', rooms), 'foyer');
      // R3/W4：补齐 wateringPlants → ldk（此前 14 项映射遗漏该活动）。
      expect(resolveRoomForActivity('wateringPlants', rooms), 'ldk');
      expect(resolveRoomForActivity('reading', rooms, preferredRoomId: 'attic'), isNull);
      expect(resolveRoomForActivity('reading', rooms, preferredRoomId: 'gallery'), 'gallery');
    });

    test('entry reaches every room and routes only through door anchors', () async {
      final saved = await store.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _uploadedRooms(),
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      final graph = buildIndoorGraph(spaceId: 'owner', layout: saved.value).value;
      for (final roomId in graph.roomIds) {
        expect(graph.pathFromEntry(roomId).isOk, isTrue, reason: roomId);
      }
      final path = graph.pathBetween('study', 'ldk').value;
      expect(path.waypointIds, contains('door:study:study'));
      expect(path.waypointIds, contains('door:study:corridor'));
      expect(path.waypointIds, contains('door:ldk_corridor:corridor'));
      expect(path.waypointIds, contains('door:ldk_corridor:ldk'));
      for (final id in path.waypointIds) {
        if (id == graph.entryId) continue;
        expect(graph.positionOf(id), isNotNull);
        if (id.startsWith('door:')) expect(graph.doorOfNode(id), isNotNull);
      }
    });
  });
}
