/// R3/W3 评审修复回归（host）：显式零位移换房脱离 5Hz 行走桶、seq 并发原子性、
/// 换房受理即权威生效、占用仅室内居民 + presence 读取失败 fail-safe、高速扫掠
/// 防穿模、运行中 roomMove 按当前门状态复核（不穿后关的门）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/door_control.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

const String _space = 'villa_me';

Future<void> _saveCanonicalLayout(SpaceLayoutStore layouts, String spaceId) async {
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

class _WalkSetup {
  _WalkSetup(this.clock, this.presence, this.layouts, this.doors, this.walk);

  final FakeClock clock;
  final InMemoryPresenceService presence;
  final InMemorySpaceLayoutStore layouts;
  final DoorRegistry doors;
  final WalkAuthorityService walk;

  Future<void> place(double x, double z, {String? cellId}) async {
    final moved = await presence.move(
      residentId: 'me',
      spaceId: _space,
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    expect(moved.isOk, isTrue, reason: moved.failureOrNull?.message);
  }

  Future<void> tickOnce() async {
    clock.advance(WalkBounds.tickInterval);
    await walk.tick();
  }

  Future<PresenceRecord> record() async =>
      (await presence.record('me')).value;
}

Future<_WalkSetup> _createWalkSetup() async {
  final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
  final presence = InMemoryPresenceService(clock: clock);
  final layouts = InMemorySpaceLayoutStore(clock: clock);
  final doors = DoorRegistry(clock: clock);
  await _saveCanonicalLayout(layouts, _space);
  final reg = await presence.registerResident(
    residentId: 'me',
    homeSpaceId: _space,
  );
  expect(reg.isOk, isTrue, reason: reg.failureOrNull?.message);
  final walk = WalkAuthorityService(
    presence: presence,
    layouts: layouts,
    doors: doors,
    clock: clock,
  );
  return _WalkSetup(clock, presence, layouts, doors, walk);
}

/// 位置读取永远失败的 presence 替身：验证关门占用读取失败时 fail-safe。
class _FailingPositionsPresence extends InMemoryPresenceService {
  _FailingPositionsPresence({required super.clock});

  @override
  Future<Result<List<PresenceRecord>>> positions(String spaceId) async =>
      err(FailureCode.unavailable, 'positions unavailable');
}

void main() {
  group('评审修复 1-3：换房节流、seq 原子性与权威响应', () {
    late _WalkSetup s;

    setUp(() async {
      s = await _createWalkSetup();
      await s.doors.set(
        spaceId: _space,
        doorId: 'ldk_corridor',
        open: true,
      );
    });

    test('显式零位移换房不被 5Hz 行走桶拒绝；不占用/不刷新行走桶；响应即目标房间值', () async {
      await s.place(0.5, 0.5, cellId: 'ldk');

      // t0：普通行走受理（刷新行走桶）。
      final firstWalk = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(firstWalk.isOk, isTrue, reason: firstWalk.failureOrNull?.message);

      // 仅 50ms 后：显式零位移换房 ldk→corridor（相邻且门已开）仍受理。
      s.clock.advance(const Duration(milliseconds: 50));
      final transition = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      expect(
        transition.isOk,
        isTrue,
        reason: transition.failureOrNull?.message,
      );
      expect(transition.value.seq, 2);
      // 受理即权威生效：响应/落库已是目标房间 clamp 后的 cellId/x/z。
      final responseRecord = transition.value.record;
      expect(responseRecord.cellId, 'corridor');
      expect(responseRecord.location, VisitLocation.indoor);
      expect(responseRecord.position.x, closeTo(0.5, 1e-9));
      expect(responseRecord.position.z, closeTo(1.0, 1e-9));
      final stored = await s.record();
      expect(stored.cellId, 'corridor');
      expect(stored.position.x, closeTo(0.5, 1e-9));
      expect(stored.position.z, closeTo(1.0, 1e-9));

      // 距上次普通行走仅 100ms：普通行走仍被 5Hz 桶限频（换房不刷新行走桶）。
      s.clock.advance(const Duration(milliseconds: 50));
      final throttled = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 3,
        ),
      );
      expect(throttled.isErr, isTrue);
      expect(throttled.failureOrNull?.code, FailureCode.rateLimited);

      // 距上次普通行走 250ms（>200ms）后普通行走恢复受理。
      s.clock.advance(const Duration(milliseconds: 150));
      final allowed = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 4,
        ),
      );
      expect(allowed.isOk, isTrue, reason: allowed.failureOrNull?.message);
    });

    test('换房不占用行走桶：无行走历史时换房后立即普通行走仍受理', () async {
      await s.place(0.5, 0.5, cellId: 'ldk');
      final transition = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(transition.isOk, isTrue, reason: transition.failureOrNull?.message);
      final walk = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      expect(walk.isOk, isTrue, reason: walk.failureOrNull?.message);
    });

    test('移动中的换房意图被拒（room_change_requires_zero_move），位置/房间不变', () async {
      await s.place(0.5, 0.5, cellId: 'ldk');
      final moving = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(moving.isErr, isTrue);
      expect(moving.failureOrNull?.code, FailureCode.invalidArgument);
      expect(moving.failureOrNull?.message, 'room_change_requires_zero_move');
      final record = await s.record();
      expect(record.cellId, 'ldk');
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.z, closeTo(0.5, 1e-9));
    });

    test('seq 原子性：较新换房先到，并发旧行走只能 409，不会覆盖位置/意图', () async {
      await s.place(0.5, 0.5, cellId: 'ldk');
      // 不 await：新 seq=2 换房与旧 seq=1 行走并发到达（旧者后到）。
      final newer = s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      final older = s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      final results = await Future.wait([newer, older]);
      expect(results[0].isOk, isTrue, reason: results[0].failureOrNull?.message);
      expect(results[1].isErr, isTrue);
      expect(results[1].failureOrNull?.code, FailureCode.conflict);
      // 旧 seq 未建意图：tick 后位置仍在换房后的 corridor 目标点（(0.5,1.0)），
      // 不会被旧 dx=1 推行；cellId 仍是 corridor。
      s.clock.advance(WalkBounds.tickInterval);
      await s.walk.tick();
      final record = await s.record();
      expect(record.cellId, 'corridor');
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.z, closeTo(1.0, 1e-9));
    });

    test('seq 原子性：旧行走先到、新换房后到，最终意图是新换房而非旧行走', () async {
      await s.place(0.5, 0.5, cellId: 'ldk');
      final older = s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      final newer = s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 0,
          dz: 0,
          cellId: 'corridor',
          location: VisitLocation.indoor,
          seq: 2,
        ),
      );
      final results = await Future.wait([older, newer]);
      expect(results[0].isOk, isTrue, reason: results[0].failureOrNull?.message);
      expect(results[1].isOk, isTrue, reason: results[1].failureOrNull?.message);
      s.clock.advance(WalkBounds.tickInterval);
      await s.walk.tick();
      final record = await s.record();
      expect(record.cellId, 'corridor');
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.z, closeTo(1.0, 1e-9));
    });
  });

  group('评审修复 6：高速扫掠防穿模', () {
    test('3.5m/s 单 tick 0.875m 不能跨过 0.8m 宽的家具外扩盒（IslVase）', () async {
      final s = await _createWalkSetup();
      // IslVase 外扩盒 x∈[-9.309,-8.491], z∈[-1.409,-0.591]；站在左缘外 1mm，
      // 一步 0.875m 的终点落在右缘外 → 仅查端点会穿模。
      await s.place(-9.31, -1.0, cellId: 'ldk');
      final accepted = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          speed: WalkBounds.maxSpeed,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      await s.tickOnce();
      final record = await s.record();
      expect(record.position.x, closeTo(-9.31, 1e-9));
      expect(record.position.z, closeTo(-1.0, 1e-9));
      expect(record.cellId, 'ldk');
    });

    test('空旷处 3.5m/s 仍正常走满 0.875m（扫掠不误伤合法位移）', () async {
      final s = await _createWalkSetup();
      // ldk 空旷处 (0,-7.5)：附近家具外扩盒均不覆盖该段。
      await s.place(0, -7.5, cellId: 'ldk');
      final accepted = await s.walk.submit(
        residentId: 'me',
        spaceId: _space,
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          speed: WalkBounds.maxSpeed,
          cellId: 'ldk',
          location: VisitLocation.indoor,
          seq: 1,
        ),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      await s.tickOnce();
      final record = await s.record();
      expect(record.position.x, closeTo(0.875, 1e-9));
      expect(record.position.z, closeTo(-7.5, 1e-9));
    });
  });

  group('评审修复 5：占用仅室内居民 + 读取失败 fail-safe', () {
    test('yard/非相邻房间记录不算占用；室内相连房间记录才延迟关门', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final presence = InMemoryPresenceService(clock: clock);
      final doors = DoorRegistry(clock: clock);
      final control = DoorControlService(doors: doors, presence: presence);
      final reg = await presence.registerResident(
        residentId: 'owner_b',
        homeSpaceId: 'owner_b',
      );
      expect(reg.isOk, isTrue);

      Future<void> place({
        required VisitLocation location,
        String? cellId,
        double z = 1.0,
      }) async {
        final moved = await presence.move(
          residentId: 'owner_b',
          spaceId: 'owner_b',
          position: Position(0.5, 0, z),
          motion: PresenceMotion.idle,
          location: location,
          cellId: cellId,
        );
        expect(moved.isOk, isTrue, reason: moved.failureOrNull?.message);
      }

      Future<DoorControlResult> set({required bool open, String? actor}) =>
          control.set(
            spaceId: 'owner_b',
            doorId: 'ldk_corridor',
            open: open,
            actorId: actor ?? 'owner_b',
          );

      // 开门 rev1。
      var r = await set(open: true);
      expect(r.state.status, DoorStatus.open);
      expect(r.state.revision, 1);

      // yard 记录在几何带内：不算门洞占用 → 立即关。
      await place(location: VisitLocation.yard);
      r = await set(open: false);
      expect(r.deferred, isFalse);
      expect(r.state.status, DoorStatus.closed);
      expect(r.state.revision, 2);

      // 室内但 cellId 属于未与本门相连的房间（master）：不算占用 → 立即关。
      r = await set(open: true);
      expect(r.state.revision, 3);
      await place(location: VisitLocation.indoor, cellId: 'master');
      r = await set(open: false);
      expect(r.deferred, isFalse);
      expect(r.state.status, DoorStatus.closed);
      expect(r.state.revision, 4);

      // 室内且 cellId=ldk（与本门相连）：占用 → 延迟关门 pendingClose。
      r = await set(open: true);
      expect(r.state.revision, 5);
      await place(location: VisitLocation.indoor, cellId: 'ldk');
      r = await set(open: false);
      expect(r.deferred, isTrue);
      expect(r.occupiedBy, ['owner_b']);
      expect(r.state.status, DoorStatus.open);
      expect(r.state.pendingClose, isTrue);
      expect(r.state.revision, 6);
      expect(await control.settlePending(), isEmpty);

      // 离开占用区（z=0 距门线 1m > 0.75m）后自动关闭，actor 保留。
      await place(location: VisitLocation.indoor, cellId: 'ldk', z: 0);
      final settled = await control.settlePending();
      expect(settled, hasLength(1));
      expect(settled.single.doorId, 'ldk_corridor');
      expect(settled.single.state.status, DoorStatus.closed);
      expect(settled.single.state.revision, 7);
      expect(settled.single.requestedBy, 'owner_b');
    });

    test('presence.positions 读取失败：关门 fail-safe 保持 open+pendingClose，settle 不关', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final presence = _FailingPositionsPresence(clock: clock);
      final doors = DoorRegistry(clock: clock);
      final control = DoorControlService(doors: doors, presence: presence);

      final opened = await control.set(
        spaceId: 'owner_b',
        doorId: 'ldk_corridor',
        open: true,
        actorId: 'owner_b',
      );
      expect(opened.state.status, DoorStatus.open);
      expect(opened.state.revision, 1);

      final close = await control.set(
        spaceId: 'owner_b',
        doorId: 'ldk_corridor',
        open: false,
        actorId: 'owner_b',
      );
      expect(close.deferred, isTrue);
      expect(close.occupancyUnknown, isTrue);
      expect(close.state.status, DoorStatus.open);
      expect(close.state.pendingClose, isTrue);
      expect(close.state.revision, 2);

      // 下一 tick 仍读不到占用 → 保持 open + pendingClose，不自动关门。
      expect(await control.settlePending(), isEmpty);
      final stored = doors.read(spaceId: 'owner_b', doorId: 'ldk_corridor');
      expect(stored.status, DoorStatus.open);
      expect(stored.pendingClose, isTrue);
      expect(stored.revision, 2);
    });
  });

  group('评审修复 7：运行中 roomMove 按当前门状态复核', () {
    test('门在行程开始后被关：停在关着的门前不穿越；重新开门后恢复并到达', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
      final presence = InMemoryPresenceService(clock: clock);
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
      await _saveCanonicalLayout(layouts, 'owner');
      final reg = await presence.registerResident(
        residentId: 'ai',
        homeSpaceId: 'owner',
      );
      expect(reg.isOk, isTrue);

      Future<void> ticks(int count) async {
        for (var i = 0; i < count; i++) {
          clock.advance(const Duration(milliseconds: 250));
          await journeys.tick();
        }
      }

      await doors.set(spaceId: 'owner', doorId: 'master', open: true);
      final started = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping', // → master（经 gallery 的铰链门 master）
      );
      expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
      expect(started.value, isNotNull);

      // 5 tick 后人在 gallery、尚未到 master 门；此时把 master 门关上。
      await ticks(5);
      final beforeClose = (await presence.record('ai')).value;
      expect(beforeClose.cellId, 'gallery');
      expect(beforeClose.position.z, lessThan(1.5));
      await doors.set(spaceId: 'owner', doorId: 'master', open: false);

      // 继续 12 tick：停在 gallery 侧（不穿越关闭的 master 门）；无替代路径 →
      // 本次 roomMove 停止（denied）并记 door_closed 审计，绝不 completed/穿门。
      await ticks(12);
      final held = (await presence.record('ai')).value;
      expect(held.cellId, 'gallery');
      expect(held.position.z, lessThan(1.5));
      expect(held.position.z, lessThan(1.0));
      expect(journeys.hasActive('ai'), isFalse);
      expect(journeys.current('ai')!.status, JourneyStatus.denied);
      final audit = await presence.events(hostOwnerId: 'owner');
      expect(
        audit.where(
          (e) =>
              e.action == PresenceEventAction.walkDenied &&
              e.details['reason'] == 'door_closed',
        ),
        isNotEmpty,
      );

      // 重新开门后再次发起 roomMove：门感知 A* 从当前位置（gallery）成行到达。
      await doors.set(spaceId: 'owner', doorId: 'master', open: true);
      final resumed = await journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(resumed.isOk, isTrue, reason: resumed.failureOrNull?.message);
      expect(resumed.value, isNotNull);
      await ticks(20);
      expect(journeys.current('ai')!.status, JourneyStatus.completed);
      expect((await presence.record('ai')).value.cellId, 'master');
    });
  });
}
