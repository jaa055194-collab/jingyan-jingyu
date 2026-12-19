/// R3/W4 活动锚点、门前等待点与 A* 实际拓扑测试。
library;

import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/action_route.dart';
import 'package:jingyu_host/src/world/activity_mapping.dart';
import 'package:jingyu_host/src/world/door_occupancy.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:test/test.dart';

SpaceLayout _manifestLayout({String spaceId = 'owner'}) {
  final manifest = InteriorManifest.canonical;
  return SpaceLayout(
    spaceId: spaceId,
    version: 3,
    style: RoomStyle.modern,
    mainColor: null,
    rooms: [
      for (final id in manifest.roomIds)
        RoomLayout(roomId: id, name: id, furniture: const []),
    ],
    updatedAt: DateTime.utc(2026, 12, 19),
    format: SpaceLayoutFormat.manifest,
    manifestVersion: manifest.version,
    manifestSha256: manifest.sha256Hex,
  );
}

SpaceLayout _legacyLayout() => SpaceLayout(
  spaceId: 'owner',
  version: 1,
  style: RoomStyle.modern,
  mainColor: null,
  rooms: const [RoomLayout(roomId: 'room-1', name: '旧房', furniture: [])],
  updatedAt: DateTime.utc(2026, 12, 19),
);

