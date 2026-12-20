/// R3/W5 交互/心跳/恢复路由的严格请求体与鉴权契约：
/// 未知字段/坏 target/坏 objectId/未知 action/400、未认证 401、object_not_found 404、
/// stale_layout/stale_object_revision 409、heartbeat 白名单、recovery 鉴权。
library;

import 'dart:io';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

const _owner = ownerPhone;
const _guest = guestPhone;

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-routes-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  Future<HostResponse> post(String path, Object? body, {Principal? principal = _owner}) =>
      w.call('POST', path, principal: principal, body: body);

  group('interactions 严格请求体', () {
    const path = '/api/v1/world/spaces/owner_b/interactions';

    test('未知字段/非对象/缺 commandId/坏类型/坏 target/未知 action/坏 objectId 一律 400', () async {
      final cases = <Object?>[
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'unexpected': 1},
        ['not', 'an', 'object'],
        {'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        {'commandId': 1, 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        {'commandId': 'x', 'action': 1, 'objectId': 'light:ldk:ceiling'},
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 1},
        {'commandId': 'x' * 65, 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        {'commandId': '', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        {'commandId': 'x', 'action': 'fly', 'objectId': 'light:ldk:ceiling'},
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'bad id'},
        {'commandId': 'x', 'action': 'seat.sit', 'objectId': 'furn:LivingArmchair', 'target': {'x': 1, 'z': 2}},
        {'commandId': 'x', 'action': 'item.place', 'objectId': 'furn:PlantTea'},
        {'commandId': 'x', 'action': 'item.place', 'objectId': 'furn:PlantTea', 'target': 'left'},
        {'commandId': 'x', 'action': 'item.place', 'objectId': 'furn:PlantTea', 'target': {'x': 'a', 'z': 2}},
        {'commandId': 'x', 'action': 'item.place', 'objectId': 'furn:PlantTea', 'target': {'x': 1, 'z': 2, 'other': 3}},
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'expectedObjectRevision': -1},
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'layoutVersion': -1},
        {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'layoutVersion': 'v1'},
      ];
      for (final body in cases) {
        final response = await post(path, body);
        expect(response.status, 400, reason: '$body');
        expect((response.json! as Map<String, Object?>)['error'], 'invalid_argument');
      }
    });

    test('接待关闭且主人不在：既有访客命令 403 host_absent；开启接待后放行', () async {
      await w.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
      await w.visit('guest1', 'owner_b');
      w.policy.hostPresent = false;
      w.policy.aiReceives = false;
      final denied = await post(
        path,
        {'commandId': 'ha1', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        principal: _guest,
      );
      expect(denied.status, 403);
      expect((denied.json! as Map<String, Object?>)['reason'], 'host_absent');
      w.policy.aiReceives = true;
      final allowed = await post(
        path,
        {'commandId': 'ha2', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'},
        principal: _guest,
      );
      expect(allowed.status, 200, reason: '${allowed.json}');
    });

    test('能力不匹配给稳定 reason：seat.sit 作用于灯 → 400 action_not_supported', () async {
      final response = await post(
        path,
        {'commandId': 'cap1', 'action': 'seat.sit', 'objectId': 'light:ldk:ceiling'},
      );
      expect(response.status, 400);
      expect((response.json! as Map<String, Object?>)['reason'], 'action_not_supported');
    });

    test('未认证 401；object_not_found 404；stale_layout 409；访客 pick/place 403；无拜访 403', () async {
      final unauth = await post(path, {'commandId': 'x', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'}, principal: null);
      expect(unauth.status, 401);

      final missing = await post(path, {'commandId': 'm1', 'action': 'light.toggle', 'objectId': 'furn:SofaPillows'});
      expect(missing.status, 404);
      expect((missing.json! as Map<String, Object?>)['reason'], 'object_not_found');
      expect((missing.json! as Map<String, Object?>)['layoutVersion'], 1);

      final staleLayout = await post(path, {'commandId': 'm2', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'layoutVersion': 99});
      expect(staleLayout.status, 409);
      expect((staleLayout.json! as Map<String, Object?>)['reason'], 'stale_layout');
      expect((staleLayout.json! as Map<String, Object?>)['layoutVersion'], 1);

      final staleRev = await post(path, {'commandId': 'm3', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling', 'expectedObjectRevision': 99});
      expect(staleRev.status, 409);
      expect((staleRev.json! as Map<String, Object?>)['reason'], 'stale_object_revision');
      expect((staleRev.json! as Map<String, Object?>)['objectRevision'], 0);

      await w.visit('guest1', 'owner_b');
      await w.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
      final visitorPick = await post(path, {'commandId': 'v1', 'action': 'item.pick', 'objectId': 'furn:LivingArmchair'}, principal: _guest);
      expect(visitorPick.status, 403);
      expect((visitorPick.json! as Map<String, Object?>)['reason'], 'forbidden');
      final noVisit = await w.call(
        'POST',
        '/api/v1/world/spaces/owner_b/interactions',
        principal: const Principal(accountId: 'stranger', deviceId: 'd'),
        body: {'commandId': 'n1', 'action': 'seat.sit', 'objectId': 'furn:LivingArmchair'},
      );
      expect(noVisit.status, 403);
      expect((noVisit.json! as Map<String, Object?>)['reason'], 'indoor_requires_invitation');
      // 拉黑访客 403 blocked。
      w.policy.block('guest1', 'owner_b');
      final blocked = await post(path, {'commandId': 'v2', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'}, principal: _guest);
      expect(blocked.status, 403);
      expect((blocked.json! as Map<String, Object?>)['reason'], 'blocked');
      // 主人不受影响：灯可切。
      final toggle = await post(path, {'commandId': 'm4', 'action': 'light.toggle', 'objectId': 'light:ldk:ceiling'});
      expect(toggle.status, 200);
      expect((toggle.json! as Map<String, Object?>)['state'], 'off');
      expect((toggle.json! as Map<String, Object?>)['objectRevision'], 1);
    });
  });

  group('heartbeat 白名单与回执', () {
    const path = '/api/v1/world/spaces/owner_b/interactions/heartbeat';

    test('未知字段/空 claimIds/超长/非字符串 400；缺省续租 200；失效 claim 409；未认证 401', () async {
      for (final body in <Object?>[
        {'claimIds': [], 'unexpected': 1},
        {'claimIds': []},
        {'claimIds': List<String>.generate(17, (i) => 'c$i')},
        {'claimIds': [1]},
        ['x'],
      ]) {
        final response = await post(path, body);
        expect(response.status, 400, reason: '$body');
      }
      final unauth = await post(path, {}, principal: null);
      expect(unauth.status, 401);
      final none = await post(path, {});
      expect(none.status, 200);
      expect((none.json! as Map<String, Object?>)['claims'], isEmpty);
      expect((none.json! as Map<String, Object?>)['layoutVersion'], 1);
      final expired = await post(path, {'claimIds': ['claim_missing']});
      expect(expired.status, 409);
      expect((expired.json! as Map<String, Object?>)['reason'], 'claim_expired');
    });
  });

  group('recovery 鉴权与本人信息', () {
    test('未认证 401；无 presence 404；owner 可见本人自宅安全点与 generation/restarted', () async {
      final unauth = await w.call('GET', '/api/v1/world/spaces/owner_b/recovery');
      expect(unauth.status, 401);
      final unknown = await w.call(
        'GET',
        '/api/v1/world/spaces/owner_b/recovery',
        principal: const Principal(accountId: 'stranger', deviceId: 'd'),
      );
      expect(unknown.status, 404);

      await w.module.start();
      await w.module.stop();
      final response = await w.call(
        'GET',
        '/api/v1/world/spaces/owner_b/recovery',
        principal: _owner,
      );
      expect(response.status, 200, reason: '${response.json}');
      final json = response.json! as Map<String, Object?>;
      expect(json['generation'], 1);
      expect(json['restarted'], isTrue);
      expect(json['layoutVersion'], 1);
      final self = json['self']! as Map<String, Object?>;
      expect(self['residentId'], 'owner_b');
      expect(self['spaceId'], 'owner_b');
      expect(self['roomId'], 'foyer');
      expect(json['endedVisitIds'], isEmpty);
      expect(json['journeys'], isEmpty);
    });
  });
}
