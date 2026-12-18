/// R3/W3 室内行走权威：墙/家具/关闭门碰撞、开启门洞通行、换房校验、
/// seq 单调/过期拒绝、门感知 A*（closed hinged 阻断；open/arch 放行）、
/// 以及 `/world/actions` 的 room/enter 门洞与权限校验。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/door_occupancy.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/indoor_graph.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

Future<void> _saveCanonicalLayout(
  SpaceLayoutStore layouts,
  String spaceId,
) async {
  final manifest = InteriorManifest.canonical;
  final saved = await layouts.save(
    spaceId: spaceId,
    expectedVersion: 0,
    style: RoomStyle.modern,
    rooms: [
      for (final id in manifest.roomIds)
        RoomLayout(roomId: id, name: id, furniture: const []),
    ],
    format: SpaceLayoutFormat.manifest,
    manifestVersion: manifest.version,
    manifestSha256: manifest.sha256Hex,
  );
  expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
}

class _WalkHarness {
  _WalkHarness(this.clock, this.policy, this.presence, this.layouts, this.doors);

  final FakeClock clock;
  final FakeVisitAccessPolicy policy;
  final InMemoryPresenceService presence;
  final InMemorySpaceLayoutStore layouts;
  final DoorRegistry doors;

  WalkAuthorityService walk({bool withDoors = true}) => WalkAuthorityService(
    presence: presence,
    layouts: layouts,
    doors: withDoors ? doors : null,
    clock: clock,
  );

  WorldJourneyService journeys({bool withDoors = true}) => WorldJourneyService(
    presence: presence,
    clock: clock,
    layouts: layouts,
    doors: withDoors ? doors : null,
  );

  static Future<_WalkHarness> create() async {
    final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
    final policy = FakeVisitAccessPolicy();
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    final doors = DoorRegistry(clock: clock);
    return _WalkHarness(clock, policy, presence, layouts, doors);
  }
}

Future<void> _tickWalk(
  FakeClock clock,
  WalkAuthorityService walk,
  int count,
) async {
  for (var i = 0; i < count; i++) {
    clock.advance(WalkBounds.tickInterval);
    await walk.tick();
  }
}

