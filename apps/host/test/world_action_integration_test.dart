/// R3/W4 宿主接入验收：WorldModule 装配、动作服务 tick→presence、三次事实询问
/// 一致（出发前/途中/到位后）、快照与提示段同源、旧布局不静默、晚入窗口换算。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_plan.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/world/world_context.dart';
import 'package:jingyu_host/src/world/action_service.dart';
import 'package:jingyu_host/src/world/door_occupancy.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_snapshot_port.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _ai = 'ai';

SpaceLayout _manifestLayout({String spaceId = _owner}) {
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

SpaceLayout _legacyLayout({String spaceId = _owner}) => SpaceLayout(
  spaceId: spaceId,
  version: 1,
  style: RoomStyle.modern,
  mainColor: null,
  rooms: const [RoomLayout(roomId: 'room-1', name: '旧房', furniture: [])],
  updatedAt: DateTime.utc(2026, 12, 19),
);

AiLifeActivityIntent _intent({
  String actionId = 'w4-intent-1',
  String activity = 'cooking',
  String? fromRoomId = 'study',
  required DateTime windowStart,
  required DateTime windowEnd,
}) => AiLifeActivityIntent(
  actionId: actionId,
  residentId: _ai,
  ownerId: _owner,
  homeSpaceId: _owner,
  activity: activity,
  windowStart: windowStart,
  windowEnd: windowEnd,
  fromRoomId: fromRoomId,
);

void main() {
  group('R3/W4 宿主接入与三次事实询问', () {
    late FakeClock clock;
    late InMemoryPresenceService presence;
    late InMemorySpaceLayoutStore layouts;
    late DoorRegistry doors;
    late WorldModule module;
    late HostServices services;
    late WorldActionService actions;
    late WorldSnapshotPort snapshots;

    Future<void> setUpHost() async {
      clock = FakeClock(DateTime.utc(2026, 12, 19, 10));
      presence = InMemoryPresenceService(clock: clock);
      layouts = InMemorySpaceLayoutStore(clock: clock);
      doors = DoorRegistry(clock: clock);
      module = WorldModule(
        layouts: layouts,
        presence: presence,
        doors: doors,
        clock: clock,
      );
      services = HostServices();
      await module.configure(services);
      actions = services.get<WorldActionService>();
      snapshots = services.get<WorldSnapshotPort>();
    }

    Future<void> saveManifest({int expectedVersion = 0}) async {
      final saved = await layouts.save(
        spaceId: _owner,
        expectedVersion: expectedVersion,
        style: RoomStyle.modern,
        rooms: _manifestLayout().rooms,
        format: SpaceLayoutFormat.manifest,
        manifestVersion: InteriorManifest.canonical.version,
        manifestSha256: InteriorManifest.canonical.sha256Hex,
      );
      expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
    }

    Future<void> tickFor(Duration duration) async {
      const step = Duration(milliseconds: 250);
      var remaining = duration;
      while (remaining > Duration.zero) {
        final next = remaining < step ? remaining : step;
        clock.advance(next);
        remaining -= next;
        await actions.tick();
      }
    }

    Future<void> openAllDoors() async {
      for (final door in InteriorManifest.canonical.doors.values) {
        if (door.isHinged) {
          await doors.set(spaceId: _owner, doorId: door.id, open: true);
        }
      }
    }

    setUp(() async {
      await setUpHost();
      await saveManifest();
      await openAllDoors();
    });

    test('WorldModule 装配：出发前/途中/到位后共用同一只读事实，且 presence 与快照一致', () async {
      final windowStart = clock.now().toUtc().add(const Duration(minutes: 5));
      final windowEnd = clock.now().toUtc().add(const Duration(minutes: 20));
      final submitted = await actions.submitIntent(
        _intent(windowStart: windowStart, windowEnd: windowEnd),
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);

      Future<WorldSnapshot> snapshot() async {
        final result = await snapshots.snapshotFor(
          ownerId: _owner,
          selfResidentId: _ai,
          activity: 'cooking',
          intent: const <String, Object?>{'activity': 'cooking'},
        );
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        return result.value;
      }

      final before = await snapshot();
      expect(before.action, isNotNull);
      final beforeAction = before.action!;
      expect(beforeAction.phase, 'beforeDeparture');
      expect(beforeAction.currentRoomId, 'study');
      expect(beforeAction.targetRoomId, 'ldk');
      expect(beforeAction.plannedActivity, 'cooking');
      expect(beforeAction.currentActivity, isNull);
      expect(beforeActivityFor(before), isNull);
      expect(beforeAction.evidence['targetRoomId'], 'intent');
      expect(beforeAction.evidence['activity'], 'intent');
      final beforeText = buildWorldContext(before);
      expect(beforeText, contains('意向'));
      expect(beforeText, contains('打算'));
      expect(beforeText, isNot(contains('事实：当前活动 cooking')));
      expect(beforeText, isNot(contains('正在做饭')));

      // 窗口到点：从 reserved 出发，穿过 study->corridor 到 ldk。
      await tickFor(const Duration(minutes: 5));
      var snap = actions.snapshotFor(_ai)!;
      expect(snap.state.wire, isNot('reserved'));
      for (var i = 0;
          i < 80 &&
              !(snap.state.wire == 'moving' && snap.currentRoomId == 'corridor');
          i++) {
        await tickFor(const Duration(milliseconds: 250));
        snap = actions.snapshotFor(_ai)!;
      }
      expect(snap.state.wire, 'moving');
      expect(snap.currentRoomId, 'corridor');
      final during = await snapshot();
      final duringAction = during.action!;
      expect(duringAction.phase, 'enRoute');
      expect(duringAction.currentRoomId, 'corridor');
      expect(duringAction.targetRoomId, 'ldk');
      expect(duringAction.plannedActivity, 'cooking');
      expect(duringAction.currentActivity, isNull);
      expect(duringActivityFor(during), isNull);
      expect(duringAction.evidence['currentRoomId'], 'fact');
      expect(duringAction.evidence['targetRoomId'], 'intent');
      final duringText = buildWorldContext(during);
      expect(duringText, contains('路上'));
      expect(duringText, isNot(contains('正在做饭')));
      expect(duringText, isNot(contains('事实：当前活动 cooking')));
      final duringRecord = (await presence.record(_ai)).value;
      expect(duringRecord.cellId, 'corridor');
      expect(duringRecord.location, VisitLocation.indoor);

      // 到位并开始动作。
      for (var i = 0; i < 120 && snap.state.wire != 'acting'; i++) {
        await tickFor(const Duration(milliseconds: 250));
        snap = actions.snapshotFor(_ai)!;
      }
      expect(snap.state.wire, 'acting');
      expect(snap.currentRoomId, 'ldk');
      final after = await snapshot();
      final afterAction = after.action!;
      expect(afterAction.phase, 'acting');
      expect(afterAction.currentRoomId, 'ldk');
      expect(afterAction.targetRoomId, 'ldk');
      expect(afterAction.plannedActivity, 'cooking');
      expect(afterAction.currentActivity, 'cooking');
      expect(afterAction.arrived, isTrue);
      expect(afterAction.performing, isTrue);
      expect(afterActivityFor(after), 'cooking');
      expect(afterAction.evidence['currentRoomId'], 'fact');
      expect(afterAction.evidence['targetRoomId'], 'fact');
      expect(afterAction.evidence['activity'], 'fact');
      final afterText = buildWorldContext(after);
      expect(afterText, contains('事实：当前活动 cooking'));
      expect(afterText, contains('正在做饭'));
      expect(afterText, isNot(contains('意向（不是事实）：计划活动 cooking')));
      final afterRecord = (await presence.record(_ai)).value;
      expect(afterRecord.cellId, 'ldk');
      expect(afterRecord.location, VisitLocation.indoor);
      final anchor = InteriorManifest.canonical.rooms['ldk']!.anchor;
      expect(afterRecord.position.x, closeTo(anchor.x, 1e-9));
      expect(afterRecord.position.z, closeTo(anchor.z, 1e-9));

      // 三次事实回答同一 actionId、同一目标与计划活动；当前房间按事实推进。
      expect(
        {beforeAction.actionId, duringAction.actionId, afterAction.actionId},
        {'w4-intent-1'},
      );
      expect(
        {beforeAction.targetRoomId, duringAction.targetRoomId, afterAction.targetRoomId},
        {'ldk'},
      );
      expect(
        {
          beforeAction.plannedActivity,
          duringAction.plannedActivity,
          afterAction.plannedActivity,
        },
        {'cooking'},
      );
      expect(
        [
          beforeAction.currentRoomId,
          duringAction.currentRoomId,
          afterAction.currentRoomId,
        ],
        ['study', 'corridor', 'ldk'],
      );
      expect(
        [
          beforeAction.currentActivity,
          duringAction.currentActivity,
          afterAction.currentActivity,
        ],
        [null, null, 'cooking'],
      );

      // 窗口结束：动作完成并释放；快照保留完成事实。
      final remaining = windowEnd.difference(clock.now().toUtc());
      if (remaining > Duration.zero) await tickFor(remaining);
      await tickFor(const Duration(milliseconds: 250));
      final completed = await snapshot();
      expect(completed.action!.phase, 'completed');
      expect(completed.action!.currentActivity, 'cooking');
      expect(completed.action!.currentRoomId, 'ldk');
      final doneRecord = (await presence.record(_ai)).value;
      expect(doneRecord.cellId, 'ldk');
    });

    test('关闭的房门：服务把等待点写入 presence，开门后续算到 ldk', () async {
      await doors.set(spaceId: _owner, doorId: 'study', open: false);      final now = clock.now().toUtc();
      final submitted = await actions.submitIntent(
        _intent(
          actionId: 'w4-door-1',
          windowStart: now,
          windowEnd: now.add(const Duration(minutes: 2)),
        ),
      );
      expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);
      var snap = actions.snapshotFor(_ai)!;
      for (var i = 0; i < 20 && snap.state.wire != 'waiting_at_door'; i++) {
        await tickFor(const Duration(milliseconds: 250));
        snap = actions.snapshotFor(_ai)!;
      }
      expect(snap.state.wire, 'waiting_at_door');
      final waitRecord = (await presence.record(_ai)).value;
      final doorSide = InteriorManifest.canonical.doors['study']!.sides['study']!;
      expect(waitRecord.cellId, 'study');
      // 等待点必须在门洞占用区外，避免等待中的 AI 挡住关门。
      expect(
        DoorOccupancyGeometry.thresholdFor('study')!.contains(
          waitRecord.position.x,
          waitRecord.position.z,
        ),
        isFalse,
      );
      expect(waitRecord.position.z, greaterThan(doorSide.z));
      expect(waitRecord.position.x, closeTo(doorSide.x, 1e-9));
      expect(waitRecord.motion, PresenceMotion.idle);
      final waiting = await snapshots.snapshotFor(
        ownerId: _owner,
        selfResidentId: _ai,
      );
      expect(waiting.value.action!.phase, 'waitingAtDoor');
      expect(waiting.value.action!.currentRoomId, 'study');
      expect(waiting.value.action!.currentActivity, isNull);
      expect(waiting.value.action!.arrived, isFalse);

      await doors.set(spaceId: _owner, doorId: 'study', open: true);
      for (var i = 0; i < 120 && snap.state.wire != 'acting'; i++) {
        await tickFor(const Duration(milliseconds: 250));
        snap = actions.snapshotFor(_ai)!;
      }
      expect(snap.state.wire, 'acting');
      expect(snap.currentRoomId, 'ldk');
      final arrived = (await presence.record(_ai)).value;
      expect(arrived.cellId, 'ldk');
    });

    test('旧布局不静默返回 Ok(null)：返回明确错误，不编造移动', () async {
      final legacyLayouts = InMemorySpaceLayoutStore(clock: clock);
      await legacyLayouts.save(
        spaceId: _owner,
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: _legacyLayout().rooms,
      );
      final legacyPresence = InMemoryPresenceService(clock: clock);
      final legacyActions = WorldActionService(
        presence: legacyPresence,
        layouts: legacyLayouts,
        doors: DoorRegistry(clock: clock),
        clock: clock,
      );
      final now = clock.now().toUtc();
      final result = await legacyActions.submitIntent(
        _intent(
          actionId: 'legacy-1',
          windowStart: now,
          windowEnd: now.add(const Duration(minutes: 5)),
        ),
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
      expect(legacyActions.snapshotFor(_ai), isNull);
      expect((await legacyPresence.record(_ai)).isErr, isTrue);
    });

    test('布局版本变化：有活动动作时不静默换布局，返回 conflict；空闲后可用新布局', () async {
      final now = clock.now().toUtc();
      final first = await actions.submitIntent(
        _intent(
          actionId: 'layout-1',
          windowStart: now,
          windowEnd: now.add(const Duration(minutes: 2)),
        ),
      );
      expect(first.isOk, isTrue);
      final changed = await layouts.save(
        spaceId: _owner,
        expectedVersion: 1,
        style: RoomStyle.modern,
        rooms: _manifestLayout().rooms,
        format: SpaceLayoutFormat.manifest,
        manifestVersion: InteriorManifest.canonical.version,
        manifestSha256: InteriorManifest.canonical.sha256Hex,
      );
      expect(changed.isOk, isTrue, reason: changed.failureOrNull?.message);
      final conflict = await actions.submitIntent(
        _intent(
          actionId: 'layout-2',
          activity: 'reading',
          windowStart: now,
          windowEnd: now.add(const Duration(minutes: 2)),
        ),
      );
      expect(conflict.isErr, isTrue);
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      // 取消旧动作（无活动）后，新布局下可以重新提交。
      await actions.cancelAction(_ai, reason: 'test_reset');
      final retried = await actions.submitIntent(
        _intent(
          actionId: 'layout-3',
          activity: 'reading',
          windowStart: now.add(const Duration(seconds: 1)),
          windowEnd: now.add(const Duration(minutes: 2)),
        ),
      );
      expect(retried.isOk, isTrue, reason: retried.failureOrNull?.message);
    });
  });

  test('计划窗口按注入时钟与固定时区换算为 UTC（晚入相位依据）', () {
    final item = const LifePlanItem(
      id: 'p1',
      start: 10 * 60,
      end: 10 * 60 + 30,
      activity: LifeActivity.reading,
      place: LifeLocation.home,
    );
    final window = activityWindowForItem(
      item: item,
      now: DateTime.utc(2026, 12, 19, 1, 15),
      utcOffset: const Duration(hours: 8),
    );
    expect(window.start, DateTime.utc(2026, 12, 19, 2, 0));
    expect(window.end, DateTime.utc(2026, 12, 19, 2, 30));
  });
}

String? beforeActivityFor(WorldSnapshot snapshot) => snapshot.activity;
String? duringActivityFor(WorldSnapshot snapshot) => snapshot.activity;
String? afterActivityFor(WorldSnapshot snapshot) => snapshot.activity;
