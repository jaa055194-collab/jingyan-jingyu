/// R3/W5 交互物状态机（内存装配）：灯/坐/起/拿/放、槽位互斥、落点复验、
/// 幂等回执、租约/心跳/连接代次（controlGen）、human/AI 同一 claim 账本。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/interact_actions.dart';
import 'package:jingyu_host/src/world/interact_service.dart';
import 'package:jingyu_host/src/world/interact_store.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

const _owner = InteractActor(
  kind: 'account',
  id: 'owner_b',
  deviceId: 'owner-phone',
);
const _ownerPc = InteractActor(
  kind: 'account',
  id: 'owner_b',
  deviceId: 'owner-pc',
);
const _guest = InteractActor(
  kind: 'account',
  id: 'guest1',
  deviceId: 'guest-phone',
);
const _ai = InteractActor(kind: 'ai', id: 'ai_study');

class _Event {
  _Event(this.spaceId, this.kind, this.objectId, this.revision, this.claimId, this.reason);
  final String spaceId;
  final String kind;
  final String objectId;
  final int revision;
  final String? claimId;
  final String? reason;
}

class _Machine {
  _Machine() {
    presence = InMemoryPresenceService(clock: clock, policy: policy);
    service = WorldInteractService(
      presence: presence,
      layouts: InMemorySpaceLayoutStore(clock: clock),
      store: store,
      clock: clock,
      policy: policy,
    );
    service.onEvent = ({
      required String spaceId,
      required String kind,
      required String objectId,
      required int objectRevision,
      String? claimId,
      String? reason,
    }) {
      events.add(_Event(spaceId, kind, objectId, objectRevision, claimId, reason));
    };
  }

  final FakeClock clock = FakeClock(DateTime.utc(2026, 12, 20, 12));
  final FakeVisitAccessPolicy policy = FakeVisitAccessPolicy();
  final InMemoryInteractStore store = InMemoryInteractStore();
  late final InMemoryPresenceService presence;
  late final WorldInteractService service;
  final List<_Event> events = <_Event>[];

