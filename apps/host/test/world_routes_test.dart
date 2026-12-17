/// M10 world HTTP 路由契约测试：认证、owner 隔离、版本 CAS、404、门锁、拜访鉴权。
///
/// 直接对 `WorldModule.mount` 声明的路由调用 handler（不经过 dart:io），
/// 通过 `request.principal` 模拟已认证主体。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/avatars.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

const _me = Principal(accountId: 'me', deviceId: 'd1');
const _guest = Principal(accountId: 'guest', deviceId: 'd2');
const _stranger = Principal(accountId: 'stranger', deviceId: 'd3');

// Same owner, different devices: avatar state is per device.
const _mePhone = Principal(accountId: 'me', deviceId: 'phone');
const _mePc = Principal(accountId: 'me', deviceId: 'pc');

class _Harness {
  _Harness() {
    router = Router();
    module = WorldModule(
      layouts: layouts,
      presence: presence,
      avatars: avatars,
      clock: clock,
    );
    module.mount(router);
  }

  final FakeClock clock = FakeClock(DateTime.utc(2026, 11, 16, 12));
  final FakeVisitAccessPolicy policy = FakeVisitAccessPolicy();
  late final InMemorySpaceLayoutStore layouts = InMemorySpaceLayoutStore(
    clock: clock,
  );
  late final InMemoryPresenceService presence = InMemoryPresenceService(
    clock: clock,
    policy: policy,
  );
  late final InMemoryAvatarRegistry avatars = InMemoryAvatarRegistry(
    clock: clock,
  );
  late final WorldModule module;
  late final Router router;

  Future<HostResponse> call(
    String method,
    String path, {
    Principal? principal,
    Object? body,
    Map<String, String> query = const <String, String>{},
  }) async {
    final match = router.match(method, path);
    if (match == null) throw StateError('no route $method $path');
    return match.handler(
      HostRequest(
        method: method,
        path: path,
        query: query,
        principal: principal,
        body: body,
        pathParams: match.pathParams,
      ),
    );
  }
}

String _layoutPath(String spaceId) =>
    Routes.worldSpaceLayout.replaceAll('{spaceId}', spaceId);
String _presencePath(String spaceId) =>
    Routes.worldSpacePresence.replaceAll('{spaceId}', spaceId);
String _invitationsPath(String spaceId) =>
    Routes.worldSpaceInvitations.replaceAll('{spaceId}', spaceId);
String _receptionPath(String spaceId) =>
    Routes.worldSpaceReception.replaceAll('{spaceId}', spaceId);
String _endPath(String visitId) =>
    Routes.worldVisitEnd.replaceAll('{visitId}', visitId);
String _timeoutPath(String visitId) =>
    Routes.worldVisitTimeout.replaceAll('{visitId}', visitId);
String _enablePath(String avatarId) =>
    Routes.worldAvatarEnable.replaceAll('{avatarId}', avatarId);

Map<String, Object?> _layoutBody(
  int expectedVersion, {
  String style = 'seaside',
}) => {
  'expectedVersion': expectedVersion,
  'style': style,
  'rooms': [
    {
      'roomId': 'living',
      'name': 'Living',
      'furniture': [
        {'itemId': 'sofa', 'assetId': 'sofa_01', 'x': 1, 'y': 0, 'z': 2},
      ],
    },
  ],
};

Map<String, Object?> _manifestLayoutBody(
  int expectedVersion, {
  String? sha256,
}) {
  final manifest = InteriorManifest.canonical;
  return {
    'expectedVersion': expectedVersion,
    'style': 'modern',
    'format': 2,
    'manifestSha256': ?sha256,
    'manifestVersion': manifest.version,
    'rooms': [
      for (final id in manifest.roomIds.reversed)
        {
          'roomId': id,
          'name': '客户端名_$id',
          'furniture': const <Object?>[],
          'bounds': const {'minX': -1, 'maxX': 1, 'minZ': -1, 'maxZ': 1},
        },
    ],
  };
}