void main() {
  group('R3/W3 室内行走碰撞与门洞穿越', () {
    late _WalkHarness h;
    late WalkAuthorityService walk;
    const manifestSpace = 'villa_me';

    setUp(() async {
      h = await _WalkHarness.create();
      walk = h.walk();
      await _saveCanonicalLayout(h.layouts, manifestSpace);
      final r = await h.presence.registerResident(
        residentId: 'me',
        homeSpaceId: manifestSpace,
      );
      expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
    });

    Future<void> place(double x, double z, {String? cellId}) async {
      final moved = await h.presence.move(
        residentId: 'me',
        spaceId: manifestSpace,
        position: Position(x, 0, z),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
        cellId: cellId ?? 'ldk',
      );
      expect(moved.isOk, isTrue, reason: moved.failureOrNull?.message);
    }

    test('关闭铰链门挡住自由室内行走；开门后经门洞进入相邻房间并更新 cellId', () async {
      // 放在 ldk 内 (0.5,0.5)、无 cellId → 自由室内模式（并集边界 + 墙/门碰撞）。
      final placed = await h.presence.move(
        residentId: 'me',
        spaceId: manifestSpace,
        position: const Position(0.5, 0, 0.5),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
      );
      expect(placed.isOk, isTrue);
      expect((await h.presence.record('me')).value.cellId, isNull);

      final accepted = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 1,
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      expect(accepted.value.seq, 1);

      // tick1: z 0.5 → 1.0（仍在 ldk 边界）；tick2: 试图跨 z=1 进 corridor，
      // ldk_corridor 门关闭 → 被墙/门挡住，停在 z=1.0。
      await _tickWalk(h.clock, walk, 2);
      var record = (await h.presence.record('me')).value;
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.z, closeTo(1.0, 1e-9));
      expect(record.cellId, 'ldk');

      // 打开 ldk_corridor 门后重新提交意图，可穿过门洞进 corridor。
      h.clock.advance(WalkBounds.minIntentInterval);
      final openDoor = await h.doors.set(
        spaceId: manifestSpace,
        doorId: 'ldk_corridor',
        open: true,
      );
      expect(openDoor.changed, isTrue);
      final again = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 1,
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      expect(again.isOk, isTrue, reason: again.failureOrNull?.message);
      expect(again.value.seq, 2);
      await _tickWalk(h.clock, walk, 2);
      record = (await h.presence.record('me')).value;
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.z, closeTo(2.0, 1e-9));
      expect(record.cellId, 'corridor');
      expect(record.location, VisitLocation.indoor);
    });

    test('无门洞的墙（ldk/corridor 边界 x=-9）即使所有门都开也挡住', () async {
      await h.doors.set(
        spaceId: manifestSpace,
        doorId: 'ldk_corridor',
        open: true,
      );
      final placed = await h.presence.move(
        residentId: 'me',
        spaceId: manifestSpace,
        position: const Position(-9.0, 0, 0.5),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
      );
      expect(placed.isOk, isTrue);
      final accepted = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 1,
          location: VisitLocation.indoor,
        ),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      await _tickWalk(h.clock, walk, 2);
      final record = (await h.presence.record('me')).value;
      expect(record.position.x, closeTo(-9.0, 1e-9));
      expect(record.position.z, closeTo(1.0, 1e-9));
      expect(record.cellId, 'ldk');
    });

    test('带 cellId 的室内行走被家具 AABB（外扩玩家半径）挡住，不穿家具', () async {
      // 在 ldk 沿 z=-1.0 向 +x 走：TVConsole 展开盒 x∈[1.66,2.78], z∈[-3.52,-0.48]。
      await place(1.0, -1.0, cellId: 'ldk');
      final accepted = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      await _tickWalk(h.clock, walk, 2);
      final record = (await h.presence.record('me')).value;
      // tick1 到 x=1.5；tick2 目标 x=2.0 撞 TVConsole → 原地，不穿家具。
      expect(record.position.x, closeTo(1.5, 1e-9));
      expect(record.position.x, lessThan(1.96 - DoorOccupancyGeometry.playerRadius));
      expect(record.position.z, closeTo(-1.0, 1e-9));
      expect(record.cellId, 'ldk');
    });

    test('换房校验：关闭铰链门 forbidden+walk.denied；非相邻/未知房间拒绝；开门后放行', () async {
      await place(0, 0, cellId: 'ldk');

      final closed = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(closed.isErr, isTrue);
      expect(closed.failureOrNull?.code, FailureCode.forbidden);
      expect(closed.failureOrNull?.message, 'door_closed');
      final denied = (await h.presence.events())
          .where((e) => e.action == PresenceEventAction.walkDenied)
          .toList();
      expect(denied, isNotEmpty);
      expect(denied.last.details['reason'], 'door_closed');
      expect((await h.presence.record('me')).value.cellId, 'ldk');

      final nonAdjacent = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'master',
          location: VisitLocation.indoor,
        ),
      );
      expect(nonAdjacent.isErr, isTrue);
      expect(nonAdjacent.failureOrNull?.code, FailureCode.invalidArgument);
      expect(nonAdjacent.failureOrNull?.message, 'room_not_adjacent');

      final missing = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'attic',
          location: VisitLocation.indoor,
        ),
      );
      expect(missing.isErr, isTrue);
      expect(missing.failureOrNull?.code, FailureCode.notFound);

      // 开门后同一换房请求通过；tick 落到目标房间并更新 cellId。
      await h.doors.set(
        spaceId: manifestSpace,
        doorId: 'ldk_corridor',
        open: true,
      );
      h.clock.advance(WalkBounds.minIntentInterval);
      final allowed = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      expect(allowed.isOk, isTrue, reason: allowed.failureOrNull?.message);
      await _tickWalk(h.clock, walk, 1);
      final record = (await h.presence.record('me')).value;
      expect(record.cellId, 'corridor');
      expect(record.location, VisitLocation.indoor);
    });

    test('arch 常开：全部门关闭时 foyer→gallery 换房仍放行', () async {
      // 站在 foyer/gallery 交界的拱洞安全位置：零位移换房在受理时即权威生效，
      // 响应里的 cellId/x/z 已是目标房间值（z=-4.0 为 gallery 边界）。
      await h.presence.move(
        residentId: 'me',
        spaceId: manifestSpace,
        position: const Position(10.5, 0, -4.0),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
        cellId: 'foyer',
      );
      final allowed = await walk.submit(
        residentId: 'me',
        spaceId: manifestSpace,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'gallery',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(allowed.isOk, isTrue, reason: allowed.failureOrNull?.message);
      final responseRecord = allowed.value.record;
      expect(responseRecord.cellId, 'gallery');
      expect(responseRecord.position.z, closeTo(-4.0, 1e-9));
      expect(responseRecord.location, VisitLocation.indoor);
      await _tickWalk(h.clock, walk, 1);
      final record = (await h.presence.record('me')).value;
      expect(record.cellId, 'gallery');
      expect(record.position.z, closeTo(-4.0, 1e-9));
      expect(record.position.x, closeTo(10.5, 1e-9));
    });
  });

  group('R3/W3 行走 seq 单调与过期拒绝', () {
    test('同类居民 seq 单调非减；过期 seq 返回 conflict 且不移动/不建意图', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final presence = InMemoryPresenceService(clock: clock);
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      final walk = WalkAuthorityService(
        presence: presence,
        layouts: layouts,
        clock: clock,
      );
      final reg = await presence.registerResident(
        residentId: 'me',
        homeSpaceId: 'villa_me',
      );
      expect(reg.isOk, isTrue);

      final first = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0, seq: 5),
      );
      expect(first.isOk, isTrue);
      expect(first.value.seq, 5);

      clock.advance(const Duration(milliseconds: 250));
      final stale = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 3),
      );
      expect(stale.isErr, isTrue);
      expect(stale.failureOrNull?.code, FailureCode.conflict);
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      // 过期意图未生效：位置不动（旧意图 dx=0）；也不写 walk.denied 审计。
      expect((await presence.record('me')).value.position.x, 0);
      expect(await presence.events(), isEmpty);

      // 缺省 seq：取宿主序号且不低于上次已受理 seq（单调非减）。
      clock.advance(const Duration(milliseconds: 250));
      final implicit = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0),
      );
      expect(implicit.isOk, isTrue);
      expect(implicit.value.seq, greaterThanOrEqualTo(5));

      // 相同 seq 允许（幂等刷新）；更大的 seq 正常推进。
      clock.advance(const Duration(milliseconds: 250));
      final equal = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0, seq: 5),
      );
      expect(equal.isOk, isTrue);
      expect(equal.value.seq, 5);
      clock.advance(const Duration(milliseconds: 250));
      final next = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0, seq: 6),
      );
      expect(next.isOk, isTrue);
      expect(next.value.seq, 6);
      clock.advance(const Duration(milliseconds: 250));
      final staleAgain = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0, seq: 5),
      );
      expect(staleAgain.isErr, isTrue);
      expect(staleAgain.failureOrNull?.code, FailureCode.conflict);
    });

    test('路由层：换房关闭门 403 + walk.denied；过期 seq 409；直接构造无 doors 保持放行', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final policy = FakeVisitAccessPolicy();
      final presence = InMemoryPresenceService(clock: clock, policy: policy);
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      final module = WorldModule(
        layouts: layouts,
        presence: presence,
        clock: clock,
      );
      final services = HostServices();
      await module.configure(services);
      final walks = services.get<WalkAuthorityService>();
      final doors = services.get<DoorRegistry>();
      final router = Router();
      module.mount(router);
      await _saveCanonicalLayout(layouts, 'owner_b');
      final reg = await presence.registerResident(
        residentId: 'owner_b',
        homeSpaceId: 'owner_b',
      );
      expect(reg.isOk, isTrue);
      const principal = Principal(accountId: 'owner_b', deviceId: 'phone');
      Future<HostResponse> call(String method, String path, Object? body) async {
        final match = router.match(method, path)!;
        return match.handler(
          HostRequest(
            method: method,
            path: path,
            principal: principal,
            body: body,
            pathParams: match.pathParams,
          ),
        );
      }

      String walkPath() =>
          Routes.worldPresenceSelf.replaceFirst('{spaceId}', 'owner_b');

      // 开门 + 换房到 corridor。
      final opened = await call(
        'POST',
        Routes.worldSpaceDoor
            .replaceFirst('{spaceId}', 'owner_b')
            .replaceFirst('{doorId}', 'ldk_corridor'),
        {'open': true},
      );
      expect(opened.status, 200, reason: '${opened.json}');
      final first = await call('POST', walkPath(), {
        'move': {'dx': 0, 'dz': 0},
        'cellId': 'corridor',
        'location': 'indoor',
        'seq': 1,
      });
      expect(first.status, 200, reason: '${first.json}');
      expect((first.json! as Map<String, Object?>)['seq'], 1);
      clock.advance(WalkBounds.tickInterval);
      await walks.tick();
      var record = (await presence.record('owner_b')).value;
      expect(record.cellId, 'corridor');
      expect(record.location, VisitLocation.indoor);

      // corridor → study 的铰链门 'study' 关闭 → 403 + walk.denied。
      clock.advance(const Duration(milliseconds: 250));
      final denied = await call('POST', walkPath(), {
        'move': {'dx': 0, 'dz': 0},
        'cellId': 'study',
        'location': 'indoor',
        'seq': 2,
      });
      expect(denied.status, 403);
      record = (await presence.record('owner_b')).value;
      expect(record.cellId, 'corridor');
      expect(
        (await presence.events())
            .where((e) => e.action == PresenceEventAction.walkDenied)
            .last
            .details['reason'],
        'door_closed',
      );

      // 开门后换房成功。
      await doors.set(spaceId: 'owner_b', doorId: 'study', open: true);
      clock.advance(const Duration(milliseconds: 250));
      final accepted = await call('POST', walkPath(), {
        'move': {'dx': 0, 'dz': 0},
        'cellId': 'study',
        'location': 'indoor',
        'seq': 3,
      });
      expect(accepted.status, 200, reason: '${accepted.json}');
      clock.advance(WalkBounds.tickInterval);
      await walks.tick();
      record = (await presence.record('owner_b')).value;
      expect(record.cellId, 'study');

      // 过期 seq → 409 conflict，不改位置/意图。
      clock.advance(const Duration(milliseconds: 250));
      final stale = await call('POST', walkPath(), {
        'move': {'dx': 1, 'dz': 0},
        'cellId': 'study',
        'location': 'indoor',
        'seq': 2,
      });
      expect(stale.status, 409);

      // 直接构造（未注入 doors）的 WalkAuthorityService 保持 W1 行为：门状态
      // 未知 → 换房放行。
      final bare = WalkAuthorityService(
        presence: presence,
        layouts: layouts,
        clock: clock,
      );
      clock.advance(const Duration(milliseconds: 250));
      final bareMove = await bare.submit(
        residentId: 'owner_b',
        spaceId: 'owner_b',
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 4,
        ),
      );
      expect(bareMove.isOk, isTrue, reason: bareMove.failureOrNull?.message);
    });
  });

  group('R3/W3 门感知 A* 与 roomMove', () {
    test('buildIndoorGraph doorOpen 过滤：关闭铰链门阻断；arch 与开启门放行', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      await _saveCanonicalLayout(layouts, 'owner');
      final layout = (await layouts.get('owner')).value;

      final unfiltered = buildIndoorGraph(spaceId: 'owner', layout: layout).value;
      expect(unfiltered.pathBetween('foyer', 'gallery').isOk, isTrue);
      expect(unfiltered.pathBetween('ldk', 'corridor').isOk, isTrue);

      final allClosed = buildIndoorGraph(
        spaceId: 'owner',
        layout: layout,
        doorOpen: (_) => false,
      ).value;
      // 铰链门关闭：ldk↔corridor、foyer→master、study 均不可达。
      expect(allClosed.pathBetween('ldk', 'corridor').isErr, isTrue);
      expect(allClosed.pathFromEntry('master').isErr, isTrue);
      expect(allClosed.pathFromEntry('study').isErr, isTrue);
      // arch 常开：foyer→gallery→ldk 仍通（无需铰链门）。
      expect(allClosed.pathFromEntry('gallery').isOk, isTrue);
      expect(allClosed.pathBetween('foyer', 'ldk').isOk, isTrue);
      // 关闭门的门侧锚点仍可到达（走到门口但不穿越）：room:corridor → 门侧。
      expect(
        allClosed
            .pathFromEntry('corridor')
            .isErr,
        isTrue,
        reason: 'corridor 只能经关闭的 ldk_corridor 门到达',
      );

      final masterOpen = buildIndoorGraph(
        spaceId: 'owner',
        layout: layout,
        doorOpen: (id) => id == 'master',
      ).value;
      expect(masterOpen.pathFromEntry('master').isOk, isTrue);
      expect(masterOpen.pathBetween('ldk', 'corridor').isErr, isTrue);
      expect(masterOpen.pathFromEntry('study').isErr, isTrue);
    });

    test('WorldModule 装配：roomMove 经关闭铰链门不通；开门后成行；arch 路径不受影响', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final policy = FakeVisitAccessPolicy();
      final presence = InMemoryPresenceService(clock: clock, policy: policy);
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      final module = WorldModule(
        layouts: layouts,
        presence: presence,
        clock: clock,
      );
      final services = HostServices();
      await module.configure(services);
      final journeys = services.get<WorldJourneyService>();
      final doors = services.get<DoorRegistry>();
      expect(journeys.doors, isNotNull, reason: 'WorldModule 必须注入权威门仓库');
      await _saveCanonicalLayout(layouts, 'owner');
      final reg = await presence.registerResident(
        residentId: 'ai',
        homeSpaceId: 'owner',
      );
      expect(reg.isOk, isTrue);

      Future<void> ticks(int n) async {
        for (var i = 0; i < n; i++) {
          clock.advance(const Duration(milliseconds: 250));
          await journeys.tick();
        }
      }

      // 初始在 entry（foyer 入口）。所有铰链门关闭：master 不可达 → Ok(null)。
      final blockedMaster = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping', // → master，需铰链门 master
      );
      expect(blockedMaster.isOk, isTrue);
      expect(blockedMaster.value, isNull);
      expect(journeys.hasActive('ai'), isFalse);
      expect((await presence.record('ai')).value.cellId, isNull);

      // gallery 只经 arch（foyer_gallery）：全部门关闭仍可到达。
      final galleryMove = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'daydreaming', // → gallery
      );
      expect(galleryMove.isOk, isTrue, reason: galleryMove.failureOrNull?.message);
      expect(galleryMove.value, isNotNull);
      await ticks(40);
      expect(journeys.current('ai')!.status, JourneyStatus.completed);
      expect(journeys.current('ai')!.destinationRoomId, 'gallery');
      expect((await presence.record('ai')).value.cellId, 'gallery');

      // 打开 master 门：从 gallery 可进 master。
      await doors.set(spaceId: 'owner', doorId: 'master', open: true);
      final masterMove = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(masterMove.isOk, isTrue, reason: masterMove.failureOrNull?.message);
      expect(masterMove.value, isNotNull);
      await ticks(40);
      expect(journeys.current('ai')!.status, JourneyStatus.completed);
      expect((await presence.record('ai')).value.cellId, 'master');

      // master → study：需经 corridor，ldk_corridor 关 → 不通。
      final studyBlocked = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'reading', // → study
      );
      expect(studyBlocked.isOk, isTrue);
      expect(studyBlocked.value, isNull);
      // 只开 study 门不够（ldk_corridor 仍关）。
      await doors.set(spaceId: 'owner', doorId: 'study', open: true);
      final studyStillBlocked = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'reading',
      );
      expect(studyStillBlocked.value, isNull);
      // 开 ldk_corridor 后可达 study。
      await doors.set(spaceId: 'owner', doorId: 'ldk_corridor', open: true);
      final studyMove = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'reading',
      );
      expect(studyMove.isOk, isTrue, reason: studyMove.failureOrNull?.message);
      expect(studyMove.value, isNotNull);
      // master → study 需经 arch + 多道门（约 57m，4m/s ≈ 57 tick），给足余量。
      await ticks(90);
      expect(journeys.current('ai')!.status, JourneyStatus.completed);
      expect((await presence.record('ai')).value.cellId, 'study');
    });

    test('未注入 doors 的独立 WorldJourneyService 保持 all-open（W1 行为）', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final presence = InMemoryPresenceService(clock: clock);
      final layouts = InMemorySpaceLayoutStore(clock: clock);
      await _saveCanonicalLayout(layouts, 'owner');
      final reg = await presence.registerResident(
        residentId: 'ai',
        homeSpaceId: 'owner',
      );
      expect(reg.isOk, isTrue);
      final journeys = WorldJourneyService(
        presence: presence,
        clock: clock,
        layouts: layouts,
      );
      expect(journeys.doors, isNull);
      final started = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
      expect(started.value, isNotNull);
    });
  });

  group('R3/W3 /world/actions room|enter：indoor 权限 + 门洞可通行路径', () {
    const owner = Principal(accountId: 'owner_b', deviceId: 'phone');
    const guest = Principal(accountId: 'guest', deviceId: 'g1');
    const home = 'owner_b';

    late FakeClock clock;
    late FakeVisitAccessPolicy policy;
    late InMemoryPresenceService presence;
    late InMemorySpaceLayoutStore layouts;
    late WorldModule module;
    late DoorRegistry doors;
    late Router router;

    Future<HostResponse> call(
      String method,
      String path, {
      Principal? principal,
      Object? body,
    }) async {
      final match = router.match(method, path);
      if (match == null) throw StateError('no route $method $path');
      return match.handler(
        HostRequest(
          method: method,
          path: path,
          principal: principal,
          body: body,
          pathParams: match.pathParams,
        ),
      );
    }

    Future<Map<String, Object?>> action(
      Principal principal,
      String kind, {
      String? cellId,
    }) async {
      clock.advance(const Duration(milliseconds: 300));
      final response = await call(
        'POST',
        Routes.worldActions,
        principal: principal,
        body: {
          'commandId': 'c-${clock.now().microsecondsSinceEpoch}',
          'kind': kind,
          'spaceId': home,
          'cellId': ?cellId,
        },
      );
      return {'status': response.status, 'json': response.json};
    }

    setUp(() async {
      clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      policy = FakeVisitAccessPolicy();
      presence = InMemoryPresenceService(clock: clock, policy: policy);
      layouts = InMemorySpaceLayoutStore(clock: clock);
      module = WorldModule(
        layouts: layouts,
        presence: presence,
        clock: clock,
      );
      final services = HostServices();
      await module.configure(services);
      doors = services.get<DoorRegistry>();
      router = Router();
      module.mount(router);
      await _saveCanonicalLayout(layouts, home);
      final reg = await presence.registerResident(
        residentId: home,
        homeSpaceId: home,
      );
      expect(reg.isOk, isTrue);
    });

    test('owner 换房：关闭铰链门 forbidden + walk.denied；开门后可进房并落到目标房间锚点', () async {
      // 放到 gallery 安全锚点、cellId=gallery。
      await presence.move(
        residentId: home,
        spaceId: home,
        position: Position(
          InteriorManifest.canonical.rooms['gallery']!.anchor.x,
          0,
          InteriorManifest.canonical.rooms['gallery']!.anchor.z,
        ),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
        cellId: 'gallery',
      );

      final closed = await action(owner, WorldActionKind.room, cellId: 'master');
      expect(closed['status'], 403, reason: '${closed['json']}');
      expect((await presence.record(home)).value.cellId, 'gallery');
      expect(
        (await presence.events())
            .where((e) => e.action == PresenceEventAction.walkDenied)
            .last
            .details['reason'],
        'door_closed',
      );

      await doors.set(spaceId: home, doorId: 'master', open: true);
      final allowed = await action(owner, WorldActionKind.room, cellId: 'master');
      expect(allowed['status'], 200, reason: '${allowed['json']}');
      final record = (await presence.record(home)).value;
      expect(record.cellId, 'master');
      expect(record.location, VisitLocation.indoor);
      final master = InteriorManifest.canonical.rooms['master']!;
      expect(master.contains(record.position.x, record.position.z), isTrue);

      // 非相邻房间：master → study 无直接门洞。
      final nonAdjacent = await action(
        owner,
        WorldActionKind.room,
        cellId: 'study',
      );
      expect(nonAdjacent['status'], 400, reason: '${nonAdjacent['json']}');
      expect((await presence.record(home)).value.cellId, 'master');
    });

    test('enter/room 需 indoor 拜访：yard 访客被拒；indoor 访客走同一门洞校验', () async {
      policy.befriend('guest', home);
      final guestReg = await presence.registerResident(
        residentId: 'guest',
        homeSpaceId: 'villa_guest',
      );
      expect(guestReg.isOk, isTrue);
      final yard = await presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: home,
        location: VisitLocation.yard,
      );
      expect(yard.isOk, isTrue, reason: yard.failureOrNull?.message);

      final yardEnter = await action(
        guest,
        WorldActionKind.enter,
        cellId: 'ldk',
      );
      expect(yardEnter['status'], 403, reason: '${yardEnter['json']}');
      final yardRoom = await action(
        guest,
        WorldActionKind.room,
        cellId: 'ldk',
      );
      expect(yardRoom['status'], 403, reason: '${yardRoom['json']}');
      // yard 访客未被搬进室内（requestVisit 把小院访客记录放在房主空间、location=yard）。
      final guestRecord = (await presence.record('guest')).value;
      expect(guestRecord.location, VisitLocation.yard);
      expect(guestRecord.cellId, isNull);

      // 结束 yard，改为 indoor 拜访。
      await presence.endVisit(yard.value.visitId);
      final token = (await presence.grantInvitation(
        hostOwnerId: home,
        visitorId: 'guest',
      ))
          .value;
      final indoor = await presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: home,
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      expect(indoor.isOk, isTrue, reason: indoor.failureOrNull?.message);

      // 访客在室内（requestVisit 记录 location=indoor，位置沿用 (0,0,0) 在 ldk）。
      // ldk → corridor 门关闭 → forbidden。
      final blocked = await action(guest, WorldActionKind.room, cellId: 'corridor');
      expect(blocked['status'], 403, reason: '${blocked['json']}');
      // 开门后可换房。
      await doors.set(spaceId: home, doorId: 'ldk_corridor', open: true);
      final moved = await action(guest, WorldActionKind.room, cellId: 'corridor');
      expect(moved['status'], 200, reason: '${moved['json']}');
      final record = (await presence.record('guest')).value;
      expect(record.cellId, 'corridor');
      expect(record.spaceId, home);
      expect(record.location, VisitLocation.indoor);
    });

    test('owner enter 进室内（无 cellId）无需门洞校验；未知房间 notFound', () async {
      final entered = await action(owner, WorldActionKind.enter, cellId: 'ldk');
      expect(entered['status'], 200, reason: '${entered['json']}');
      final record = (await presence.record(home)).value;
      expect(record.location, VisitLocation.indoor);
      expect(record.cellId, 'ldk');

      final unknown = await action(owner, WorldActionKind.room, cellId: 'attic');
      expect(unknown['status'], 404, reason: '${unknown['json']}');
    });
  });
}
