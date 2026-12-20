/// R3/W5 FR-37 接待问候门控：主人缺席 + 接待开启时每 visitId 至多一条问候；
/// 持久去重（跨重开）；投递前复核撤权/关系/会话；预算/静默窗由注入端口负责
///（T2 适配器未接线时端口缺席 → 不发送、不写去重标记）。
library;

import 'dart:io';

import 'package:jingyu_host/src/world/visit_greeting.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

class _FakeGreetingPort implements VisitGreetingPort {
  bool canDeliver = true;
  bool deliver = true;
  final List<String> canCalls = <String>[];
  final List<String> deliverCalls = <String>[];

  @override
  Future<bool> canDeliverNow({
    required String hostOwnerId,
    required String visitorId,
    required DateTime now,
  }) async {
    canCalls.add(visitorId);
    return canDeliver;
  }

  @override
  Future<bool> deliverGreeting({
    required String visitId,
    required String hostOwnerId,
    required String visitorId,
    required DateTime now,
  }) async {
    deliverCalls.add(visitId);
    return deliver;
  }
}

const _guest = guestPhone;

void main() {
  late Directory dir;
  late _FakeGreetingPort port;
  late InteractSqliteWorld w;

  Future<void> bootstrap() async {
    await w.place('owner_b', 'owner_b', 'owner_b', 10.5, -6.0, cellId: 'foyer');
    await w.place('guest1', 'villa_guest', 'owner_b', 10.5, -6.0, cellId: 'foyer');
    w.policy.befriend('guest1', 'owner_b');
  }

  Future<HostResponse> requestIndoor() async {
    final token = (await w.presence.grantInvitation(
      hostOwnerId: 'owner_b',
      visitorId: 'guest1',
    ))
        .value;
    return w.call(
      'POST',
      Routes.worldVisits,
      principal: _guest,
      body: {
        'hostOwnerId': 'owner_b',
        'location': 'indoor',
        'invitationToken': token,
      },
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-greeting-');
    port = _FakeGreetingPort();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', greetingPort: port);
    await bootstrap();
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('主人缺席 + 接待开启：受理室内拜访后发一条问候并持久去重（重试/重开不重发）', () async {
    w.policy.hostPresent = false;
    w.policy.aiReceives = true;
    final response = await requestIndoor();
    expect(response.status, 200, reason: '${response.json}');
    final visitId = (response.json! as Map<String, Object?>)['visitId']! as String;
    expect(port.canCalls, ['guest1']);
    expect(port.deliverCalls, [visitId]);
    final row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNotNull);

    // 同一 visit 重试：不再调用端口（持久去重）。
    final visit = (await w.presence.getVisit(visitId)).value;
    expect(await w.module.maybeGreet(visit), isFalse);
    expect(port.deliverCalls, hasLength(1));

    // 重开 DB（模拟重启）+ 新模块：仍不重发。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock, greetingPort: port);
    w.policy.hostPresent = false;
    w.policy.aiReceives = true;
    final reopenedVisit = (await w.presence.getVisit(visitId)).value;
    expect(await w.module.maybeGreet(reopenedVisit), isFalse);
    expect(port.deliverCalls, hasLength(1));
    final row2 = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row2['greeting_sent_at'], row['greeting_sent_at']);
  });

  test('主人在场不问候；接待关闭不问候；端口未接线（无端口）不发送不落标记', () async {
    // 主人在场。
    w.policy.hostPresent = true;
    final present = await requestIndoor();
    expect(present.status, 200);
    expect(port.canCalls, isEmpty);
    expect(port.deliverCalls, isEmpty);

    // 接待关闭。
    w.policy.hostPresent = false;
    w.policy.aiReceives = false;
    final closed = await requestIndoor();
    expect(closed.status, 200);
    expect(port.canCalls, isEmpty);
    expect(port.deliverCalls, isEmpty);

    // 端口缺席（默认装配）：即便条件满足也不发送、不写 greeting_sent_at。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    await bootstrap();
    w.policy.hostPresent = false;
    w.policy.aiReceives = true;
    final noPort = await requestIndoor();
    expect(noPort.status, 200, reason: '${noPort.json}');
    final visitId = (noPort.json! as Map<String, Object?>)['visitId']! as String;
    final row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNull);
  });

  test('端口预算/静默窗未放行：不发送不落标记；放行后可补发', () async {
    w.policy.hostPresent = false;
    w.policy.aiReceives = true;
    port.canDeliver = false;
    final response = await requestIndoor();
    expect(response.status, 200);
    final visitId = (response.json! as Map<String, Object?>)['visitId']! as String;
    expect(port.canCalls, hasLength(1));
    expect(port.deliverCalls, isEmpty);
    var row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNull);

    // 后续（如静默窗结束）放行 → 补发一次。
    port.canDeliver = true;
    final visit = (await w.presence.getVisit(visitId)).value;
    expect(await w.module.maybeGreet(visit), isTrue);
    expect(port.deliverCalls, [visitId]);
    row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNotNull);
  });

  test('发送失败不落去重标记；投递前复核撤权：已结束拜访/被拉黑不发送', () async {
    w.policy.hostPresent = false;
    w.policy.aiReceives = true;
    port.deliver = false;
    final failed = await requestIndoor();
    expect(failed.status, 200);
    final visitId = (failed.json! as Map<String, Object?>)['visitId']! as String;
    expect(port.deliverCalls, [visitId]);
    var row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNull, reason: '投递失败释放去重占位');

    // 发送成功一次 → 标记。
    port.deliver = true;
    final visit = (await w.presence.getVisit(visitId)).value;
    expect(await w.module.maybeGreet(visit), isTrue);
    row = (await w.db.query('SELECT greeting_sent_at FROM world_visits WHERE visit_id = ?', [visitId])).single;
    expect(row['greeting_sent_at'], isNotNull);

    // 新拜访：拉黑后（未问候）不发送。
    await w.presence.endVisit(visitId);
    final second = await requestIndoor();
    expect(second.status, 200);
    final visit2 = (second.json! as Map<String, Object?>)['visitId']! as String;
    await w.presence.endVisit(visit2);
    final ended = (await w.presence.getVisit(visit2)).value;
    final deliversBefore = port.deliverCalls.length;
    expect(await w.module.maybeGreet(ended), isFalse, reason: '已结束拜访不发送');
    expect(port.deliverCalls.length, deliversBefore);

    // 进行中但被拉黑：不发送。
    final third = await requestIndoor();
    expect(third.status, 200);
    final visit3 = (third.json! as Map<String, Object?>)['visitId']! as String;
    w.policy.block('guest1', 'owner_b');
    final live3 = (await w.presence.getVisit(visit3)).value;
    expect(await w.module.maybeGreet(live3), isFalse, reason: '拉黑后不发送');
  });
}