  Future<void> place(String residentId, String home, String spaceId, double x, double z, {String? cellId = 'ldk'}) async {
    final reg = await presence.registerResident(residentId: residentId, homeSpaceId: home);
    expect(reg.isOk, isTrue, reason: reg.failureOrNull?.message);
    final moved = await presence.move(
      residentId: residentId,
      spaceId: spaceId,
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    expect(moved.isOk, isTrue, reason: moved.failureOrNull?.message);
  }

  Future<String> visit(String visitorId, String hostOwnerId) async {
    policy.befriend(visitorId, hostOwnerId);
    await presence.registerResident(residentId: visitorId, homeSpaceId: 'villa_$visitorId');
    final token = (await presence.grantInvitation(hostOwnerId: hostOwnerId, visitorId: visitorId)).value;
    final visit = await presence.requestVisit(
      visitorId: visitorId,
      hostOwnerId: hostOwnerId,
      location: VisitLocation.indoor,
      invitationToken: token,
    );
    expect(visit.isOk, isTrue, reason: visit.failureOrNull?.message);
    return visit.value.visitId;
  }

  Future<InteractCommandOutcome> cmd(
    InteractActor actor,
    String action,
    String objectId, {
    String? commandId,
    InteractTarget? target,
    int? expected,
    int? layoutVersion,
    String? hostEpoch = 'epoch-1',
    int controlGen = 0,
  }) => service.handleCommand(
    spaceId: 'owner_b',
    actor: actor,
    commandId: commandId ?? 'cmd-${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
    action: action,
    objectId: objectId,
    target: target,
    expectedObjectRevision: expected,
    layoutVersion: layoutVersion,
    hostEpoch: hostEpoch,
    controlGen: controlGen,
  );

  int _seq = 0;
}

void main() {
  late _Machine m;

  setUp(() async {
    m = _Machine();
    // 主人在客厅（LivingArmchair 附近）。
    await m.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    // 家庭 AI 在书房（StudyChair 附近）。
    await m.place('ai_study', 'owner_b', 'owner_b', -5.25, 6.0, cellId: 'study');
  });

  Future<void> ownerMove(double x, double z, {String cellId = 'ldk'}) async {
    final r = await m.presence.move(
      residentId: 'owner_b',
      spaceId: 'owner_b',
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    expect(r.isOk, isTrue);
  }

  group('灯 light.toggle', () {
    test('默认 on → off → on；版本单调；事件 actorId 脱敏为 spaceId', () async {
      final first = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
      expect(first.status, 200);
      expect(first.json['state'], 'off');
      expect(first.json['objectRevision'], 1);
      expect(first.json['phase'], 'completed');
      expect(first.json['layoutVersion'], 1);
      expect(first.json.containsKey('claimId'), isFalse);
      expect(first.json.containsKey('landing'), isFalse);
      expect(first.json['duplicate'], isNull);

      final second = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'l2');
      expect(second.status, 200);
      expect(second.json['state'], 'on');
      expect(second.json['objectRevision'], 2);

      final ev = m.events.where((e) => e.kind == 'object.changed').toList();
      expect(ev, hasLength(2));
      expect(ev.first.objectId, 'light:ldk:ceiling');
      expect(ev.first.revision, 1);
      expect(ev.first.reason, 'light.toggle');
      // 审计写入 presence 事件。
      final audit = await m.presence.events(hostOwnerId: 'owner_b');
      expect(audit.where((e) => e.action == PresenceEventAction.interactAction), hasLength(2));
    });

    test('wrong_room / stale_object_revision / stale_layout / object_not_found / 400', () async {
      await ownerMove(-5.25, 5.0, cellId: 'study');
      // actor 在书房，操作客厅灯 → wrong_room。
      final wrong = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'w1');
      expect(wrong.status, 409);
      expect(wrong.json['reason'], 'wrong_room');

      await ownerMove(0.9, -4.5);
      final ok = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
      expect(ok.status, 200);
      final stale = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'l2', expected: 0);
      expect(stale.status, 409);
      expect(stale.json['reason'], 'stale_object_revision');
      expect(stale.json['objectRevision'], 1);

      final layout = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'l3', layoutVersion: 9);
      expect(layout.status, 409);
      expect(layout.json['reason'], 'stale_layout');
      expect(layout.json['layoutVersion'], 1);

      final missing = await m.cmd(_owner, 'light.toggle', 'furn:SofaPillows', commandId: 'l4');
      expect(missing.status, 404);
      expect(missing.json['reason'], 'object_not_found');

      final badId = await m.cmd(_owner, 'light.toggle', 'bad id', commandId: 'l5');
      expect(badId.status, 400);
      expect(badId.json['error'], 'invalid_argument');

      final badAction = await m.cmd(_owner, 'fly', 'light:ldk:ceiling', commandId: 'l6');
      expect(badAction.status, 400);

      final targetOnSit = await m.cmd(
        _owner,
        'seat.sit',
        'furn:LivingArmchair',
        commandId: 'l7',
        target: const InteractTarget(x: 1, z: 2),
      );
      expect(targetOnSit.status, 400);

      final placeNoTarget = await m.cmd(_owner, 'item.place', 'furn:StudyChair', commandId: 'l8');
      expect(placeNoTarget.status, 400);
    });
  });

  group('seat.sit / seat.stand', () {
    test('坐/起：landing=坐点/站点、presence motion/位置、claim 生命周期、状态版本', () async {
      final sit = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 's1');
      expect(sit.status, 200, reason: '${sit.json}');
      expect(sit.json['state'], 'occupied');
      expect(sit.json['objectRevision'], 1);
      final claimId = sit.json['claimId'];
      expect(claimId, isA<String>());
      final landing = sit.json['landing']! as Map<String, Object?>;
      expect(landing['roomId'], 'ldk');
      expect(landing['x'], closeTo(0.9, 1e-9));
      expect(landing['z'], closeTo(-5.7, 1e-9));

      final seated = (await m.presence.record('owner_b')).value;
      expect(seated.motion, PresenceMotion.sit);
      expect(seated.spaceId, 'owner_b');
      expect(seated.cellId, 'ldk');
      expect(seated.location, VisitLocation.indoor);
      expect(seated.position.x, closeTo(0.9, 1e-9));
      expect(seated.position.z, closeTo(-5.7, 1e-9));

      final claims = await m.store.readActiveClaims(spaceId: 'owner_b');
      expect(claims, hasLength(1));
      expect(claims.single.claimId, claimId);
      expect(claims.single.slotId, '0');
      expect(claims.single.resourceKind, 'seat');
      expect(claims.single.holderId, 'owner_b');
      expect(claims.single.deviceId, 'owner-phone');
      expect(claims.single.leaseExpiresAt, m.clock.now().toUtc().add(const Duration(seconds: 6)));
      expect(claims.single.controlGen, 0);
      expect(claims.single.hostEpoch, 'epoch-1');

      // 已坐：同人新命令 → already_seated。
      final again = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 's2');
      expect(again.status, 409);
      expect(again.json['reason'], 'already_seated');

      // 起身。
      final stand = await m.cmd(_owner, 'seat.stand', 'furn:LivingArmchair', commandId: 's3');
      expect(stand.status, 200, reason: '${stand.json}');
      expect(stand.json['state'], 'available');
      expect(stand.json['objectRevision'], 2);
      final standLanding = stand.json['landing']! as Map<String, Object?>;
      expect(standLanding['roomId'], 'ldk');
      final stood = (await m.presence.record('owner_b')).value;
      expect(stood.motion, PresenceMotion.idle);
      expect(stood.position.x, closeTo((standLanding['x']! as num).toDouble(), 1e-9));
      expect(stood.position.z, closeTo((standLanding['z']! as num).toDouble(), 1e-9));
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);

      final notSeated = await m.cmd(_owner, 'seat.stand', 'furn:LivingArmchair', commandId: 's4');
      expect(notSeated.status, 409);
      expect(notSeated.json['reason'], 'not_seated');

      final seatEvents = m.events.where((e) => e.kind == 'seat.occupied' || e.kind == 'seat.released').toList();
      expect(seatEvents.map((e) => e.kind), ['seat.occupied', 'seat.released']);
      expect(seatEvents.every((e) => e.spaceId == 'owner_b'), isTrue);
    });

    test('访客可坐；被占时另一人 409 seat_occupied；同椅持有中不可坐，坐着不可搬', () async {
      final visitId = await m.visit('guest1', 'owner_b');
      await m.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
      // 访客可坐。
      final guestSit = await m.cmd(_guest, 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
      expect(guestSit.status, 200, reason: '${guestSit.json}');
      // 主人再坐同椅 → seat_occupied。
      final ownerSit = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'o1');
      expect(ownerSit.status, 409);
      expect(ownerSit.json['reason'], 'seat_occupied');
      // 访客不能拿放 → 403 forbidden。
      final guestPick = await m.cmd(_guest, 'item.pick', 'furn:LivingArmchair', commandId: 'g2');
      expect(guestPick.status, 403);
      expect(guestPick.json['reason'], 'forbidden');
      // 家庭 AI 尝试搬走被访客坐着的椅子 → object_in_use。
      await m.place('ai_study', 'owner_b', 'owner_b', 1.8, -4.6);
      final aiPick = await m.cmd(_ai, 'item.pick', 'furn:LivingArmchair', commandId: 'a1');
      expect(aiPick.status, 409);
      expect(aiPick.json['reason'], 'object_in_use');
      // 访客起身后主人可坐。
      final guestStand = await m.cmd(_guest, 'seat.stand', 'furn:LivingArmchair', commandId: 'g3');
      expect(guestStand.status, 200);
      final ownerSit2 = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'o2');
      expect(ownerSit2.status, 200, reason: '${ownerSit2.json}');
      // 结束拜访：claim 释放 + 回执清理（旧命令重放不再返回 duplicate）。
      await m.service.onVisitEnded(spaceId: 'owner_b', visitorId: 'guest1', reason: 'blocked');
      await m.presence.endVisit(visitId, endedReason: 'blocked');
      final replay = await m.cmd(_guest, 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
      expect(replay.status, 403, reason: '旧回执已清理且访客无权');
    });

    test('坐着时同人不可拿同一椅子（object_in_use）；AI 读书持座时玩家抢座被拒、第三人搬椅被拒、AI 起身后玩家可坐', () async {
      // AI 在书房坐 StudyChair。
      final aiSit = await m.cmd(_ai, 'seat.sit', 'furn:StudyChair', commandId: 'ai-sit');
      expect(aiSit.status, 200, reason: '${aiSit.json}');
      // 主人移动到书房（StudyChair 附近）。
      await ownerMove(-5.25, 6.2, cellId: 'study');
      final ownerSit = await m.cmd(_owner, 'seat.sit', 'furn:StudyChair', commandId: 'o-sit');
      expect(ownerSit.status, 409);
      expect(ownerSit.json['reason'], 'seat_occupied');
      // 第三人（访客）搬椅子被拒；同户另一 AI/主人搬也被拒（object_in_use）。
      final ownerPick = await m.cmd(_owner, 'item.pick', 'furn:StudyChair', commandId: 'o-pick');
      expect(ownerPick.status, 409);
      expect(ownerPick.json['reason'], 'object_in_use');
      // AI 起身后玩家可坐。
      final aiStand = await m.cmd(_ai, 'seat.stand', 'furn:StudyChair', commandId: 'ai-stand');
      expect(aiStand.status, 200, reason: '${aiStand.json}');
      final ownerSit2 = await m.cmd(_owner, 'seat.sit', 'furn:StudyChair', commandId: 'o-sit-2');
      expect(ownerSit2.status, 200, reason: '${ownerSit2.json}');
    });

    test('human 与 AI 并发抢同一座椅：恰一成功一 409 seat_occupied，DB 仅一条 active claim', () async {
      await ownerMove(-5.25, 6.2, cellId: 'study');
      final results = await Future.wait([
        m.cmd(_owner, 'seat.sit', 'furn:StudyChair', commandId: 'race-human'),
        m.cmd(_ai, 'seat.sit', 'furn:StudyChair', commandId: 'race-ai'),
      ]);
      final ok = results.where((r) => r.status == 200).toList();
      final failed = results.where((r) => r.status != 200).toList();
      expect(ok, hasLength(1), reason: results.map((r) => '${r.status}:${r.json}').join(' | '));
      expect(failed, hasLength(1));
      expect(failed.single.status, 409);
      expect(failed.single.json['reason'], 'seat_occupied');
      final claims = await m.store.readActiveClaims(spaceId: 'owner_b');
      expect(claims, hasLength(1));
      expect(claims.single.resourceId, 'furn:StudyChair');
      // 重放成功方命令不产生第二条 claim。
      final winnerCmd = ok.single.json['commandId']! as String;
      final winnerActor = winnerCmd == 'race-human' ? _owner : _ai;
      final replay = await m.cmd(winnerActor, 'seat.sit', 'furn:StudyChair', commandId: winnerCmd);
      expect(replay.status, 200);
      expect(replay.json['duplicate'], isTrue);
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), hasLength(1));
    });
  });

  group('item.pick / item.place', () {
    Future<void> ownerToTea(double x, double z) => ownerMove(x, z, cellId: 'tea');

    test('拿起/放下植物：状态/落点/版本/安全位；失败原因且不移动', () async {
      await ownerToTea(3.0, -5.6);
      final pick = await m.cmd(_owner, 'item.pick', 'furn:PlantTea', commandId: 'p1');
      expect(pick.status, 200, reason: '${pick.json}');
      expect(pick.json['state'], 'held');
      expect(pick.json['claimId'], isA<String>());
      expect(pick.json.containsKey('landing'), isFalse);
      final heldClaim = (await m.store.readActiveClaims(spaceId: 'owner_b')).single;
      expect(heldClaim.slotId, '@carry');
      expect(heldClaim.resourceKind, 'item');
      // 持有中：再次 pick → item_held。
      final pickAgain = await m.cmd(_owner, 'item.pick', 'furn:PlantTea', commandId: 'p2');
      expect(pickAgain.status, 409);
      expect(pickAgain.json['reason'], 'item_held');
      // 放置：too_far。
      final tooFar = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p3',
        target: const InteractTarget(x: -5, z: 0.5),
      );
      expect(tooFar.status, 409);
      expect(tooFar.json['reason'], 'too_far');
      // out_of_room：目标贴 tea 西墙（x=2.7 < 2.5+0.3）。
      final out = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p4',
        target: const InteractTarget(x: 2.7, z: -5.0),
      );
      expect(out.status, 409);
      expect(out.json['reason'], 'out_of_room');
      // door_zone_blocked：tea_ldk 门洞占用区内的点。
      final door = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p5',
        target: const InteractTarget(x: 3.0, z: -4.4),
      );
      expect(door.status, 409);
      expect(door.json['reason'], 'door_zone_blocked');
      // 失败不移动物件：仍 held，位置仍为默认位。
      final stillHeld = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:PlantTea');
      expect(stillHeld.state, 'held');
      expect(stillHeld.x, closeTo(3.2, 1e-9));
      // 合法放置。
      final place = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p6',
        target: const InteractTarget(x: 3.6, z: -6.2, yaw: 0.5),
      );
      expect(place.status, 200, reason: '${place.json}');
      expect(place.json['state'], 'placed');
      final landing = place.json['landing']! as Map<String, Object?>;
      expect(landing['roomId'], 'tea');
      expect(landing['x'], closeTo(3.6, 1e-9));
      expect(landing['z'], closeTo(-6.2, 1e-9));
      expect(landing['yaw'], closeTo(0.5, 1e-9));
      final placed = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:PlantTea');
      expect(placed.state, 'placed');
      expect(placed.x, closeTo(3.6, 1e-9));
      expect(placed.z, closeTo(-6.2, 1e-9));
      expect(placed.yaw, closeTo(0.5, 1e-9));
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      // 未持有再放 → not_holding。
      final notHolding = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p7',
        target: const InteractTarget(x: 3.6, z: -6.4),
      );
      expect(notHolding.status, 409);
      expect(notHolding.json['reason'], 'not_holding');
      // 移动后碰撞集更新：新位置附近不再是默认位。
      final snapshot = await m.service.snapshotObjects(spaceId: 'owner_b', viewerId: 'owner_b');
      final obj = snapshot.firstWhere((o) => o['objectId'] == 'furn:PlantTea');
      expect(obj['x'], closeTo(3.6, 1e-9));
      expect(obj['z'], closeTo(-6.2, 1e-9));
    });

    test('家具碰撞 / 物件重叠原因；忽略自身；place 后椅子可坐', () async {
      await ownerToTea(3.0, -5.6);
      final pick = await m.cmd(_owner, 'item.pick', 'furn:PlantTea', commandId: 'p1');
      expect(pick.status, 200, reason: '${pick.json}');
      // 与 TeaChairS 重叠（目标 (5.5,-5.0)；actor 移到附近后 target 距离 1.2m）。
      await ownerToTea(4.3, -5.0);
      final overlap = await m.cmd(
        _owner,
        'item.place',
        'furn:PlantTea',
        commandId: 'p2',
        target: const InteractTarget(x: 5.5, z: -5.0),
      );
      expect(overlap.status, 409);
      expect(overlap.json['reason'], 'object_overlap');

      // 椅子（可坐可搬）在 ldk：搬动后仍可坐；坐着时不可搬。
      await ownerMove(0.9, -4.5);
      final pickChair = await m.cmd(_owner, 'item.pick', 'furn:LivingArmchair', commandId: 'c1');
      expect(pickChair.status, 200, reason: '${pickChair.json}');
      // 持有椅子时不可坐同一椅子。
      final sitHeld = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'c2');
      expect(sitHeld.status, 409);
      expect(sitHeld.json['reason'], 'object_in_use');
      // 放到另一个合法位置。
      final place = await m.cmd(
        _owner,
        'item.place',
        'furn:LivingArmchair',
        commandId: 'c3',
        target: const InteractTarget(x: 0.9, z: -4.2),
      );
      expect(place.status, 200, reason: '${place.json}');
      expect(place.json['state'], 'available');
      // 搬后椅子仍可坐。
      final sit = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'c4');
      expect(sit.status, 200, reason: '${sit.json}');
      // 坐着时尝试搬同一椅子 → object_in_use。
      final pickSeated = await m.cmd(_owner, 'item.pick', 'furn:LivingArmchair', commandId: 'c5');
      expect(pickSeated.status, 409);
      expect(pickSeated.json['reason'], 'object_in_use');
    });

    test('furniture_collision：目标与不可搬家具（Sideboard）外扩 0.3m 相交', () async {
      await m.place('owner_b', 'owner_b', 'owner_b', -5.0, -0.5);
      final pick = await m.cmd(_owner, 'item.pick', 'furn:PlantTea', commandId: 'p1');
      // 主人在 ldk 但 PlantTea 在 tea → wrong_room（不信任客户端跨房搬运）。
      expect(pick.status, 409);
      expect(pick.json['reason'], 'wrong_room');

      // 改搬 ldk 内的可搬物：Stool0（在 ldk，离主人 5m 太远 → 先靠近）。
      final tooFar = await m.cmd(_owner, 'item.pick', 'furn:Stool0', commandId: 'p2');
      expect(tooFar.status, 409);
      expect(tooFar.json['reason'], 'too_far');
      await ownerMove(-9.1, -1.5);
      final pickStool = await m.cmd(_owner, 'item.pick', 'furn:Stool0', commandId: 'p3');
      expect(pickStool.status, 200, reason: '${pickStool.json}');
      await ownerMove(-5.0, -0.5);
      final collision = await m.cmd(
        _owner,
        'item.place',
        'furn:Stool0',
        commandId: 'p4',
        target: const InteractTarget(x: -5.0, z: 0.5),
      );
      expect(collision.status, 409);
      expect(collision.json['reason'], 'furniture_collision');
    });

    test('AI 与主人共享同一可搬物账本；被持有后他人 item.pick → item_held', () async {
      await ownerMove(0.9, -4.5);
      await m.place('ai_study', 'owner_b', 'owner_b', 1.8, -4.6);
      final ownerPick = await m.cmd(_owner, 'item.pick', 'furn:LivingArmchair', commandId: 'o1');
      expect(ownerPick.status, 200, reason: '${ownerPick.json}');
      final aiPick = await m.cmd(_ai, 'item.pick', 'furn:LivingArmchair', commandId: 'a1');
      expect(aiPick.status, 409);
      expect(aiPick.json['reason'], 'item_held');
    });
  });

  group('幂等回执', () {
    test('同 commandId 同 body → duplicate；异 body → command_reused；不同设备独立', () async {
      final first = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'd1');
      expect(first.status, 200);
      expect(first.json['state'], 'off');
      final replay = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'd1');
      expect(replay.status, 200);
      expect(replay.json['duplicate'], isTrue);
      expect(replay.json['state'], 'off');
      expect(replay.json['objectRevision'], 1);
      final before = await m.store.readObjects('owner_b');
      expect(before.single.revision, 1);

      final reused = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'd1', expected: 0);
      expect(reused.status, 409);
      expect(reused.json['reason'], 'command_reused');
      final reused2 = await m.cmd(_owner, 'light.toggle', 'light:tea:ceiling', commandId: 'd1');
      expect(reused2.status, 409);
      expect(reused2.json['reason'], 'command_reused');

      // 同账号不同设备：独立回执（会再切换一次）。
      await ownerMove(0.9, -4.5);
      final other = await m.cmd(_ownerPc, 'light.toggle', 'light:ldk:ceiling', commandId: 'd1');
      expect(other.status, 200);
      expect(other.json['duplicate'], isNull);
      expect(other.json['state'], 'on');
      expect(other.json['objectRevision'], 2);
    });

    test('回执 TTL 10 分钟：tick 清理后同命令重新执行（不再 duplicate）', () async {
      final first = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'ttl1');
      expect(first.status, 200);
      expect(first.json['state'], 'off');
      m.clock.advance(const Duration(minutes: 10, seconds: 1));
      await m.service.tick();
      final replay = await m.cmd(_owner, 'light.toggle', 'light:ldk:ceiling', commandId: 'ttl1');
      expect(replay.status, 200);
      expect(replay.json['duplicate'], isNull);
      expect(replay.json['state'], 'on');
      expect(replay.json['objectRevision'], 2);
    });
  });

  group('租约 / 心跳 / 连接代次（controlGen）', () {
    test('心跳续租；无心跳 6s 后 tick 释放并回站点', () async {
      final sit = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'h1');
      expect(sit.status, 200, reason: '${sit.json}');
      final claimId = sit.json['claimId']! as String;
      // 5s 后 tick：仍持有。
      m.clock.advance(const Duration(seconds: 5));
      await m.service.tick();
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), hasLength(1));
      // 心跳续租到 now+6s。
      final hb = await m.service.heartbeat(
        spaceId: 'owner_b',
        actor: _owner,
        claimIds: [claimId],
      );
      expect(hb.status, 200, reason: '${hb.json}');
      final claims = hb.json['claims']! as List<Object?>;
      expect(claims, hasLength(1));
      final claimJson = claims.single! as Map<String, Object?>;
      expect(claimJson['objectId'], 'furn:LivingArmchair');
      expect(claimJson['objectRevision'], 1);
      expect(claimJson['leaseExpiresAt'], m.clock.now().toUtc().add(const Duration(seconds: 6)).toIso8601String());
      // 3s 后 tick：仍持有（租约到 +6s）。
      m.clock.advance(const Duration(seconds: 3));
      await m.service.tick();
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), hasLength(1));
      // 再过 4s（总计 7s > 6s）tick：释放 + 对象 available rev+1 + 回站点。
      m.clock.advance(const Duration(seconds: 4));
      await m.service.tick();
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      final row = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:LivingArmchair');
      expect(row.state, 'available');
      expect(row.revision, 2);
      final record = (await m.presence.record('owner_b')).value;
      expect(record.motion, PresenceMotion.idle);
      expect(record.position.z, isNot(closeTo(-5.7, 0.01)));
      // 物件事件：seat.released（lease_expired）。
      final released = m.events.where((e) => e.kind == 'seat.released').toList();
      expect(released, hasLength(1));
      expect(released.single.reason, 'lease_expired');
    });

    test('心跳：失效/非本人 claim → 409 claim_expired；缺省续本账号设备全部 claim', () async {
      final sit = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'h1');
      final claimId = sit.json['claimId']! as String;
      final missing = await m.service.heartbeat(
        spaceId: 'owner_b',
        actor: _owner,
        claimIds: ['claim_nope'],
      );
      expect(missing.status, 409);
      expect(missing.json['reason'], 'claim_expired');
      final otherDevice = await m.service.heartbeat(
        spaceId: 'owner_b',
        actor: _ownerPc,
        claimIds: [claimId],
      );
      expect(otherDevice.status, 409);
      expect(otherDevice.json['reason'], 'claim_expired');
      final all = await m.service.heartbeat(spaceId: 'owner_b', actor: _owner);
      expect(all.status, 200);
      expect((all.json['claims']! as List), hasLength(1));
      final none = await m.service.heartbeat(spaceId: 'owner_b', actor: _guest);
      expect(none.status, 200);
      expect(none.json['claims'], isEmpty);
      final emptyIds = await m.service.heartbeat(
        spaceId: 'owner_b',
        actor: _owner,
        claimIds: const <String>[],
      );
      expect(emptyIds.status, 400);
    });

    test('controlGen：旧连接关闭忽略；新连接先撤旧租约；当前代次关闭立即释放并回站点', () async {
      await m.service.onControlOpened(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 1);
      final sit1 = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'g1', controlGen: 1);
      expect(sit1.status, 200, reason: '${sit1.json}');
      final claim1 = (await m.store.readActiveClaims(spaceId: 'owner_b')).single;
      expect(claim1.controlGen, 1);
      // 旧代次关闭（0）→ 0 行生效。
      await m.service.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 0);
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), hasLength(1));
      // 新连接先到（gen2）→ 先撤旧租约（superseded），可重新占座。
      await m.service.onControlOpened(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 2);
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      final row1 = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:LivingArmchair');
      expect(row1.state, 'available');
      final sit2 = await m.cmd(_owner, 'seat.sit', 'furn:LivingArmchair', commandId: 'g2', controlGen: 2);
      expect(sit2.status, 200, reason: '${sit2.json}');
      final claim2 = (await m.store.readActiveClaims(spaceId: 'owner_b')).single;
      expect(claim2.controlGen, 2);
      // 旧连接关闭后到（gen1）不得清新占用。
      await m.service.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 1);
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), hasLength(1));
      // 当前代次关闭：立即释放 + 回站点。
      await m.service.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 2);
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      final row2 = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:LivingArmchair');
      expect(row2.state, 'available');
      expect(row2.revision, row1.revision + 2);
      final record = (await m.presence.record('owner_b')).value;
      expect(record.motion, PresenceMotion.idle);
      expect(record.position.z, isNot(closeTo(-5.7, 0.01)));
      final released = m.events.where((e) => e.kind == 'seat.released').toList();
      expect(released.map((e) => e.reason), contains('disconnected'));
    });

    test('断线：手持物件立即回 safe 位并释放', () async {
      await ownerMove(3.0, -5.6, cellId: 'tea');
      final pick = await m.cmd(_owner, 'item.pick', 'furn:PlantTea', commandId: 'c1');
      expect(pick.status, 200, reason: '${pick.json}');
      await m.service.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone');
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      final row = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:PlantTea');
      expect(row.state, 'placed');
      expect(row.x, closeTo(3.2, 1e-9));
      expect(row.z, closeTo(-7.2, 1e-9));
      final changed = m.events.where((e) => e.kind == 'object.changed').toList();
      expect(changed.map((e) => e.reason), ['item.pick', 'disconnected']);
    });
  });

  group('tick 对账', () {
    test('访客离开房间后 tick 释放座位并回正（holder_left）', () async {
      final visitId = await m.visit('guest1', 'owner_b');
      await m.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
      final sit = await m.cmd(_guest, 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
      expect(sit.status, 200, reason: '${sit.json}');
      // 访客被移到客厅另一角（>1.25m 且仍在室内）。
      await m.presence.move(
        residentId: 'guest1',
        spaceId: 'owner_b',
        position: const Position(-8, 0, -3.5),
        motion: PresenceMotion.walk,
        location: VisitLocation.indoor,
        cellId: 'ldk',
      );
      await m.service.tick();
      expect(await m.store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
      final row = (await m.store.readObjects('owner_b')).singleWhere((r) => r.objectId == 'furn:LivingArmchair');
      expect(row.state, 'available');
      final released = m.events.where((e) => e.kind == 'seat.released').toList();
      expect(released.single.reason, 'holder_left');
      await m.presence.endVisit(visitId);
    });
  });
}
