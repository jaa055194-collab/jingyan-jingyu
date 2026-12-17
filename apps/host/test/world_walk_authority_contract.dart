/// v2.1 §5.4/§5.6 行走权威契约。
///
/// 覆盖：有界意图（方向 0–1、速度档、cellId）、≤5Hz 限频、TTL 停走、
/// 边界 clamp、权限/门锁（自己家 / 街区 / 小院 / 室内）、离线冻结、
/// 有界内存与旧客户端兼容（新字段只在真的行走时出现）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class WalkFixture {
  WalkFixture(
    this.presence,
    this.policy,
    this.walk,
    this.clock, {
    required this.layouts,
  });
  final PresenceService presence;
  final FakeVisitAccessPolicy policy;
  final WalkAuthorityService walk;
  final FakeClock clock;
  final SpaceLayoutStore layouts;
}

void walkAuthorityContract(String label, WalkFixture Function() create) {
  group('行走权威 [$label]', () {
    late PresenceService presence;
    late FakeVisitAccessPolicy policy;
    late WalkAuthorityService walk;
    late FakeClock clock;
    late SpaceLayoutStore layouts;

    setUp(() {
      final fixture = create();
      presence = fixture.presence;
      policy = fixture.policy;
      walk = fixture.walk;
      clock = fixture.clock;
      layouts = fixture.layouts;
    });

    Future<void> register(String id, String home) async {
      final result = await presence.registerResident(
        residentId: id,
        homeSpaceId: home,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    }

    Future<Position> positionOf(String id) async =>
        (await presence.record(id)).value.position;

    Future<List<String>> events() async =>
        (await presence.events()).map((event) => event.action).toList();

    test('受理意图后按 250ms tick 前进，速度 2m/s', () async {
      await register('me', 'villa_me');
      final accepted = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      expect(accepted.value.seq, 1);
      expect((await positionOf('me')).x, 0);

      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      expect((await positionOf('me')).x, closeTo(0.5, 1e-9));
      expect((await presence.record('me')).value.motion, PresenceMotion.walk);

      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      expect((await positionOf('me')).x, closeTo(1.0, 1e-9));
    });

    test('≤5Hz：200ms 内重复意图被限频，不写审计', () async {
      await register('me', 'villa_me');
      final first = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 1),
      );
      expect(first.isOk, isTrue);
      clock.advance(const Duration(milliseconds: 150));
      final second = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 2),
      );
      expect(second.isErr, isTrue);
      expect(second.failureOrNull?.code, FailureCode.rateLimited);
      clock.advance(const Duration(milliseconds: 100));
      final third = await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 3),
      );
      expect(third.isOk, isTrue);
      expect(third.value.seq, 3);
    });

    test('松手（意图过期）后停住并转 idle，不累加位移', () async {
      await register('me', 'villa_me');
      await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0),
      );
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      final walked = (await positionOf('me')).x;
      clock.advance(const Duration(milliseconds: 700));
      await walk.tick();
      expect((await positionOf('me')).x, closeTo(walked, 1e-9));
      expect((await presence.record('me')).value.motion, PresenceMotion.idle);
    });

    test('街区边界 clamp：不允许走出街道几何', () async {
      await register('me', 'villa_me');
      // 直接把人放到边界内一点，然后一路向 -x 走。
      await presence.move(
        residentId: 'me',
        spaceId: 'street',
        position: const Position(0, 0, 0),
        motion: PresenceMotion.idle,
      );
      for (var i = 0; i < 40; i++) {
        clock.advance(WalkBounds.minIntentInterval);
        await walk.submit(
          residentId: 'me',
          spaceId: 'street',
          intent: const WalkIntent(dx: -1, dz: 0),
        );
        clock.advance(WalkBounds.tickInterval);
        await walk.tick();
      }
      expect((await positionOf('me')).x, WalkBounds.streetMinX);
    });

    test('非法意图被拒：向量越界、速度越档、cellId 超长、负 seq', () async {
      await register('me', 'villa_me');
      final cases = <WalkIntent>[
        const WalkIntent(dx: 2, dz: 0),
        const WalkIntent(dx: 0, dz: 0, speed: WalkBounds.maxSpeed + 1),
        WalkIntent(dx: 0, dz: 0, cellId: 'x' * 65),
        const WalkIntent(dx: 0, dz: 0, seq: -1),
      ];
      for (final intent in cases) {
        final result = await walk.submit(
          residentId: 'me',
          spaceId: 'street',
          intent: intent,
        );
        expect(result.isErr, isTrue, reason: intent.toString());
        expect(
          result.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: intent.toString(),
        );
      }
      // 无效意图不写审计（校验层拒绝，不属于越权）。
      expect(await events(), isEmpty);
    });

    test('他人空间：无拜访被拒并记 walk.denied；有效小院拜访可走 yard', () async {
      await register('guest', 'villa_guest');
      await register('owner_b', 'villa_b');

      final denied = await walk.submit(
        residentId: 'guest',
        spaceId: 'villa_b',
        intent: const WalkIntent(dx: 1, dz: 0),
      );
      expect(denied.isErr, isTrue);
      expect(denied.failureOrNull?.code, FailureCode.forbidden);
      expect(
        await events(),
        contains(PresenceEventAction.walkDenied),
      );

      policy.befriend('guest', 'owner_b');
      await presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: 'owner_b',
        location: VisitLocation.yard,
      );
      clock.advance(WalkBounds.minIntentInterval);
      final yard = await walk.submit(
        residentId: 'guest',
        spaceId: 'villa_b',
        intent: const WalkIntent(dx: 0, dz: -1, location: VisitLocation.yard),
      );
      expect(yard.isOk, isTrue, reason: yard.failureOrNull?.message);
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      final record = (await presence.record('guest')).value;
      expect(record.location, VisitLocation.yard);
      expect(record.position.z, closeTo(-0.5, 1e-9));
    });

    test('室内需室内拜访：yard 拜访提交 indoor 被拒；indoor 拜访可走室内', () async {
      await register('guest', 'villa_guest');
      await register('owner_b', 'villa_b');
      final manifest = InteriorManifest.canonical;
      final homeLayout = await layouts.save(
        spaceId: 'villa_b',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: [
          for (final id in manifest.roomIds)
            RoomLayout(roomId: id, name: '上传名_$id', furniture: const []),
        ],
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      expect(homeLayout.isOk, isTrue, reason: homeLayout.failureOrNull?.message);
      policy.befriend('guest', 'owner_b');
      await presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: 'owner_b',
        location: VisitLocation.yard,
      );
      final denied = await walk.submit(
        residentId: 'guest',
        spaceId: 'villa_b',
        intent: const WalkIntent(dx: 0, dz: 1, cellId: 'ldk'),
      );
      expect(denied.isErr, isTrue);
      expect(denied.failureOrNull?.code, FailureCode.forbidden);

      final token = (await presence.grantInvitation(
        hostOwnerId: 'owner_b',
        visitorId: 'guest',
      )).value;
      await presence.endVisit(
        (await presence.activeVisits('owner_b')).single.visitId,
      );
      await presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: 'owner_b',
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      clock.advance(WalkBounds.minIntentInterval);
      final indoor = await walk.submit(
        residentId: 'guest',
        spaceId: 'villa_b',
        intent: const WalkIntent(
          dx: 1,
          dz: 0,
          cellId: 'ldk',
          location: VisitLocation.indoor,
        ),
      );
      expect(indoor.isOk, isTrue, reason: indoor.failureOrNull?.message);
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      final record = (await presence.record('guest')).value;
      expect(record.location, VisitLocation.indoor);
      expect(record.cellId, 'ldk');
      expect(record.position.x, closeTo(0.5, 1e-9));
      expect(record.position.x, lessThanOrEqualTo(manifest.rooms['ldk']!.maxX));
    });

    test('自己家可以直接走（无需拜访）', () async {
      await register('me', 'villa_me');
      final result = await walk.submit(
        residentId: 'me',
        spaceId: 'villa_me',
        intent: const WalkIntent(dx: 0, dz: 1),
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      expect((await positionOf('me')).z, closeTo(0.5, 1e-9));
    });

    test('宿主离线时 tick 冻结位置，恢复后从当前位置续走', () async {
      await register('me', 'villa_me');
      await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0),
      );
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      final walked = (await positionOf('me')).x;

      await presence.setOnline(false);
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      expect((await positionOf('me')).x, closeTo(walked, 1e-9));

      await presence.setOnline(true);
      clock.advance(WalkBounds.minIntentInterval);
      await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 9),
      );
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      expect((await positionOf('me')).x, greaterThan(walked));
    });

    test('有界内存：超过 maxWalkers 时淘汰最旧意图', () async {
      for (var i = 0; i < WalkBounds.maxWalkers; i++) {
        final id = 'walker_$i';
        await register(id, 'villa_$i');
        final result = await walk.submit(
          residentId: id,
          spaceId: 'street',
          intent: const WalkIntent(dx: 0, dz: 0),
        );
        expect(result.isOk, isTrue, reason: id);
      }
      expect(walk.walkerCount, WalkBounds.maxWalkers);
      final extra = await walk.submit(
        residentId: 'walker_extra',
        spaceId: 'street',
        intent: const WalkIntent(dx: 0, dz: 0),
      );
      expect(extra.isOk, isTrue, reason: extra.failureOrNull?.message);
      expect(walk.walkerCount, WalkBounds.maxWalkers);
    });

    test('旧客户端兼容：未行走记录不含新字段，行走后带 location/yaw', () async {
      await register('me', 'villa_me');
      final before = (await presence.record('me')).value.toJson();
      expect(before.containsKey('location'), isFalse);
      expect(before.containsKey('cellId'), isFalse);
      expect(before.containsKey('yaw'), isFalse);

      await walk.submit(
        residentId: 'me',
        spaceId: 'street',
        intent: const WalkIntent(dx: 1, dz: 0, seq: 4),
      );
      clock.advance(WalkBounds.tickInterval);
      await walk.tick();
      final after = (await presence.record('me')).value.toJson();
      expect(after['yaw'], isNotNull);
      expect(after.containsKey('location'), isFalse);
      expect(after.containsKey('cellId'), isFalse);
    });

    test('W1 room-change：cellId 必须属于同摘要 manifest，并按清单房间盒 clamp', () async {
      final manifest = InteriorManifest.canonical;
      final layout = await layouts.save(
        spaceId: 'villa_me',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: [
          for (final id in manifest.roomIds)
            RoomLayout(roomId: id, name: '上传名_$id', furniture: const []),
        ],
        format: SpaceLayoutFormat.manifest,
        manifestVersion: manifest.version,
        manifestSha256: manifest.sha256Hex,
      );
      expect(layout.isOk, isTrue, reason: layout.failureOrNull?.message);
      await register('me', 'villa_me');
      final accepted = await walk.submit(
        residentId: 'me',
        spaceId: 'villa_me',
        intent: const WalkIntent(dx: 1, dz: 0, cellId: 'ldk', seq: 7),
      );
      expect(accepted.isOk, isTrue, reason: accepted.failureOrNull?.message);
      for (var i = 0; i < 8; i++) {
        if (i > 0) {
          clock.advance(WalkBounds.minIntentInterval);
          final refreshed = await walk.submit(
            residentId: 'me',
            spaceId: 'villa_me',
            intent: WalkIntent(dx: 1, dz: 0, cellId: 'ldk', seq: 7 + i),
          );
          expect(refreshed.isOk, isTrue, reason: refreshed.failureOrNull?.message);
        }
        clock.advance(WalkBounds.tickInterval);
        await walk.tick();
        clock.advance(WalkBounds.tickInterval);
        await walk.tick();
      }
      final record = (await presence.record('me')).value;
      expect(record.cellId, 'ldk');
      expect(record.location, VisitLocation.indoor);
      expect(record.position.x, manifest.rooms['ldk']!.maxX);
      expect(record.position.z, 0);

      clock.advance(WalkBounds.minIntentInterval);
      final missing = await walk.submit(
        residentId: 'me',
        spaceId: 'villa_me',
        intent: const WalkIntent(dx: 1, dz: 0, cellId: 'no_such_room'),
      );
      expect(missing.isErr, isTrue);
      expect(missing.failureOrNull?.code, FailureCode.notFound);
    });
  });
}