void main() {
  group('R3/W4 活动锚点目录', () {
    test('每个映射候选都有锚点，对齐点使用 manifest 安全房间锚点且不压家具', () {
      final layout = _manifestLayout();
      final built = ActivityAnchorCatalog.forLayout(
        spaceId: 'owner',
        layout: layout,
      );
      expect(built.isOk, isTrue, reason: built.failureOrNull?.message);
      final catalog = built.value;
      final manifest = InteriorManifest.canonical;
      for (final mapping in worldActivityMappings.values) {
        final anchors = catalog.candidatesFor(mapping.activity);
        expect(
          anchors.map((a) => a.roomId).toList(),
          mapping.candidateRoomIds,
          reason: mapping.activity,
        );
        for (final anchor in anchors) {
          expect(anchor.alignNodeId, 'room:${anchor.roomId}');
          expect(anchor.spotId, 'spot:${mapping.activity}:${anchor.roomId}');
          final room = manifest.rooms[anchor.roomId]!;
          expect(room.contains(anchor.position.x, anchor.position.z), isTrue);
          for (final furniture in manifest.furniture.where(
            (f) => f.room == anchor.roomId,
          )) {
            final inside =
                anchor.position.x > furniture.minX &&
                anchor.position.x < furniture.maxX &&
                anchor.position.z > furniture.minZ &&
                anchor.position.z < furniture.maxZ;
            expect(
              inside,
              isFalse,
              reason: '${anchor.id} 落在家具 ${furniture.id} 内',
            );
          }
          // 节点坐标即 manifest 安全锚点，不是临时造点。
          final wp = catalog.structuralGraph.graph.node(anchor.alignNodeId)!;
          expect(wp.x, room.anchor.x);
          expect(wp.z, room.anchor.z);
        }
      }
    });

    test('未知活动/legacy 布局不生成锚点目录，不猜旧房序', () {
      final built = ActivityAnchorCatalog.forLayout(
        spaceId: 'owner',
        layout: _legacyLayout(),
      );
      expect(built.isErr, isTrue);
      expect(built.failureOrNull?.code, FailureCode.invalidArgument);
      final catalog = ActivityAnchorCatalog.forLayout(
        spaceId: 'owner',
        layout: _manifestLayout(),
      ).value;
      expect(catalog.candidatesFor('flying'), isEmpty);
    });
  });

  group('R3/W4 实际拓扑 A*', () {
    late ActivityAnchorCatalog catalog;
    late ActionRoutePlanner planner;
    late ActivityAnchor readingStudy;
    late ActivityAnchor readingLdk;
    late ActivityAnchor cookingLdk;

    setUp(() {
      final layout = _manifestLayout();
      catalog = ActivityAnchorCatalog.forLayout(
        spaceId: 'owner',
        layout: layout,
      ).value;
      planner = ActionRoutePlanner(catalog);
      readingStudy = catalog.candidatesFor('reading').first;
      readingLdk = catalog.candidatesFor('reading')[1];
      cookingLdk = catalog.candidatesFor('cooking').single;
    });

    test('study→ldk：路径经过 corridors 与两侧门锚点，再落到 ldk 安全对齐点', () {
      final plan = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: cookingLdk,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(plan.status, ActionRouteStatus.ready);
      expect(plan.failureReason, isNull);
      expect(plan.waypointIds, [
        'room:study',
        'door:study:study',
        'door:study:corridor',
        'room:corridor',
        'door:ldk_corridor:corridor',
        'door:ldk_corridor:ldk',
        'room:ldk',
      ]);
      expect(plan.waypointIds, isNot(contains('entry')));
      expect(plan.isReady, isTrue);
      expect(plan.cost, greaterThan(30));
      expect(plan.waypointIds.last, cookingLdk.alignNodeId);
    });

    test('已在目标房间时路径仅对齐节点、代价为 0', () {
      final plan = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: readingStudy,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(plan.status, ActionRouteStatus.ready);
      expect(plan.waypointIds, ['room:study']);
      expect(plan.cost, 0);
    });

    test('关闭的铰链门：走到本侧门前等待锚点，不穿越，也不绕不存在的路', () {
      final closedStudy = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: cookingLdk,
        doorStatus: (id) =>
            id == 'study' ? DoorStatus.closed : DoorStatus.open,
      );
      expect(closedStudy.status, ActionRouteStatus.waitAtDoor);
      expect(closedStudy.doorId, 'study');
      expect(closedStudy.waitNodeId, 'door:study:study');
      // 门前等待点必须落在 W3 0.75m 门洞占用区外；门侧 0.6m 穿越锚点不能兼任等待点。
      final waitPoint = closedStudy.waitPoint;
      expect(waitPoint, isNotNull);
      expect(
        DoorOccupancyGeometry.thresholdFor('study')!
            .contains(waitPoint!.x, waitPoint.z),
        isFalse,
      );
      expect(waitPoint.z, greaterThan(3.1));
      expect(closedStudy.polyline.last.x, waitPoint.x);
      expect(closedStudy.polyline.last.z, waitPoint.z);
      expect(closedStudy.waypointIds, ['room:study', 'door:study:study']);
      expect(closedStudy.cost, greaterThan(0));
      expect(closedStudy.waypointIds, isNot(contains('door:study:corridor')));

      final corridorClosed = planner.plan(
        fromNodeId: catalog.roomNode('corridor'),
        anchor: readingStudy,
        doorStatus: (id) =>
            id == 'study' ? DoorStatus.closed : DoorStatus.open,
      );
      expect(corridorClosed.status, ActionRouteStatus.waitAtDoor);
      expect(corridorClosed.doorId, 'study');
      expect(corridorClosed.waitNodeId, 'door:study:corridor');
      expect(corridorClosed.waypointIds, [
        'room:corridor',
        'door:study:corridor',
      ]);
    });

    test('锁门是不可等待的阻断：返回 door_locked 与门前锚点，不宣告可达', () {
      final locked = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: cookingLdk,
        doorStatus: (id) =>
            id == 'ldk_corridor' ? DoorStatus.locked : DoorStatus.open,
      );
      expect(locked.status, ActionRouteStatus.blocked);
      expect(locked.failureReason, 'door_locked');
      expect(locked.doorId, 'ldk_corridor');
      expect(locked.waitNodeId, 'door:ldk_corridor:corridor');
      expect(locked.waypointIds.last, 'door:ldk_corridor:corridor');
      expect(locked.waypointIds, isNot(contains('door:ldk_corridor:ldk')));
    });

    test('开门后可从门前等待锚点续算到对齐点', () {
      final resumed = planner.plan(
        fromNodeId: 'door:ldk_corridor:corridor',
        anchor: cookingLdk,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(resumed.status, ActionRouteStatus.ready);
      expect(resumed.waypointIds, [
        'door:ldk_corridor:corridor',
        'door:ldk_corridor:ldk',
        'room:ldk',
      ]);
    });

    test('读书回退到客厅时走 study→corridor→ldk 实际拓扑，而非直线穿越', () {
      final plan = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: readingLdk,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(plan.status, ActionRouteStatus.ready);
      expect(plan.waypointIds, containsAllInOrder(<String>[
        'room:study',
        'room:corridor',
        'room:ldk',
      ]));
      expect(plan.waypointIds.last, readingLdk.alignNodeId);
    });

    test('未知起点返回 blocked invalid_start，不抛异常', () {
      final plan = planner.plan(
        fromNodeId: 'room:attic',
        anchor: cookingLdk,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(plan.status, ActionRouteStatus.blocked);
      expect(plan.failureReason, 'invalid_start');
      expect(plan.waypointIds, isEmpty);
    });

    test('实际行走折线避开家具（study 脚凳、ldk 边桌/茶几），不是直线穿模', () {
      final manifest = InteriorManifest.canonical;
      const clearance = 0.24;
      final plan = planner.plan(
        fromNodeId: catalog.roomNode('study'),
        anchor: cookingLdk,
        doorStatus: (_) => DoorStatus.open,
      );
      expect(plan.status, ActionRouteStatus.ready);
      expect(plan.polyline.length, greaterThan(plan.waypointIds.length));
      for (var i = 1; i < plan.polyline.length; i++) {
        final a = plan.polyline[i - 1];
        final b = plan.polyline[i];
        for (final furniture in manifest.furniture) {
          expect(
            _segmentHitsRect(
              a.x,
              a.z,
              b.x,
              b.z,
              furniture.minX - clearance,
              furniture.maxX + clearance,
              furniture.minZ - clearance,
              furniture.maxZ + clearance,
            ),
            isFalse,
            reason:
                'segment $i (${a.x},${a.z})->(${b.x},${b.z}) hits ${furniture.id}',
          );
        }
      }
      // 折线首尾与节点路径一致；累计代价按折线长度计。
      final first = catalog.structuralGraph.graph.node(plan.waypointIds.first)!;
      final last = catalog.structuralGraph.graph.node(plan.waypointIds.last)!;
      expect(plan.polyline.first.x, first.x);
      expect(plan.polyline.first.z, first.z);
      expect(plan.polyline.last.x, last.x);
      expect(plan.polyline.last.z, last.z);
      var length = 0.0;
      for (var i = 1; i < plan.polyline.length; i++) {
        final dx = plan.polyline[i].x - plan.polyline[i - 1].x;
        final dz = plan.polyline[i].z - plan.polyline[i - 1].z;
        length += math.sqrt(dx * dx + dz * dz);
      }
      expect(plan.cost, closeTo(length, 1e-6));
    });
  });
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
