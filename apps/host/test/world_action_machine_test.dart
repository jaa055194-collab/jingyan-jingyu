/// R3/W4 宿主动作状态机纯核心测试：预约→寻路→门前等待→对齐→动作→释放，
/// 锁门/被占/改日程有限重算、晚入相位与出发前/途中/到位后三次事实一致。
library;

import 'package:jingyu_host/src/world/action_machine.dart';
import 'package:jingyu_host/src/world/door_occupancy.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 19, 10);
DateTime _at(Duration offset) => _t0.add(offset);
const Duration _step = Duration(milliseconds: 250);

SpaceLayout _manifestLayout() {
  final manifest = InteriorManifest.canonical;
  return SpaceLayout(
    spaceId: 'owner',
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

WorldActionRequest _request({
  String actionId = 'act-1',
  String residentId = 'ai',
  String activity = 'cooking',
  String? fromRoomId = 'study',
  String? preferredRoomId,
  required DateTime windowStart,
  required DateTime windowEnd,
}) => WorldActionRequest(
  actionId: actionId,
  residentId: residentId,
  ownerId: 'owner',
  homeSpaceId: 'owner',
  activity: activity,
  windowStart: windowStart,
  windowEnd: windowEnd,
  fromRoomId: fromRoomId,
  preferredRoomId: preferredRoomId,
);

final class _Fixture {
  _Fixture({
    Map<String, DoorStatus>? doors,
    int maxReplans = 2,
    Duration maxDoorWait = const Duration(seconds: 30),
  }) : doors = doors ?? <String, DoorStatus>{},
       occupancy = ActivityOccupancy() {
    machine = WorldActionMachine(
      spaceId: 'owner',
      layout: _manifestLayout(),
      doorStatus: (doorId) => this.doors[doorId] ?? DoorStatus.open,
      occupancy: occupancy,
      maxReplans: maxReplans,
      maxDoorWait: maxDoorWait,
      defaultDuration: const Duration(minutes: 20),
    );
  }

  final Map<String, DoorStatus> doors;
  final ActivityOccupancy occupancy;
  late final WorldActionMachine machine;

  List<String> eventKinds(String residentId) => (
    machine.snapshotFor(residentId)?.events ?? const <WorldActionEvent>[]
  ).map((event) => event.kind).toList();
}

void main() {
  group('R3/W4 完整状态机链路', () {
    test('关闭的房门：预约→寻路→门前等待→开门续算→对齐→动作→释放', () {
      final fixture = _Fixture(doors: {'study': DoorStatus.closed});
      final windowEnd = _at(const Duration(seconds: 90));
      final submitted = fixture.machine.submit(
        _request(
          activity: 'cooking',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: _t0,
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      var snap = submitted.value;
      expect(snap.state, WorldActionState.moving);
      expect(snap.targetRoomId, 'ldk');
      expect(snap.targetSpotId, 'spot:cooking:ldk');
      expect(snap.waitDoorId, 'study');
      expect(snap.reservationHeld, isTrue);
      expect(fixture.occupancy.holderOf('spot:cooking:ldk'), 'ai');
      expect(fixture.eventKinds('ai'), containsAllInOrder(<String>[
        WorldActionEventKind.reserved,
        WorldActionEventKind.pathfinding,
      ]));

      var now = _t0;
      for (var i = 0; i < 12; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
        if (fixture.machine.snapshotFor('ai')!.state ==
            WorldActionState.waitingAtDoor) {
          break;
        }
      }
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.waitingAtDoor);
      expect(snap.currentNodeId, 'door:study:study');
      expect(snap.currentRoomId, 'study');
      expect(snap.waitDoorId, 'study');
      expect(snap.motion, PresenceMotion.idle);
      final doorSide = InteriorManifest.canonical.doors['study']!.sides['study']!;
      // GPT 复查：等待必须停在门洞占用区外（不是 0.6m 门侧穿越锚点）。
      expect(
        DoorOccupancyGeometry.thresholdFor('study')!.contains(snap.x, snap.z),
        isFalse,
      );
      expect(snap.z, greaterThan(doorSide.z));
      expect(snap.x, closeTo(doorSide.x, 1e-9));
      expect(fixture.eventKinds('ai'), contains(WorldActionEventKind.waitAtDoor));

      // 门仍关：保持原地等待，不穿门。
      now = now.add(_step);
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.waitingAtDoor);
      expect(snap.currentNodeId, 'door:study:study');

      // 开门后从等待节点续算，不重置到行程起点。
      fixture.doors['study'] = DoorStatus.open;
      now = now.add(_step);
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.moving);
      expect(snap.waitDoorId, isNull);
      expect(snap.currentNodeId, 'door:study:study');
      expect(snap.replanCount, 0);
      expect(fixture.eventKinds('ai'), contains(WorldActionEventKind.resumed));

      var sawCorridorMoving = false;
      for (var i = 0; i < 120 && snap.state != WorldActionState.acting; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
        snap = fixture.machine.snapshotFor('ai')!;
        if (snap.state == WorldActionState.moving &&
            snap.currentRoomId == 'corridor') {
          sawCorridorMoving = true;
        }
      }
      expect(sawCorridorMoving, isTrue);
      expect(snap.state, WorldActionState.acting);
      expect(snap.currentRoomId, 'ldk');
      expect(snap.currentNodeId, 'room:ldk');
      expect(snap.targetRoomId, 'ldk');
      expect(snap.reservationHeld, isTrue);
      expect(snap.actionEndsAt, windowEnd);
      expect(snap.motion, PresenceMotion.idle);
      expect(fixture.eventKinds('ai'), containsAllInOrder(<String>[
        WorldActionEventKind.aligned,
        WorldActionEventKind.actionStarted,
      ]));

      while (now.isBefore(windowEnd)) {
        now = now.add(_step);
        fixture.machine.tick(now);
      }
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.completed);
      expect(snap.replanCount, 0);
      expect(snap.releasedAt, isNotNull);
      expect(snap.reservationHeld, isFalse);
      expect(fixture.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(fixture.eventKinds('ai'), containsAllInOrder(<String>[
        WorldActionEventKind.reserved,
        WorldActionEventKind.pathfinding,
        WorldActionEventKind.waitAtDoor,
        WorldActionEventKind.resumed,
        WorldActionEventKind.aligned,
        WorldActionEventKind.actionStarted,
        WorldActionEventKind.releasing,
        WorldActionEventKind.completed,
      ]));
      final fact = fixture.machine.factFor('ai');
      expect(fact.state, WorldActionState.completed.wire);
      expect(fact.currentRoomId, 'ldk');
      expect(fact.currentActivity, 'cooking');
      expect(fact.arrived, isTrue);
    });

    test('同一请求幂等重提不抖动、不新建动作', () {
      final fixture = _Fixture();
      final request = _request(
        windowStart: _t0,
        windowEnd: _at(const Duration(minutes: 30)),
      );
      final first = fixture.machine.submit(request, now: _t0).value;
      final again = fixture.machine.submit(request, now: _t0).value;
      expect(again.actionId, first.actionId);
      expect(again.replanCount, 0);
      expect(again.events.length, first.events.length);
      expect(fixture.occupancy.holderOf('spot:cooking:ldk'), 'ai');
    });
  });

  group('R3/W4 锁门与占用有限重算', () {
    test('锁门：主房间不可等待时重选映射回退房间；无回退则稳定失败并释放', () {
      final fallback = _Fixture(doors: {'study': DoorStatus.locked});
      final reading = fallback.machine.submit(
        _request(
          actionId: 'read-1',
          activity: 'reading',
          fromRoomId: 'corridor',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(reading.isOk, isTrue, reason: reading.failureOrNull?.message);
      var snap = reading.value;
      expect(snap.targetRoomId, 'ldk');
      expect(snap.targetSpotId, 'spot:reading:ldk');
      expect(snap.replanCount, 1);
      expect(snap.reservationHeld, isTrue);
      expect(fallback.occupancy.holderOf('spot:reading:ldk'), 'ai');
      expect(fallback.occupancy.isAvailable('spot:reading:study'), isTrue);
      final skipped = snap.events.firstWhere(
        (event) => event.kind == WorldActionEventKind.candidateSkipped,
      );
      expect(skipped.detail['reason'], 'door_locked');
      expect(skipped.detail['roomId'], 'study');
      expect(skipped.detail['doorId'], 'study');

      final locked = _Fixture(doors: {'ldk_corridor': DoorStatus.locked});
      final cooking = locked.machine.submit(
        _request(
          actionId: 'cook-1',
          activity: 'cooking',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(cooking.isOk, isTrue, reason: cooking.failureOrNull?.message);
      snap = cooking.value;
      expect(snap.state, WorldActionState.failed);
      expect(snap.reasonCode, 'door_locked');
      expect(snap.blockedDoorId, 'ldk_corridor');
      expect(snap.reservationHeld, isFalse);
      expect(snap.currentRoomId, 'study');
      expect(snap.currentNodeId, 'room:study');
      expect(locked.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(locked.eventKinds('ai'), contains(WorldActionEventKind.failed));
      final fact = locked.machine.factFor('ai');
      expect(fact.arrived, isFalse);
      expect(fact.currentActivity, isNull);
      expect(fact.currentRoomId, 'study');
      expect(fact.plannedActivity, 'cooking');
    });

    test('被占：主点被占时同活动改去回退房间；全部被占则不移动并失败', () {
      final fallback = _Fixture();
      expect(
        fallback.occupancy.tryReserve('spot:reading:study', 'other', 'pre-1'),
        isTrue,
      );
      final reading = fallback.machine.submit(
        _request(
          actionId: 'read-1',
          activity: 'reading',
          fromRoomId: 'foyer',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(reading.isOk, isTrue, reason: reading.failureOrNull?.message);
      var snap = reading.value;
      expect(snap.targetRoomId, 'ldk');
      expect(snap.targetSpotId, 'spot:reading:ldk');
      expect(snap.replanCount, 1);
      expect(snap.reservationHeld, isTrue);
      expect(fallback.occupancy.holderOf('spot:reading:study'), 'other');
      expect(fallback.occupancy.holderOf('spot:reading:ldk'), 'ai');
      final skipped = snap.events.firstWhere(
        (event) => event.kind == WorldActionEventKind.candidateSkipped,
      );
      expect(skipped.detail['reason'], 'target_occupied');
      expect(skipped.detail['roomId'], 'study');

      final full = _Fixture();
      expect(full.occupancy.tryReserve('spot:reading:study', 'other', 'p1'), isTrue);
      expect(full.occupancy.tryReserve('spot:reading:ldk', 'other', 'p2'), isTrue);
      final rejected = full.machine.submit(
        _request(
          actionId: 'read-2',
          activity: 'reading',
          fromRoomId: 'foyer',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(rejected.isOk, isTrue, reason: rejected.failureOrNull?.message);
      snap = rejected.value;
      expect(snap.state, WorldActionState.failed);
      expect(snap.reasonCode, 'target_occupied');
      expect(snap.replanCount, 2);
      expect(snap.reservationHeld, isFalse);
      expect(snap.currentRoomId, 'foyer');
      expect(snap.currentNodeId, 'room:foyer');
      expect(full.occupancy.holderOf('spot:reading:study'), 'other');
      expect(full.occupancy.holderOf('spot:reading:ldk'), 'other');
      final fact = full.machine.factFor('ai');
      expect(fact.currentRoomId, 'foyer');
      expect(fact.currentActivity, isNull);
      expect(fact.arrived, isFalse);
      expect(
        snap.events
            .where((e) => e.kind == WorldActionEventKind.candidateSkipped)
            .map((e) => e.detail['reason']),
        everyElement('target_occupied'),
      );
    });
  });

  group('R3/W4 途中改日程有限重算', () {
    test('从已确认节点重算；旧预约释放；超过上限失败而不来回抖动', () {
      final fixture = _Fixture(maxReplans: 2);
      final windowEnd = _at(const Duration(hours: 1));
      final a1 = fixture.machine.submit(
        _request(
          actionId: 'a1',
          activity: 'cooking',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: _t0,
      );
      expect(a1.isOk, isTrue, reason: a1.failureOrNull?.message);
      expect(a1.value.state, WorldActionState.moving);
      var now = _t0;
      for (var i = 0; i < 5; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
      }
      var snap = fixture.machine.snapshotFor('ai')!;
      // 5m 处已穿过 study 门、尚未到 corridor 安全锚点：最后确认节点为 corridor 侧门锚点。
      expect(snap.currentNodeId, 'door:study:corridor');
      expect(snap.currentRoomId, 'corridor');
      expect(snap.activity, 'cooking');

      final a2 = fixture.machine.submit(
        _request(
          actionId: 'a2',
          activity: 'reading',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: now,
      );
      expect(a2.isOk, isTrue, reason: a2.failureOrNull?.message);
      snap = a2.value;
      expect(snap.actionId, 'a2');
      expect(snap.activity, 'reading');
      expect(snap.targetRoomId, 'study');
      expect(snap.currentNodeId, 'door:study:corridor');
      expect(snap.currentRoomId, 'corridor');
      expect(snap.state, WorldActionState.moving);
      expect(snap.replanCount, 1);
      expect(snap.reservationHeld, isTrue);
      expect(fixture.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(fixture.occupancy.holderOf('spot:reading:study'), 'ai');
      final replanned = snap.events.firstWhere(
        (event) => event.kind == WorldActionEventKind.replanned,
      );
      expect(replanned.detail['fromNodeId'], 'door:study:corridor');
      expect(replanned.detail['reason'], 'schedule_changed');
      final history = fixture.machine.historyFor('ai');
      final old = history.firstWhere((entry) => entry.actionId == 'a1');
      expect(old.state, WorldActionState.replaced);
      expect(old.reasonCode, 'schedule_changed');
      expect(old.reservationHeld, isFalse);

      final a3 = fixture.machine.submit(
        _request(
          actionId: 'a3',
          activity: 'cooking',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: now,
      );
      expect(a3.isOk, isTrue, reason: a3.failureOrNull?.message);
      snap = a3.value;
      expect(snap.actionId, 'a3');
      expect(snap.targetRoomId, 'ldk');
      expect(snap.replanCount, 2);
      expect(snap.currentNodeId, 'door:study:corridor');
      expect(snap.state, WorldActionState.moving);
      expect(fixture.occupancy.holderOf('spot:cooking:ldk'), 'ai');
      expect(fixture.occupancy.isAvailable('spot:reading:study'), isTrue);

      // 第三次改日程超过 maxReplans=2：旧动作被替换并释放，新请求稳定失败。
      final a4 = fixture.machine.submit(
        _request(
          actionId: 'a4',
          activity: 'writing',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: now,
      );
      expect(a4.isOk, isTrue, reason: a4.failureOrNull?.message);
      snap = a4.value;
      expect(snap.actionId, 'a4');
      expect(snap.state, WorldActionState.failed);
      expect(snap.reasonCode, 'replan_limit');
      expect(snap.replanCount, 3);
      expect(snap.reservationHeld, isFalse);
      expect(snap.currentNodeId, 'door:study:corridor');
      expect(fixture.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(fixture.occupancy.isAvailable('spot:reading:study'), isTrue);
      final a3History = fixture.machine.historyFor('ai').firstWhere(
        (entry) => entry.actionId == 'a3',
      );
      expect(a3History.state, WorldActionState.replaced);
      expect(a3History.reservationHeld, isFalse);
      final fact = fixture.machine.factFor('ai');
      expect(fact.state, WorldActionState.failed.wire);
      expect(fact.currentRoomId, 'corridor');
      expect(fact.currentActivity, isNull);
    });
  });

  group('R3/W4 晚入相位', () {
    test('已过开始但未结束：只执行窗口剩余部分，到原结束时刻完成', () {
      final fixture = _Fixture();
      final windowStart = _at(Duration.zero);
      final windowEnd = _at(const Duration(minutes: 45));
      final lateNow = _at(const Duration(minutes: 40));
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'late-1',
          activity: 'reading',
          fromRoomId: 'study',
          windowStart: windowStart,
          windowEnd: windowEnd,
        ),
        now: lateNow,
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      var snap = submitted.value;
      expect(snap.state, WorldActionState.aligning);
      expect(snap.targetRoomId, 'study');
      expect(snap.currentRoomId, 'study');
      expect(snap.replanCount, 0);
      expect(snap.reservationHeld, isTrue);

      var now = lateNow.add(_step);
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.acting);
      expect(snap.actionEndsAt, windowEnd);
      expect(
        snap.actionEndsAt,
        isNot(lateNow.add(const Duration(minutes: 20))),
        reason: '晚入不得从头跑完整默认动作时长',
      );
      final fact = fixture.machine.factFor('ai');
      expect(fact.phase, 'acting');
      expect(fact.currentActivity, 'reading');
      expect(fact.currentRoomId, 'study');
      expect(fact.evidence['activity'], 'fact');

      now = _at(const Duration(minutes: 44, seconds: 50));
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.acting);

      now = windowEnd;
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.completed);
      expect(snap.completedAt, windowEnd);
      expect(snap.releasedAt, windowEnd);
      expect(snap.reservationHeld, isFalse);
      expect(fixture.occupancy.isAvailable('spot:reading:study'), isTrue);
    });

    test('开始前已过窗口结束：不预约、不移动、不开始动作，标记 window_elapsed', () {
      final fixture = _Fixture();
      final windowStart = _at(const Duration(minutes: 15));
      final windowEnd = _at(const Duration(minutes: 30));
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'late-2',
          activity: 'reading',
          fromRoomId: 'study',
          windowStart: windowStart,
          windowEnd: windowEnd,
        ),
        now: _at(const Duration(minutes: 40)),
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      final snap = submitted.value;
      expect(snap.state, WorldActionState.cancelled);
      expect(snap.reasonCode, 'window_elapsed');
      expect(snap.reservationHeld, isFalse);
      expect(fixture.occupancy.isAvailable('spot:reading:study'), isTrue);
      expect(snap.currentRoomId, 'study');
      expect(snap.currentNodeId, 'room:study');
      expect(
        snap.events.map((event) => event.kind),
        isNot(contains(WorldActionEventKind.actionStarted)),
      );
      expect(
        snap.events.map((event) => event.kind),
        isNot(contains(WorldActionEventKind.aligned)),
      );
      final fact = fixture.machine.factFor('ai');
      expect(fact.currentActivity, isNull);
      expect(fact.arrived, isFalse);
      expect(fact.phase, 'cancelled');
      expect(fixture.machine.snapshotFor('ai')!.state, WorldActionState.cancelled);
    });

    test('未到窗口开始：先预约等待；到点才开始；出发前不宣称到达/正在做', () {
      final fixture = _Fixture();
      final windowStart = _at(const Duration(minutes: 10));
      final windowEnd = _at(const Duration(minutes: 40));
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'early-1',
          activity: 'reading',
          fromRoomId: 'study',
          windowStart: windowStart,
          windowEnd: windowEnd,
        ),
        now: _at(const Duration(minutes: 5)),
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      var snap = submitted.value;
      expect(snap.state, WorldActionState.reserved);
      expect(snap.reservationHeld, isTrue);
      expect(fixture.occupancy.holderOf('spot:reading:study'), 'ai');
      final before = fixture.machine.factFor('ai');
      expect(before.phase, 'beforeDeparture');
      expect(before.currentRoomId, 'study');
      expect(before.targetRoomId, 'study');
      expect(before.plannedActivity, 'reading');
      expect(before.currentActivity, isNull);
      expect(before.arrived, isFalse);
      expect(before.performing, isFalse);
      expect(before.evidence['currentRoomId'], 'fact');
      expect(before.evidence['activity'], 'intent');

      var now = _at(const Duration(minutes: 9, seconds: 55));
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.reserved);
      expect(snap.currentNodeId, 'room:study');

      now = windowStart;
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.aligning);
      expect(snap.currentNodeId, 'room:study');
      expect(fixture.machine.factFor('ai').currentActivity, isNull);

      now = windowStart.add(_step);
      fixture.machine.tick(now);
      snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.acting);
      expect(fixture.machine.factFor('ai').currentActivity, 'reading');
    });
  });

  group('R3/W4 三次事实询问一致与可见性', () {
    test('出发前/途中/到位后由同一只读投影回答，动作与目标一致、当前活动只在到位后为事实', () {
      final fixture = _Fixture();
      final windowStart = _at(const Duration(minutes: 5));
      final windowEnd = _at(const Duration(minutes: 20));
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'fact-1',
          activity: 'cooking',
          fromRoomId: 'study',
          windowStart: windowStart,
          windowEnd: windowEnd,
        ),
        now: _t0,
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      final before = fixture.machine.factFor('ai');
      expect(before.phase, 'beforeDeparture');
      expect(before.currentRoomId, 'study');
      expect(before.targetRoomId, 'ldk');
      expect(before.plannedActivity, 'cooking');
      expect(before.currentActivity, isNull);
      expect(before.arrived, isFalse);
      expect(before.performing, isFalse);
      expect(before.evidence['currentRoomId'], 'fact');
      expect(before.evidence['targetRoomId'], 'intent');
      expect(before.evidence['activity'], 'intent');
      expect(before.statement, contains('打算'));
      expect(before.statement, contains('做饭'));
      expect(before.statement, isNot(contains('正在做饭')));

      // 10:05 出发；5 步后已穿过 study 门，位于 corridor 侧。
      var now = windowStart;
      fixture.machine.tick(now);
      for (var i = 0; i < 5; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
      }
      final during = fixture.machine.factFor('ai');
      expect(during.phase, 'enRoute');
      expect(during.currentRoomId, 'corridor');
      expect(during.targetRoomId, 'ldk');
      expect(during.plannedActivity, 'cooking');
      expect(during.currentActivity, isNull);
      expect(during.arrived, isFalse);
      expect(during.performing, isFalse);
      expect(during.evidence['currentRoomId'], 'fact');
      expect(during.evidence['targetRoomId'], 'intent');
      expect(during.evidence['activity'], 'intent');
      expect(during.statement, contains('路上'));
      expect(during.statement, contains('做饭'));
      expect(during.statement, isNot(contains('正在做饭')));

      var snap = fixture.machine.snapshotFor('ai')!;
      for (var i = 0; i < 120 && snap.state != WorldActionState.acting; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
        snap = fixture.machine.snapshotFor('ai')!;
      }
      expect(snap.state, WorldActionState.acting);
      final after = fixture.machine.factFor('ai');
      expect(after.phase, 'acting');
      expect(after.currentRoomId, 'ldk');
      expect(after.targetRoomId, 'ldk');
      expect(after.plannedActivity, 'cooking');
      expect(after.currentActivity, 'cooking');
      expect(after.arrived, isTrue);
      expect(after.performing, isTrue);
      expect(after.evidence['currentRoomId'], 'fact');
      expect(after.evidence['targetRoomId'], 'fact');
      expect(after.evidence['activity'], 'fact');
      expect(after.statement, contains('正在做饭'));
      expect(after.statement, contains('ldk'));

      // 三次回答的主键/目标/计划活动完全一致；当前房间与当前活动按事实推进。
      expect({before.actionId, during.actionId, after.actionId}, {'fact-1'});
      expect({before.targetRoomId, during.targetRoomId, after.targetRoomId}, {'ldk'});
      expect({before.plannedActivity, during.plannedActivity, after.plannedActivity}, {'cooking'});
      expect(<String?>[before.currentRoomId, during.currentRoomId, after.currentRoomId], ['study', 'corridor', 'ldk']);
      expect(<String?>[before.currentActivity, during.currentActivity, after.currentActivity], [null, null, 'cooking']);
      expect(<bool>[before.arrived, during.arrived, after.arrived], [false, false, true]);
    });

    test('私密动作对非特权事实询问脱敏：不泄露实际动作、房间、路径或目标', () {
      final fixture = _Fixture();
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'sleep-1',
          activity: 'sleeping',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      final privileged = fixture.machine.factFor('ai');
      expect(privileged.redacted, isFalse);
      expect(privileged.targetRoomId, 'master');
      expect(privileged.plannedActivity, 'sleeping');
      expect(privileged.currentRoomId, 'study');

      final publicFact = fixture.machine.factFor('ai', privileged: false);
      expect(publicFact.redacted, isTrue);
      expect(publicFact.currentRoomId, isNull);
      expect(publicFact.targetRoomId, isNull);
      expect(publicFact.plannedActivity, isNull);
      expect(publicFact.currentActivity, isNull);
      expect(publicFact.arrived, isFalse);
      expect(publicFact.publicLabel, '休息');
      expect(publicFact.statement, isNot(contains('master')));
      expect(publicFact.statement, isNot(contains('sleeping')));
      expect(publicFact.statement, isNot(contains('睡觉')));
      final jsonText = publicFact.toJson().toString();
      expect(jsonText, isNot(contains('master')));
      expect(jsonText, isNot(contains('sleeping')));
      expect(jsonText, isNot(contains('spot:')));
    });
  });

  group('R3/W4 超时与清理', () {
    test('门前等待超时：失败并释放预约，停在等待点，不谎称到位或正在做', () {
      final fixture = _Fixture(
        doors: {'study': DoorStatus.closed},
        maxDoorWait: const Duration(seconds: 5),
      );
      final windowEnd = _at(const Duration(minutes: 30));
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'wait-1',
          activity: 'cooking',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: windowEnd,
        ),
        now: _t0,
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      var now = _t0;
      for (var i = 0; i < 30; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
      }
      final snap = fixture.machine.snapshotFor('ai')!;
      expect(snap.state, WorldActionState.failed);
      expect(snap.reasonCode, 'door_wait_timeout');
      expect(snap.currentNodeId, 'door:study:study');
      expect(snap.currentRoomId, 'study');
      expect(snap.reservationHeld, isFalse);
      expect(fixture.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(snap.events.map((e) => e.kind), contains(WorldActionEventKind.failed));
      final fact = fixture.machine.factFor('ai');
      expect(fact.arrived, isFalse);
      expect(fact.performing, isFalse);
      expect(fact.currentActivity, isNull);
      expect(fact.currentRoomId, 'study');
    });

    test('取消：释放预约并保留真实已确认位置', () {
      final fixture = _Fixture();
      final submitted = fixture.machine.submit(
        _request(
          actionId: 'cancel-1',
          activity: 'cooking',
          fromRoomId: 'study',
          windowStart: _t0,
          windowEnd: _at(const Duration(minutes: 30)),
        ),
        now: _t0,
      );
      expect(submitted.isOk, isTrue);
      var now = _t0;
      for (var i = 0; i < 5; i++) {
        now = now.add(_step);
        fixture.machine.tick(now);
      }
      final cancelled = fixture.machine.cancel('ai', now: now);
      expect(cancelled, isNotNull);
      expect(cancelled!.state, WorldActionState.cancelled);
      expect(cancelled.reasonCode, 'cancelled');
      expect(cancelled.currentNodeId, 'door:study:corridor');
      expect(cancelled.currentRoomId, 'corridor');
      expect(cancelled.reservationHeld, isFalse);
      expect(fixture.occupancy.isAvailable('spot:cooking:ldk'), isTrue);
      expect(fixture.machine.factFor('ai').currentActivity, isNull);
    });
  });
}
