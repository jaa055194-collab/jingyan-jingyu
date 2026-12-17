/// v2.1 §9.5/E6 AI 自主房间移动（roomMove）契约：内存与 SQLite 双实现共用。
///
/// 覆盖：按活动亲和在 entry 星型图上移动、到达 completed + `cellId`/`indoor`
/// 落库、隐私门禁（indoor 记录对非授权查看者不可见，不泄露房间）、无目标/
/// 已在目标/显式房间不存在时 `Ok(null)` 不编造、配置开关（默认开；串门默认关）、
/// 超时停在自家原位并记事件（不静默）、`clearIndoor`（离开家清除室内维度，
/// 好友重新可见公共记录）、快照含行程与房间事实（journey 内存态）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/snapshot.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class RoomMoveFixture {
  RoomMoveFixture(this.presence, this.policy, this.layouts, this.journeys, this.clock);
  final PresenceService presence;
  final FakeVisitAccessPolicy policy;
  final SpaceLayoutStore layouts;
  final WorldJourneyService journeys;
  final FakeClock clock;
}

void roomMoveContract(String label, RoomMoveFixture Function() create) {
  group('AI 房间移动 roomMove [$label]', () {
    late RoomMoveFixture fixture;
    setUp(() {
      fixture = create();
    });

    Future<void> seedLayout() async {
      final manifest = InteriorManifest.canonical;
      final saved = await fixture.layouts.save(
        spaceId: 'owner',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: [
          for (final id in manifest.roomIds.reversed)
            RoomLayout(roomId: id, name: '任意中文_$id', furniture: const []),
        ],
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
      // 上传的房间顺序/中文名都不参与几何；宿主规范化为清单顺序、名称与 bounds。
      expect(saved.value.rooms.map((room) => room.roomId), manifest.roomIds);
      expect(saved.value.rooms.first.name, manifest.rooms[manifest.roomIds.first]!.name);
      expect(saved.value.rooms.first.bounds, isNotNull);
    }

    Future<void> register(String id, String home) async {
      final result = await fixture.presence.registerResident(
        residentId: id,
        homeSpaceId: home,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    }

    Future<void> ticks(int count) async {
      for (var i = 0; i < count; i++) {
        fixture.clock.advance(const Duration(milliseconds: 250));
        await fixture.journeys.tick();
      }
    }

    Future<List<String>> actions() async =>
        (await fixture.presence.events()).map((event) => event.action).toList();

    test('按 canonical roomId 移动：到达后 cellId=master + location=indoor + completed', () async {
      await seedLayout();
      await register('ai', 'owner');
      final started = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
      expect(fixture.journeys.hasActive('ai'), isTrue);
      var record = (await fixture.presence.record('ai')).value;
      expect(record.spaceId, 'owner');
      expect(record.location, VisitLocation.indoor);

      await ticks(40);
      final journey = fixture.journeys.current('ai')!;
      expect(journey.status, JourneyStatus.completed);
      expect(journey.destinationRoomId, 'master');
      record = (await fixture.presence.record('ai')).value;
      expect(record.cellId, 'master');
      expect(record.location, VisitLocation.indoor);
      expect(record.motion, PresenceMotion.idle);
    });

    test('隐私门禁：AI 室内记录对非授权好友不可见、对主人可见（不泄露房间）',
        () async {
      await seedLayout();
      await register('ai', 'owner');
      await register('friend', 'friend');
      fixture.policy.befriend('friend', 'ai');
      final started = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'cooking',
      );
      expect(started.isOk, isTrue);
      await ticks(40);

      final friendView = await fixture.presence.visiblePositions(
        viewerId: 'friend',
        spaceId: 'owner',
      );
      expect(
        friendView.value.where((record) => record.residentId == 'ai'),
        isEmpty,
        reason: 'indoor 记录不得泄露给未授权查看者',
      );
      final ownerView = await fixture.presence.visiblePositions(
        viewerId: 'owner',
        spaceId: 'owner',
      );
      expect(
        ownerView.value.map((record) => record.residentId),
        contains('ai'),
      );
      // 内部原始快照不受门禁影响（供 AI 感知）。
      final raw = await fixture.presence.positions('owner');
      expect(raw.value.map((record) => record.residentId), contains('ai'));
    });

    test('已在该房间/无亲和房间/显式房间不存在 → Ok(null) 且不新建行程',
        () async {
      await seedLayout();
      await register('ai', 'owner');
      final first = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(first.isOk, isTrue);
      await ticks(40);
      expect(fixture.journeys.current('ai')!.status, JourneyStatus.completed);
      final again = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(again.isOk, isTrue);
      expect(again.value, isNull);
      expect(fixture.journeys.hasActive('ai'), isFalse);

      final unknownRoom = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'wateringPlants',
        preferredRoomId: 'room-x',
      );
      expect(unknownRoom.isOk, isTrue);
      expect(unknownRoom.value, isNull);
      expect(fixture.journeys.hasActive('ai'), isFalse);
    });

    test('配置开关：roomMove 关闭时 forbidden；visitIntent 串门默认关',
        () async {
      await seedLayout();
      await register('ai', 'owner');
      final disabled = WorldJourneyService(
        presence: fixture.presence,
        clock: fixture.clock,
        layouts: fixture.layouts,
        aiRoomMoveEnabled: false,
      );
      final result = await disabled.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(result.failureOrNull?.code, FailureCode.forbidden);
      // 串门开关默认关（一期不接线执行，仅声明口径）。
      expect(fixture.journeys.aiVisitEnabled, isFalse);
    });

    test('室内超时：停在自家原位 + 记事件，不原路返回', () async {
      await seedLayout();
      await register('ai', 'owner');
      final started = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'reading',
      );
      expect(started.isOk, isTrue);
      // presence 离线冻结移动，行程只能原地累积时间直至超时。
      await fixture.presence.setOnline(false);
      await ticks(190);
      final journey = fixture.journeys.current('ai')!;
      expect(journey.status, JourneyStatus.timedOut);
      expect(fixture.journeys.hasActive('ai'), isFalse);
      expect(await actions(), contains(PresenceEventAction.visitTimeoutHome));
      // 未出发即冻结：仍在 entry 室内（cellId 为空属正常），不原路返回造成悬空。
      final record = (await fixture.presence.record('ai')).value;
      expect(record.location, VisitLocation.indoor);
    });

    test('clearIndoor 清除室内维度（好友重新可见公共记录）', () async {
      await seedLayout();
      await register('ai', 'owner');
      await register('friend', 'friend');
      fixture.policy.befriend('friend', 'ai');
      final started = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'sleeping',
      );
      expect(started.isOk, isTrue);
      await ticks(40);
      final before = (await fixture.presence.record('ai')).value;
      expect(before.location, VisitLocation.indoor);

      final cleared = await fixture.presence.clearIndoor(residentId: 'ai');
      expect(cleared.isOk, isTrue);
      final after = (await fixture.presence.record('ai')).value;
      expect(after.location, isNull);
      expect(after.cellId, isNull);
      // 位置/动作不变（只清室内维度；坐标逐项比较，避免 Position 无 == 的实例差异）。
      expect(after.position.x, before.position.x);
      expect(after.position.y, before.position.y);
      expect(after.position.z, before.position.z);
      expect(after.motion, before.motion);
      final friendView = await fixture.presence.visiblePositions(
        viewerId: 'friend',
        spaceId: 'owner',
      );
      expect(
        friendView.value.map((record) => record.residentId),
        contains('ai'),
        reason: '离开家后按公共记录收敛，好友可见',
      );
      final missing = await fixture.presence.clearIndoor(residentId: 'ghost');
      expect(missing.failureOrNull?.code, FailureCode.notFound);
    });

    test('快照含行程与房间事实（journey 内存态；世界快照端口经中立层读取）',
        () async {
      await seedLayout();
      await register('ai', 'owner');
      final snapshots = WorldSnapshotService(
        presence: fixture.presence,
        layouts: fixture.layouts,
        clock: fixture.clock,
        journeys: fixture.journeys,
      );
      final started = await fixture.journeys.startRoomMove(
        residentId: 'ai',
        homeSpaceId: 'owner',
        activity: 'cooking',
      );
      expect(started.isOk, isTrue);
      final inFlight = await snapshots.snapshotFor(
        ownerId: 'owner',
        selfResidentId: 'ai',
        activity: 'cooking',
        intent: const <String, Object?>{'activity': 'cooking'},
      );
      expect(inFlight.isOk, isTrue);
      expect(inFlight.value.journeyStatus, JourneyStatus.enRoute.wire);
      expect(inFlight.value.journeyDestinationRoomId, 'ldk');
      expect(inFlight.value.intent, isNotNull);

      await ticks(40);
      final arrived = await snapshots.snapshotFor(
        ownerId: 'owner',
        selfResidentId: 'ai',
        activity: 'cooking',
      );
      expect(arrived.value.journeyStatus, JourneyStatus.completed.wire);
      expect(arrived.value.journeyDestinationRoomId, 'ldk');
      expect(arrived.value.selfRoomId, 'ldk');
      expect(
        arrived.value.rooms.map((room) => room.name),
        contains('ldk'),
      );
    });
  });
}
