/// v1.6 门与进入室内契约：内存与 SQLite presence/layout 双实现共用。
///
/// 覆盖：owner 开/关与进入；yard 访客被拒；有效 indoor 访客可进入并开门；
/// 幂等与并发切换；无布局 404；非法输入 400；未认证 401。
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class DoorFixture {
  DoorFixture({
    required this.presence,
    required this.layouts,
    required this.policy,
    required this.module,
    required this.router,
  });

  final PresenceService presence;
  final SpaceLayoutStore layouts;
  final FakeVisitAccessPolicy policy;
  final WorldModule module;
  final Router router;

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
}

void doorContract(String label, DoorFixture Function() create) {
  group('v1.6 门与进入室内 [$label]', () {
    late DoorFixture fixture;
    const owner = Principal(accountId: 'owner_b', deviceId: 'phone');
    const guest = Principal(accountId: 'guest', deviceId: 'g1');

    setUp(() => fixture = create());

    String enterPath(String space) =>
        Routes.worldSpaceEnter.replaceAll('{spaceId}', space);
    String doorPath(String space, String door) => Routes.worldSpaceDoor
        .replaceFirst('{spaceId}', space)
        .replaceFirst('{doorId}', door);

    Future<void> setupHome() async {
      final residential = await fixture.presence.registerResident(
        residentId: 'owner_b',
        homeSpaceId: 'villa_b',
      );
      expect(residential.isOk, isTrue);
      final layout = await fixture.layouts.save(
        spaceId: 'villa_b',
        expectedVersion: 0,
        style: RoomStyle.modern,
        rooms: [
          RoomLayout(
            roomId: 'living',
            name: '客厅',
            furniture: const [],
            bounds: const RoomBounds(minX: -1, maxX: 1, minZ: 2, maxZ: 3),
          ),
        ],
      );
      expect(layout.isOk, isTrue, reason: layout.failureOrNull?.message);
    }

    Future<void> visit(String where, VisitLocation location) async {
      fixture.policy.befriend('guest', 'owner_b');
      final registered = await fixture.presence.registerResident(
        residentId: 'guest',
        homeSpaceId: 'villa_guest',
      );
      expect(registered.isOk, isTrue, reason: registered.failureOrNull?.message);
      final token = (await fixture.presence.grantInvitation(
        hostOwnerId: 'owner_b',
        visitorId: 'guest',
      )).value;
      final result = await fixture.presence.requestVisit(
        visitorId: 'guest',
        hostOwnerId: 'owner_b',
        location: location,
        invitationToken: location == VisitLocation.indoor ? token : null,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    }

    test('owner 可进入并开/关门；重复 open 幂等', () async {
      await setupHome();
      final entered = await fixture.call(
        'POST',
        enterPath('villa_b'),
        principal: owner,
        body: {},
      );
      expect(entered.status, 200);
      final positions =
          (entered.json! as Map<String, Object?>)['positions']! as List<Object?>;
      expect(positions, hasLength(1));

      final opened = await fixture.call(
        'POST',
        doorPath('villa_b', 'front'),
        principal: owner,
        body: {'open': true},
      );
      expect(opened.status, 200);
      final state =
          (opened.json! as Map<String, Object?>)['doorState'] as Map;
      expect(state['doorId'], 'front');
      expect(state['state'], 'open');
      expect(state['revision'], 1);

      final again = await fixture.call(
        'POST',
        doorPath('villa_b', 'front'),
        principal: owner,
        body: {'open': true},
      );
      final repeated =
          (again.json! as Map<String, Object?>)['doorState'] as Map;
      expect(repeated['doorId'], 'front');
      expect(repeated['state'], 'open');
      expect(repeated['revision'], 1);

      final events = await fixture.presence.events(hostOwnerId: 'villa_b');
      expect(
        events.map((event) => event.action),
        contains(PresenceEventAction.doorChanged),
      );
    });

    test('yard 访客不能进入室内或开门，返回 door-state locked 并记事件', () async {
      await setupHome();
      await visit('villa_b', VisitLocation.yard);
      final denied = await fixture.call(
        'POST',
        enterPath('villa_b'),
        principal: guest,
        body: {},
      );
      expect(denied.status, 403);
      expect(
        ((denied.json! as Map<String, Object?>)['doorState'] as Map)['state'],
        'locked',
      );
      final open = await fixture.call(
        'POST',
        doorPath('villa_b', 'front'),
        principal: guest,
        body: {'open': true},
      );
      expect(open.status, 403);
      final events = await fixture.presence.events(hostOwnerId: 'villa_b');
      expect(
        events.map((event) => event.action),
        contains(PresenceEventAction.doorDenied),
      );
    });

    test('有效 indoor 访客可进入并开门', () async {
      await setupHome();
      await visit('villa_b', VisitLocation.indoor);
      final entered = await fixture.call(
        'POST',
        enterPath('villa_b'),
        principal: guest,
        body: {'doorId': 'front'},
      );
      expect(entered.status, 200);
      final layout =
          (entered.json! as Map<String, Object?>)['layout'] as Map;
      final bounds = (layout['rooms'] as List).single['bounds'] as Map;
      expect(bounds['minX'], closeTo(-1, 1e-9));
      expect(bounds['maxX'], closeTo(1, 1e-9));
      expect(bounds['minZ'], closeTo(2, 1e-9));
      expect(bounds['maxZ'], closeTo(3, 1e-9));

      final opened = await fixture.call(
        'POST',
        doorPath('villa_b', 'front'),
        principal: guest,
        body: {},
      );
      expect(opened.status, 200);
      expect(
        ((opened.json! as Map<String, Object?>)['doorState'] as Map)['state'],
        'open',
      );
    });

    test('并发切换门状态串行推进，不丢更新', () async {
      await setupHome();
      final responses = await Future.wait([
        for (var i = 0; i < 8; i++)
          fixture.call(
            'POST',
            doorPath('villa_b', 'front'),
            principal: owner,
            body: {},
          ),
      ]);
      expect(responses.every((response) => response.status == 200), isTrue);
      final listed = await fixture.call(
        'GET',
        Routes.worldSpaceDoors.replaceFirst('{spaceId}', 'villa_b'),
        principal: owner,
      );
      final doors =
          (listed.json! as Map<String, Object?>)['doors']! as List<Object?>;
      expect(doors.single is Map, isTrue);
      expect((doors.single as Map)['state'], 'closed');
      expect((doors.single as Map)['revision'], 8);
    });

    test('未知空间/无布局 404；非法字段 400；未认证 401', () async {
      final missing = await fixture.presence.registerResident(
        residentId: 'owner_b',
        homeSpaceId: 'villa_empty',
      );
      expect(missing.isOk, isTrue);
      final notHome = await fixture.call(
        'POST',
        enterPath('villa_empty'),
        principal: owner,
        body: {},
      );
      // R3/W5：无保存行的自家空间使用 canonical 400㎡ 默认布局，enter 成功。
      expect(notHome.status, 200);
      expect((notHome.json! as Map<String, Object?>)['layout'] is Map, isTrue);
      expect(((notHome.json! as Map<String, Object?>)['layout'] as Map)['format'], 2);

      final unsupported = await fixture.call(
        'POST',
        enterPath('villa_b'),
        principal: owner,
        body: {'open': true},
      );
      expect(unsupported.status, 400);

      final unauth = await fixture.call('POST', enterPath('villa_b'));
      expect(unauth.status, 401);
      final unauthDoor = await fixture.call('POST', doorPath('villa_b', 'front'));
      expect(unauthDoor.status, 401);
    });
  });
}
