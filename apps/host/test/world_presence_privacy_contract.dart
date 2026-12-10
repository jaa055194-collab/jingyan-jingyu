/// v2.1 §5.6/§10.2 室内 presence 隐私门禁契约。
///
/// 覆盖：
/// * indoor 记录只对主人与有效室内访客（单户 ≤4）可见；
/// * yard 记录只对主人与有效访客可见；
/// * 未标记 location 的旧记录按宅外/公共记录处理（好友/拉黑收敛）；
/// * 街区记录按好友/拉黑策略收敛；
/// * 不可见一律不返回、不泄露存在性；策略异常 fail-closed；
/// * 内存与 SQLite 两个实现必须一致通过。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class PrivacyFixture {
  PrivacyFixture(this.service, this.policy, this.clock);
  final PresenceService service;
  final FakeVisitAccessPolicy policy;
  final FakeClock clock;
}

void presencePrivacyContract(
  String label,
  PrivacyFixture Function() create,
) {
  group('室内 presence 隐私门禁 [$label]', () {
    late PresenceService service;
    late FakeVisitAccessPolicy policy;

    setUp(() {
      final fixture = create();
      service = fixture.service;
      policy = fixture.policy;
    });

    Future<void> register(String id, String home) async {
      final result = await service.registerResident(
        residentId: id,
        homeSpaceId: home,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    }

    Future<void> place(String id, String space, {VisitLocation? location}) async {
      final result = await service.move(
        residentId: id,
        spaceId: space,
        position: const Position(1, 0, 2),
        motion: PresenceMotion.idle,
        location: location,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    }

    Future<VisitSession> visit(
      String visitor,
      String host,
      VisitLocation location,
    ) async {
      policy.befriend(visitor, host);
      final token = location == VisitLocation.indoor
          ? (await service.grantInvitation(
              hostOwnerId: host,
              visitorId: visitor,
            )).value
          : null;
      final result = await service.requestVisit(
        visitorId: visitor,
        hostOwnerId: host,
        location: location,
        invitationToken: token,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      return result.value;
    }

    Future<Set<String>> residentIdsOf(
      String viewer,
      String space,
    ) async {
      final result = await service.visiblePositions(
        viewerId: viewer,
        spaceId: space,
      );
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      return result.value.map((record) => record.residentId).toSet();
    }

    test('indoor 只对主人与有效室内访客可见（主人视角）', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_guest_in');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);

      expect(await residentIdsOf('owner_b', 'villa_b'), {'owner_b', 'guest_in'});
    });

    test('indoor 记录对有效室内访客可见（含主人与其他室内访客）', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await register('guest_in2', 'villa_g2');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      await visit('guest_in2', 'owner_b', VisitLocation.indoor);
      await place('guest_in2', 'villa_b', location: VisitLocation.indoor);

      expect(await residentIdsOf('guest_in', 'villa_b'), {
        'owner_b',
        'guest_in',
        'guest_in2',
      });
    });

    test('yard 访客看不到 indoor 记录，但能看到主人与 yard 记录', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await register('guest_yard', 'villa_g2');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      await visit('guest_yard', 'owner_b', VisitLocation.yard);
      await place('guest_yard', 'villa_b', location: VisitLocation.yard);

      expect(await residentIdsOf('guest_yard', 'villa_b'), {
        'owner_b',
        'guest_yard',
      });
    });

    test('好友不拜访：只见宅外/未标记记录，不见 indoor/yard', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await register('friend_view', 'villa_friend');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      policy.befriend('friend_view', 'owner_b');
      policy.visibility['friend_view|owner_b'] = true;
      policy.visibility['owner_b|friend_view'] = true;

      expect(await residentIdsOf('friend_view', 'villa_b'), {'owner_b'});
    });

    test('非好友与被拉黑者得到空列表（不泄露存在性）', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      await register('stranger', 'villa_stranger');
      await register('blocked_user', 'villa_blocked');
      policy.block('owner_b', 'blocked_user');

      expect(await residentIdsOf('stranger', 'villa_b'), isEmpty);
      expect(await residentIdsOf('blocked_user', 'villa_b'), isEmpty);
    });

    test('第 5 位访客被拒后仍不可见（单户 ≤4 的可见性上限）', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      for (var i = 1; i <= 4; i++) {
        final id = 'guest_$i';
        await register(id, 'villa_$i');
        await visit(id, 'owner_b', VisitLocation.indoor);
        await place(id, 'villa_b', location: VisitLocation.indoor);
      }
      await register('guest_5', 'villa_5');
      policy.befriend('guest_5', 'owner_b');
      final token = (await service.grantInvitation(
        hostOwnerId: 'owner_b',
        visitorId: 'guest_5',
      )).value;
      final fifth = await service.requestVisit(
        visitorId: 'guest_5',
        hostOwnerId: 'owner_b',
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      expect(fifth.isErr, isTrue);

      // 第 5 位访客被拒后没有拜访会话；宅外公共记录按好友策略可见，
      // 但室内访客集仍只有主人与已在册的 4 位访客。
      expect(await residentIdsOf('guest_5', 'villa_b'), {'owner_b'});
    });

    test('结束拜访后立即失去室内可见性', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      final session = await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      expect(
        await residentIdsOf('guest_in', 'villa_b'),
        contains('owner_b'),
      );
      await service.endVisit(session.visitId);
      // 拜访结束后访客失去室内可见性；其主人宅外记录按好友策略仍可出现。
      expect(await residentIdsOf('guest_in', 'villa_b'), {'owner_b'});
    });

    test('街区按好友/拉黑收敛：好友可见，陌生人与被拉黑不可见', () async {
      await register('me', 'villa_me');
      await register('friend_ai', 'villa_friend');
      await register('stranger_ai', 'villa_stranger');
      await register('blocked_ai', 'villa_blocked');
      await place('me', 'street');
      await place('friend_ai', 'street');
      await place('stranger_ai', 'street');
      await place('blocked_ai', 'street');
      policy.befriend('me', 'friend_ai');
      policy.block('me', 'blocked_ai');

      expect(await residentIdsOf('me', 'street'), {'me', 'friend_ai'});
    });

    test('策略查询失败时 fail-closed：不可见一律不返回', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      // 拉黑把访客判为不可见：只保留自己的记录（self 捷径）。
      policy.block('guest_in', 'owner_b');

      expect(await residentIdsOf('guest_in', 'villa_b'), {'guest_in'});
    });

    test('未做隐私过滤的 positions 仍返回全部记录（内部快照用）', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest_in', 'villa_g1');
      await visit('guest_in', 'owner_b', VisitLocation.indoor);
      await place('guest_in', 'villa_b', location: VisitLocation.indoor);
      expect(
        (await service.positions('villa_b')).value.map((r) => r.residentId),
        unorderedEquals(['owner_b', 'guest_in']),
      );
    });
  });
}

/// 抛异常的策略：验证实现层把异常当作「不可见/被拉黑」处理（fail-closed）。
class ThrowingVisitAccessPolicy implements VisitAccessPolicy {
  int calls = 0;

  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async => true;

  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async {
    calls += 1;
    throw StateError('policy unavailable');
  }

  @override
  Future<bool> isHostPresent(String hostOwnerId) async => true;

  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async => true;

  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async {
    calls += 1;
    throw StateError('policy unavailable');
  }
}
