/// R3/W2 入室/室内帧路由契约：认证、严格请求体、owner/访客隔离与 404/403 口径。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class _Harness {
  _Harness() {
    router = Router();
    module = WorldModule(
      layouts: layouts,
      presence: presence,
      clock: clock,
    );
    module.mount(router);
  }

  final FakeClock clock = FakeClock(DateTime.utc(2026, 12, 17, 12));
  final FakeVisitAccessPolicy policy = FakeVisitAccessPolicy();
  late final InMemorySpaceLayoutStore layouts =
      InMemorySpaceLayoutStore(clock: clock);
  late final InMemoryPresenceService presence = InMemoryPresenceService(
    clock: clock,
    policy: policy,
  );
  late final WorldModule module;
  late final Router router;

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

const _owner = Principal(accountId: 'owner_b', deviceId: 'owner-phone');
const _guest = Principal(accountId: 'guest1', deviceId: 'guest1-phone');
const _stranger = Principal(accountId: 'stranger', deviceId: 'stranger-phone');

String _subscribePath(String spaceId) =>
    Routes.worldSpaceHomeSubscribe.replaceFirst('{spaceId}', spaceId);

void main() {
  test('subscribeHome 未认证 401', () async {
    final h = _Harness();
    final response = await h.call('POST', _subscribePath('owner_b'), body: {});
    expect(response.status, 401);
  });

  test('subscribeHome 请求体严格：未知字段/非法 afterSeq/非法 epoch/非对象一律 400', () async {
    final h = _Harness();
    final register = await h.presence.registerResident(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
    );
    expect(register.isOk, isTrue);

    final cases = <Object?>[
      <String, Object?>{'spaceIds': ['owner_b']},
      {'afterSeq': -1},
      {'afterSeq': '3'},
      {'afterSeq': 1.5},
      {'epoch': 7},
      {'epoch': ''},
      {'epoch': 'x' * 65},
      null,
      ['owner_b'],
    ];
    for (final body in cases) {
      final response = await h.call(
        'POST',
        _subscribePath('owner_b'),
        principal: _owner,
        body: body,
      );
      expect(response.status, 400, reason: 'body=$body');
    }
    // 空对象/合法游标放行。
    final ok = await h.call(
      'POST',
      _subscribePath('owner_b'),
      principal: _owner,
      body: {'afterSeq': 0, 'epoch': 'w1'},
    );
    expect(ok.status, 200);
    expect((ok.json! as Map<String, Object?>)['spaceId'], 'owner_b');
  });

  test('subscribeHome 权限隔离：他人/陌生人 403，不泄露空间是否存在', () async {
    final h = _Harness();
    final register = await h.presence.registerResident(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
    );
    expect(register.isOk, isTrue);
    final guest = await h.call(
      'POST',
      _subscribePath('owner_b'),
      principal: _guest,
      body: {},
    );
    expect(guest.status, 403);
    final strangerMissing = await h.call(
      'POST',
      _subscribePath('does_not_exist'),
      principal: _stranger,
      body: {},
    );
    expect(strangerMissing.status, 403);
    final unauth = await h.call(
      'POST',
      Routes.worldSpaceEnter.replaceFirst('{spaceId}', 'x'),
      body: {},
    );
    expect(unauth.status, 401);
  });

  test('撤销邀请路由：未认证 401、非主人 404、非法访客 400、空闲/幂等 200', () async {
    final h = _Harness();
    final register = await h.presence.registerResident(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
    );
    expect(register.isOk, isTrue);
    String path(String space, String visitor) =>
        Routes.worldSpaceInvitationRevoke
            .replaceFirst('{spaceId}', space)
            .replaceFirst('{visitorId}', visitor);

    final unauth = await h.call('DELETE', path('owner_b', 'guest1'));
    expect(unauth.status, 401);

    // 非主人（访客/陌生人）一律 404，不泄露是否存在。
    for (final principal in [_guest, _stranger]) {
      final denied = await h.call(
        'DELETE',
        path('owner_b', 'guest1'),
        principal: principal,
      );
      expect(denied.status, 404, reason: 'principal=${principal.accountId}');
    }
    final bad = await h.call(
      'DELETE',
      path('owner_b', 'bad id!'),
      principal: _owner,
    );
    expect(bad.status, 400);

    final idle = await h.call(
      'DELETE',
      path('owner_b', 'guest1'),
      principal: _owner,
    );
    expect(idle.status, 200);
    final idleJson = idle.json! as Map<String, Object?>;
    expect(idleJson['revokedInvitations'], 0);
    expect(idleJson['endedVisitIds'], isEmpty);

    // 发一条邀请再撤销：计数 1，幂等重试为 0。
    final invite = await h.call(
      'POST',
      Routes.worldSpaceInvitations.replaceFirst('{spaceId}', 'owner_b'),
      principal: _owner,
      body: {'visitorId': 'guest1'},
    );
    expect(invite.status, 200);
    final revoked = await h.call(
      'DELETE',
      path('owner_b', 'guest1'),
      principal: _owner,
    );
    expect(revoked.status, 200);
    expect(
      (revoked.json! as Map<String, Object?>)['revokedInvitations'],
      1,
    );
    final again = await h.call(
      'DELETE',
      path('owner_b', 'guest1'),
      principal: _owner,
    );
    expect(
      (again.json! as Map<String, Object?>)['revokedInvitations'],
      0,
    );
  });

  test('enterHome 响应追加 epoch/seq/tServer/frozen，原字段保持', () async {
    final h = _Harness();
    final register = await h.presence.registerResident(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
    );
    expect(register.isOk, isTrue);
    final saved = await h.layouts.save(
      spaceId: 'owner_b',
      expectedVersion: 0,
      style: RoomStyle.seaside,
      rooms: [
        RoomLayout(roomId: 'living', name: '客厅', furniture: const []),
      ],
    );
    expect(saved.isOk, isTrue);
    final entered = await h.call(
      'POST',
      Routes.worldSpaceEnter.replaceFirst('{spaceId}', 'owner_b'),
      principal: _owner,
      body: {'doorId': 'front'},
    );
    expect(entered.status, 200);
    final json = entered.json! as Map<String, Object?>;
    expect(json['layout'], isA<Map<String, Object?>>());
    expect(json['positions'], hasLength(1));
    expect(json['doors'], isA<List<Object?>>());
    expect(json['epoch'], isA<String>());
    expect(json['seq'], isA<int>());
    expect(json['tServer'], isA<int>());
    expect(json['frozen'], isFalse);
    expect(json.containsKey('frozenSince'), isFalse);
  });
}
