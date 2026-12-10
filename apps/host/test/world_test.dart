/// M10 world 宿主切片测试入口：内存实现跑全部共享契约。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/world/avatars.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/walk.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:test/test.dart';

import 'world_avatar_registry_contract.dart';
import 'world_door_contract.dart';
import 'world_layout_store_contract.dart';
import 'world_presence_privacy_contract.dart';
import 'world_presence_service_contract.dart';
import 'world_room_move_contract.dart';
import 'world_walk_authority_contract.dart';

void main() {
  FakeClock newClock() => FakeClock(DateTime.utc(2026, 11, 16, 12));

  roomMoveContract('memory', () {
    final clock = newClock();
    final policy = FakeVisitAccessPolicy();
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    return RoomMoveFixture(
      presence,
      policy,
      layouts,
      WorldJourneyService(
        presence: presence,
        clock: clock,
        layouts: layouts,
      ),
      clock,
    );
  });

  spaceLayoutStoreContract('memory', () {
    final clock = newClock();
    return (store: InMemorySpaceLayoutStore(clock: clock), clock: clock);
  });

  presenceServiceContract('memory', () {
    final clock = newClock();
    final policy = FakeVisitAccessPolicy();
    return PresenceFixture(
      InMemoryPresenceService(clock: clock, policy: policy),
      policy,
      clock,
    );
  });

  presencePrivacyContract('memory', () {
    final clock = newClock();
    final policy = FakeVisitAccessPolicy();
    return PrivacyFixture(
      InMemoryPresenceService(clock: clock, policy: policy),
      policy,
      clock,
    );
  });

  walkAuthorityContract('memory', () {
    final clock = newClock();
    final policy = FakeVisitAccessPolicy();
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    return WalkFixture(
      presence,
      policy,
      WalkAuthorityService(presence: presence, layouts: layouts, clock: clock),
      clock,
      layouts: layouts,
    );
  });

  doorContract('memory', () {
    final clock = newClock();
    final policy = FakeVisitAccessPolicy();
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final router = Router();
    final module = WorldModule(
      layouts: layouts,
      presence: presence,
      clock: clock,
    );
    module.mount(router);
    return DoorFixture(
      presence: presence,
      layouts: layouts,
      policy: policy,
      module: module,
      router: router,
    );
  });

  avatarRegistryContract('memory', () {
    final clock = newClock();
    return (registry: InMemoryAvatarRegistry(clock: clock), clock: clock);
  });

  test('策略异常时 fail-closed：只保留自己的记录（memory）', () async {
    final clock = newClock();
    final presence = InMemoryPresenceService(
      clock: clock,
      policy: ThrowingVisitAccessPolicy(),
    );
    await presence.registerResident(residentId: 'me', homeSpaceId: 'villa_me');
    await presence.move(
      residentId: 'me',
      spaceId: 'villa_me',
      position: const Position(1, 0, 2),
      motion: PresenceMotion.idle,
    );
    final result = await presence.visiblePositions(
      viewerId: 'me',
      spaceId: 'villa_me',
    );
    expect(result.isOk, isTrue);
    expect(result.value.map((record) => record.residentId), ['me']);
  });
}