void main() {
  test('未认证请求一律 401', () async {
    final h = _Harness();
    final cases = <(String, String)>[
      ('GET', _layoutPath('me')),
      ('PUT', _layoutPath('me')),
      ('GET', _presencePath('villa_me')),
      ('POST', Routes.worldVisits),
      ('POST', _endPath('v1')),
      ('POST', _timeoutPath('v1')),
      ('POST', _invitationsPath('me')),
      ('GET', _receptionPath('me')),
      ('PUT', _receptionPath('me')),
      ('GET', Routes.worldAvatars),
      ('POST', Routes.worldAvatars),
      ('POST', _enablePath('av1')),
      ('GET', Routes.worldAvatarActive),
    ];
    for (final (method, path) in cases) {
      final response = await h.call(method, path);
      expect(response.status, 401, reason: '$method $path');
    }
  });

  test('PUT format=2：同摘要 12 区成功；错摘要 409；缺 manifest 身份 400', () async {
    final h = _Harness();
    final missingIdentity = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _manifestLayoutBody(0)..remove('manifestSha256'),
    );
    expect(missingIdentity.status, 400);

    final wrongSha = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _manifestLayoutBody(0, sha256: '0' * 64),
    );
    expect(wrongSha.status, 409);

    final manifest = InteriorManifest.canonical;
    final accepted = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _manifestLayoutBody(0, sha256: manifest.sha256Hex),
    );
    expect(accepted.status, 200);
    final json = accepted.json! as Map<String, Object?>;
    expect(json['format'], 2);
    expect(json['manifestVersion'], manifest.version);
    expect(json['manifestSha256'], manifest.sha256Hex);
    final rooms = json['rooms']! as List<Object?>;
    expect(rooms, hasLength(12));
    final first = rooms.first! as Map<String, Object?>;
    expect(first['roomId'], manifest.roomIds.first);
    expect(first['name'], manifest.rooms[manifest.roomIds.first]!.name);
    expect((first['bounds']! as Map<String, Object?>)['maxX'],
        manifest.rooms[manifest.roomIds.first]!.maxX);
  });

  test('PUT 自己别墅布局：版本 CAS，成功递增 / 过期 conflict', () async {
    final h = _Harness();
    final first = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _layoutBody(0),
    );
    expect(first.status, 200);
    expect((first.json! as Map<String, Object?>)['version'], 1);

    final stale = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _layoutBody(0),
    );
    expect(stale.status, 409);

    final second = await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _layoutBody(1, style: 'modern'),
    );
    expect(second.status, 200);
    expect((second.json! as Map<String, Object?>)['version'], 2);
  });

  test('owner 隔离：不能修改他人别墅布局（404），但可读已知布局', () async {
    final h = _Harness();
    final denied = await h.call(
      'PUT',
      _layoutPath('other'),
      principal: _me,
      body: _layoutBody(0),
    );
    expect(denied.status, 404);

    // 未知空间读取 404。
    final unknown = await h.call('GET', _layoutPath('nope'), principal: _me);
    expect(unknown.status, 404);

    // 自己保存后任意登录用户可按 id 读取（街区共享外景）。
    await h.call(
      'PUT',
      _layoutPath('me'),
      principal: _me,
      body: _layoutBody(0),
    );
    final read = await h.call('GET', _layoutPath('me'), principal: _guest);
    expect(read.status, 200);
    expect((read.json! as Map<String, Object?>)['spaceId'], 'me');
  });

  test('GET presence 返回宿主权威位置快照', () async {
    final h = _Harness();
    await h.presence.registerResident(
      residentId: 'me',
      homeSpaceId: 'villa_me',
    );
    await h.presence.move(
      residentId: 'me',
      spaceId: 'villa_me',
      position: const Position(3, 0, 0),
      motion: PresenceMotion.walk,
    );
    final response = await h.call(
      'GET',
      _presencePath('villa_me'),
      principal: _me,
    );
    expect(response.status, 200);
    final positions =
        (response.json! as Map<String, Object?>)['positions']! as List<Object?>;
    expect(positions, hasLength(1));
  });

  test('门锁：室内无邀请 403；主人发邀请后可进', () async {
    final h = _Harness();
    h.policy.befriend('guest', 'me');
    await h.presence.registerResident(
      residentId: 'guest',
      homeSpaceId: 'villa_guest',
    );
    await h.presence.registerResident(
      residentId: 'me',
      homeSpaceId: 'villa_me',
    );

    final locked = await h.call(
      'POST',
      Routes.worldVisits,
      principal: _guest,
      body: {'hostOwnerId': 'me', 'location': 'indoor'},
    );
    expect(locked.status, 403);

    final invite = await h.call(
      'POST',
      _invitationsPath('me'),
      principal: _me,
      body: {'visitorId': 'guest'},
    );
    expect(invite.status, 200);
    final token = (invite.json! as Map<String, Object?>)['token']! as String;

    final invited = await h.call(
      'POST',
      Routes.worldVisits,
      principal: _guest,
      body: {
        'hostOwnerId': 'me',
        'location': 'indoor',
        'invitationToken': token,
      },
    );
    expect(invited.status, 200);
    expect((invited.json! as Map<String, Object?>)['status'], 'active');
  });

  test('邀请 owner 隔离：不能替他人别院发邀请', () async {
    final h = _Harness();
    final denied = await h.call(
      'POST',
      _invitationsPath('other'),
      principal: _me,
      body: {'visitorId': 'guest'},
    );
    expect(denied.status, 404);
  });

  test('接待开关：默认开；主人 PUT 关闭后 GET 为关，再打开恢复', () async {
    final h = _Harness();
    final initial = await h.call('GET', _receptionPath('me'), principal: _me);
    expect(initial.status, 200);
    expect(
      (initial.json! as Map<String, Object?>)['aiReceivesWhileAbsent'],
      isTrue,
    );
    expect((initial.json! as Map<String, Object?>)['ownerId'], 'me');

    final disabled = await h.call(
      'PUT',
      _receptionPath('me'),
      principal: _me,
      body: {'aiReceivesWhileAbsent': false},
    );
    expect(disabled.status, 200);
    expect(
      (disabled.json! as Map<String, Object?>)['aiReceivesWhileAbsent'],
      isFalse,
    );

    final readBack = await h.call('GET', _receptionPath('me'), principal: _me);
    expect(
      (readBack.json! as Map<String, Object?>)['aiReceivesWhileAbsent'],
      isFalse,
    );

    final enabled = await h.call(
      'PUT',
      _receptionPath('me'),
      principal: _me,
      body: {'aiReceivesWhileAbsent': true},
    );
    expect(
      (enabled.json! as Map<String, Object?>)['aiReceivesWhileAbsent'],
      isTrue,
    );
  });

  test('接待开关 owner 隔离：不能读写他人别院设置（404）', () async {
    final h = _Harness();
    final read = await h.call('GET', _receptionPath('other'), principal: _me);
    expect(read.status, 404);
    final write = await h.call(
      'PUT',
      _receptionPath('other'),
      principal: _me,
      body: {'aiReceivesWhileAbsent': false},
    );
    expect(write.status, 404);
  });

  test('接待开关请求体：缺字段/非布尔/未知字段一律 400', () async {
    final h = _Harness();
    for (final body in <Object?>[
      const <String, Object?>{},
      {'aiReceivesWhileAbsent': 'false'},
      {'aiReceivesWhileAbsent': 0},
      {'aiReceivesWhileAbsent': false, 'visitorId': 'guest'},
    ]) {
      final response = await h.call(
        'PUT',
        _receptionPath('me'),
        principal: _me,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
  });

  test('拜访结束/超时：非参与方 404，访客可结束', () async {
    final h = _Harness();
    h.policy.befriend('guest', 'me');
    await h.presence.registerResident(
      residentId: 'guest',
      homeSpaceId: 'villa_guest',
    );
    await h.presence.registerResident(
      residentId: 'me',
      homeSpaceId: 'villa_me',
    );
    final created = await h.call(
      'POST',
      Routes.worldVisits,
      principal: _guest,
      body: {'hostOwnerId': 'me', 'location': 'yard'},
    );
    expect(created.status, 200);
    final visitId =
        (created.json! as Map<String, Object?>)['visitId']! as String;

    final denied = await h.call(
      'POST',
      _endPath(visitId),
      principal: _stranger,
    );
    expect(denied.status, 404);

    final ended = await h.call('POST', _endPath(visitId), principal: _guest);
    expect(ended.status, 200);
    expect((ended.json! as Map<String, Object?>)['status'], 'ended');

    // 未知拜访 404。
    final missing = await h.call(
      'POST',
      _endPath('missing'),
      principal: _guest,
    );
    expect(missing.status, 404);
  });

  test(
    'avatar creation accepts only kind and stable modelId references',
    () async {
      final h = _Harness();
      for (final body in <Map<String, Object?>>[
        {
          'kind': 'live2d',
          'modelId': 'model_local',
          'paramMap': {'mouthOpen': 'Param'},
        },
        {
          'kind': 'live2d',
          'modelId': 'model_local',
          'modelFile': 'avatar.moc3',
        },
        {'kind': 'live2d', 'modelId': 'model_local', 'unexpected': true},
        // The device must come from the authenticated principal, never the body.
        {'kind': 'live2d', 'modelId': 'model_local', 'deviceId': 'pc'},
        {'kind': 'live2d', 'modelId': '../avatar.moc3'},
        {'kind': 'live2d', 'modelId': 'https://example.test/model'},
      ]) {
        final response = await h.call(
          'POST',
          Routes.worldAvatars,
          principal: _me,
          body: body,
        );
        expect(response.status, 400, reason: '$body');
      }
      final accepted = await h.call(
        'POST',
        Routes.worldAvatars,
        principal: _me,
        body: {'kind': 'live2d', 'modelId': 'local_model-v2'},
      );
      expect(accepted.status, 200);
      expect(
        (accepted.json! as Map<String, Object?>).keys,
        isNot(contains('paramMap')),
      );
      expect(
        (accepted.json! as Map<String, Object?>).keys,
        isNot(contains('modelFile')),
      );
    },
  );

  test('avatars：同一 owner 手机与 PC 各自 active，跨设备不可见', () async {
    final h = _Harness();

    // 手机登记并启用手机形象。
    final phoneCreated = await h.call(
      'POST',
      Routes.worldAvatars,
      principal: _mePhone,
      body: {'kind': 'vrm', 'modelId': 'vrm_phone'},
    );
    expect(phoneCreated.status, 200);
    final phoneId =
        (phoneCreated.json! as Map<String, Object?>)['avatarId']! as String;
    final phoneEnabled = await h.call(
      'POST',
      _enablePath(phoneId),
      principal: _mePhone,
      body: {'expectedRevision': 1},
    );
    expect(phoneEnabled.status, 200);

    // PC 与手机同 owner，但看不到也启用不了手机形象。
    final pcList = await h.call('GET', Routes.worldAvatars, principal: _mePc);
    expect(pcList.status, 200);
    expect(
      (pcList.json! as Map<String, Object?>)['avatars']! as List<Object?>,
      isEmpty,
    );
    final pcForeignEnable = await h.call(
      'POST',
      _enablePath(phoneId),
      principal: _mePc,
      body: {'expectedRevision': 1},
    );
    expect(pcForeignEnable.status, 404);
    final pcActiveBefore = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _mePc,
    );
    expect(pcActiveBefore.status, 404);

    // PC 登记并启用自己的形象，手机 active 不受影响。
    final pcCreated = await h.call(
      'POST',
      Routes.worldAvatars,
      principal: _mePc,
      body: {'kind': 'live2d', 'modelId': 'l2d_pc'},
    );
    expect(pcCreated.status, 200);
    final pcId =
        (pcCreated.json! as Map<String, Object?>)['avatarId']! as String;
    final pcEnabled = await h.call(
      'POST',
      _enablePath(pcId),
      principal: _mePc,
      body: {'expectedRevision': 1},
    );
    expect(pcEnabled.status, 200);

    final phoneActive = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _mePhone,
    );
    expect((phoneActive.json! as Map<String, Object?>)['modelId'], 'vrm_phone');
    final pcActive = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _mePc,
    );
    expect((pcActive.json! as Map<String, Object?>)['modelId'], 'l2d_pc');
  });

  test('avatars：owner 隔离 + 创建/启用/active 广播', () async {
    final h = _Harness();
    final created = await h.call(
      'POST',
      Routes.worldAvatars,
      principal: _me,
      body: {'kind': 'vrm', 'modelId': 'vrm_a'},
    );
    expect(created.status, 200);
    final profile = created.json! as Map<String, Object?>;
    final avatarId = profile['avatarId']! as String;
    expect(profile['profileRev'], 1);

    // 他人不能启用我的形象（404，不泄露存在性）。
    final otherEnable = await h.call(
      'POST',
      _enablePath(avatarId),
      principal: _stranger,
      body: {'expectedRevision': 1},
    );
    expect(otherEnable.status, 404);

    final list = await h.call('GET', Routes.worldAvatars, principal: _me);
    expect(list.status, 200);
    expect(
      (list.json! as Map<String, Object?>)['avatars']! as List<Object?>,
      hasLength(1),
    );

    final enabled = await h.call(
      'POST',
      _enablePath(avatarId),
      principal: _me,
      body: {'expectedRevision': 1},
    );
    expect(enabled.status, 200);
    expect((enabled.json! as Map<String, Object?>)['profileRev'], 2);

    final active = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _me,
    );
    expect(active.status, 200);
    expect((active.json! as Map<String, Object?>)['modelId'], 'vrm_a');

    // 没有启用形象的人 active 返回 404。
    final none = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _stranger,
    );
    expect(none.status, 404);
  });

  String selfPath(String spaceId) =>
      Routes.worldPresenceSelf.replaceAll('{spaceId}', spaceId);

  String disablePath(String avatarId) =>
      Routes.worldAvatarDisable.replaceAll('{avatarId}', avatarId);

  test('形象停用：owner-only、清空 active、省略版本可幂等重试', () async {
    final h = _Harness();
    final created = await h.call(
      'POST',
      Routes.worldAvatars,
      principal: _me,
      body: {'kind': 'vrm', 'modelId': 'vrm_a'},
    );
    expect(created.status, 200);
    final avatarId =
        (created.json! as Map<String, Object?>)['avatarId']! as String;
    final enabled = await h.call(
      'POST',
      _enablePath(avatarId),
      principal: _me,
      body: {'expectedRevision': 1},
    );
    expect(enabled.status, 200);

    // 他人不能停用我的形象（404，不泄露存在性）；未认证 401。
    final other = await h.call(
      'POST',
      disablePath(avatarId),
      principal: _stranger,
      body: {},
    );
    expect(other.status, 404);
    final unauth = await h.call('POST', disablePath(avatarId));
    expect(unauth.status, 401);

    // 省略版本：按当前版本停用，active 被清空。
    final disabled = await h.call(
      'POST',
      disablePath(avatarId),
      principal: _me,
      body: {},
    );
    expect(disabled.status, 200);
    expect((disabled.json! as Map<String, Object?>)['profileRev'], 3);
    final activeAfter = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _me,
    );
    expect(activeAfter.status, 404);

    // 幂等重试：active 仍为空，不新建形象。
    final again = await h.call(
      'POST',
      disablePath(avatarId),
      principal: _me,
      body: {},
    );
    expect(again.status, 200);
    final list = await h.call('GET', Routes.worldAvatars, principal: _me);
    expect(
      (list.json! as Map<String, Object?>)['avatars']! as List<Object?>,
      hasLength(1),
    );
    final stillNone = await h.call(
      'GET',
      Routes.worldAvatarActive,
      principal: _me,
    );
    expect(stillNone.status, 404);

    // 未知字段 400；过期版本 CAS 409。
    final unknown = await h.call(
      'POST',
      disablePath(avatarId),
      principal: _me,
      body: {'expectedRevision': 3, 'unexpected': true},
    );
    expect(unknown.status, 400);
    final stale = await h.call(
      'POST',
      disablePath(avatarId),
      principal: _me,
      body: {'expectedRevision': 1},
    );
    expect(stale.status, 409);
  });

  test('行走意图：受理后返回权威位置与回显 seq', () async {
    final h = _Harness();
    final accepted = await h.call(
      'POST',
      selfPath('street'),
      principal: _me,
      body: {'move': {'dx': 1, 'dz': 0}, 'seq': 7},
    );
    expect(accepted.status, 200);
    final json = accepted.json! as Map<String, Object?>;
    expect(json['seq'], 7);
    expect((json['position']! as Map)['x'], 0);

    // 路由层不推进位置（250ms tick 由模块定时器负责）；未认证 401。
    final unauth = await h.call('POST', selfPath('street'));
    expect(unauth.status, 401);
  });

  test('行走意图：未知字段/越界向量/负 seq 一律 400', () async {
    final h = _Harness();
    final cases = <Object?>[
      {
        'move': {'dx': 1, 'dz': 0},
        'unexpected': true,
      },
      {
        'move': {'dx': 2, 'dz': 0},
      },
      {
        'move': {'dx': 0.5, 'dz': 0},
        'seq': -3,
      },
      {'move': 'left'},
    ];
    for (final body in cases) {
      final response = await h.call(
        'POST',
        selfPath('street'),
        principal: _me,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
  });

  test('行走意图：他人空间无拜访 403，并记 walk.denied', () async {
    final h = _Harness();
    final denied = await h.call(
      'POST',
      selfPath('villa_other'),
      principal: _me,
      body: {'move': {'dx': 1, 'dz': 0}},
    );
    expect(denied.status, 403);
    expect(
      (await h.presence.events(
        hostOwnerId: 'villa_other',
      )).map((event) => event.action),
      contains(PresenceEventAction.walkDenied),
    );
  });

  test('批量 presence：一次合并多空间并按门禁收敛', () async {
    final h = _Harness();
    await h.presence.registerResident(
      residentId: 'me',
      homeSpaceId: 'villa_me',
    );
    await h.presence.move(
      residentId: 'me',
      spaceId: 'street',
      position: const Position(1, 0, 2),
      motion: PresenceMotion.idle,
    );
    final response = await h.call(
      'GET',
      Routes.worldSpacesPresence,
      query: {'ids': 'street,villa_me'},
      principal: _me,
    );
    expect(response.status, 200);
    final positions =
        (response.json! as Map<String, Object?>)['positions']! as List<Object?>;
    expect(positions, hasLength(1));
    expect(
      (positions.single! as Map<String, Object?>)['residentId'],
      'me',
    );

    // ids 非法 400；>13 个空间 400。
    final bad = await h.call(
      'GET',
      Routes.worldSpacesPresence,
      query: {'ids': '..'},
      principal: _me,
    );
    expect(bad.status, 400);
    final tooMany = await h.call(
      'GET',
      Routes.worldSpacesPresence,
      query: {'ids': List.generate(14, (i) => 's$i').join(',')},
      principal: _me,
    );
    expect(tooMany.status, 400);

    // 不可见/未知空间只贡献空列表，不报错、不泄露存在性。
    final quiet = await h.call(
      'GET',
      Routes.worldSpacesPresence,
      query: {'ids': 'villa_unknown'},
      principal: _stranger,
    );
    expect(quiet.status, 200);
    expect(
      ((quiet.json! as Map<String, Object?>)['positions']! as List<Object?>),
      isEmpty,
    );
  });

  test('GET presence 门禁：非访客看不到他人室内记录（路由层口径）', () async {
    final h = _Harness();
    await h.presence.registerResident(
      residentId: 'me',
      homeSpaceId: 'villa_me',
    );
    await h.presence.registerResident(
      residentId: 'guest',
      homeSpaceId: 'villa_guest',
    );
    h.policy.befriend('guest', 'me');
    final token = (await h.presence.grantInvitation(
      hostOwnerId: 'me',
      visitorId: 'guest',
    )).value;
    final visit = await h.presence.requestVisit(
      visitorId: 'guest',
      hostOwnerId: 'me',
      location: VisitLocation.indoor,
      invitationToken: token,
    );
    expect(visit.isOk, isTrue);

    final ownerView = await h.call(
      'GET',
      _presencePath('villa_me'),
      principal: _me,
    );
    expect(
      ((ownerView.json! as Map<String, Object?>)['positions']! as List<Object?>)
          .length,
      2,
    );

    // 主人视角能看到室内访客；未经拜访的第三人（stranger）只看到自己（无）。
    final strangerView = await h.call(
      'GET',
      _presencePath('villa_me'),
      principal: _stranger,
    );
    expect(
      ((strangerView.json! as Map<String, Object?>)['positions']!
          as List<Object?>),
      isEmpty,
    );
  });
}
