/// R3/W5（GPT 增量①）：AI 读书 → StudyChair 走同一 claim 账本。
/// 进入 acting 才占座；被占则取消不绕过；结束/取消释放后玩家可坐。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/action_machine.dart';
import 'package:jingyu_host/src/world/action_service.dart';
import 'package:jingyu_host/src/world/interact_service.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interact_store.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

void main() {
  late FakeClock clock;
  late FakeVisitAccessPolicy policy;
  late InMemoryPresenceService presence;
  late InMemoryInteractStore store;
  late WorldInteractService interact;
  late WorldActionService actions;
  late InMemorySpaceLayoutStore layouts;

  const actorAi = InteractActor(kind: 'ai', id: 'ai_study');
  const actorOwner = InteractActor(kind: 'account', id: 'owner_b', deviceId: 'phone');
  const actorOther = InteractActor(kind: 'ai', id: 'ai_other');

  Future<void> place(String residentId, double x, double z, {String cellId = 'foyer'}) async {
    await presence.registerResident(residentId: residentId, homeSpaceId: 'owner_b');
    await presence.move(
      residentId: residentId,
      spaceId: 'owner_b',
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
  }

  Future<InteractCommandOutcome> cmd(
    InteractActor actor,
    String action,
    String objectId, {
    String? commandId,
  }) => interact.handleCommand(
    spaceId: 'owner_b',
    actor: actor,
    commandId: commandId ?? 'cmd-${DateTime.now().microsecondsSinceEpoch}',
    action: action,
    objectId: objectId,
  );

  setUp(() async {
    clock = FakeClock(DateTime.utc(2026, 12, 20, 12));
    policy = FakeVisitAccessPolicy();
    presence = InMemoryPresenceService(clock: clock, policy: policy);
    store = InMemoryInteractStore();
    layouts = InMemorySpaceLayoutStore(clock: clock);
    interact = WorldInteractService(
      presence: presence,
      layouts: layouts,
      store: store,
      clock: clock,
      policy: policy,
    );
    actions = WorldActionService(
      presence: presence,
      layouts: layouts,
      doors: DoorRegistry(clock: clock),
      clock: clock,
      interact: interact,
    );
    // canonical manifest 布局 + 打开 foyer→study 所需的两扇铰链门。
    final manifest = InteriorManifest.canonical;
    final saved = await layouts.save(
      spaceId: 'owner_b',
      expectedVersion: 0,
      style: RoomStyle.modern,
      rooms: [
        for (final id in manifest.roomIds)
          RoomLayout(roomId: id, name: id, furniture: const []),
      ],
      format: SpaceLayoutFormat.manifest,
      manifestVersion: manifest.version,
      manifestSha256: manifest.sha256Hex,
    );
    expect(saved.isOk, isTrue);
    await actions.doors.set(spaceId: 'owner_b', doorId: 'ldk_corridor', open: true);
    await actions.doors.set(spaceId: 'owner_b', doorId: 'study', open: true);
    await place('ai_study', 10.5, -6.0);
    await place('ai_other', -5.25, 6.0, cellId: 'study');
    await place('owner_b', -5.25, 6.2, cellId: 'study');
  });

  test('AI 读书占 StudyChair：玩家抢座被拒、第三人搬椅被拒；结束后释放', () async {
    final intent = AiLifeActivityIntent(
      actionId: 'life:ai_study:reading:${clock.now().millisecondsSinceEpoch}',
      residentId: 'ai_study',
      ownerId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
      windowStart: clock.now().toUtc(),
      windowEnd: clock.now().toUtc().add(const Duration(minutes: 20)),
    );
    final submitted = await actions.submitIntent(intent);
    expect(submitted.isOk, isTrue, reason: submitted.failureOrNull?.message);

    // 推进到 acting（ foyer → gallery → ldk → corridor → study 的行走与对齐）。
    WorldActionSnapshot? snapshot;
    for (var i = 0; i < 240; i++) {
      clock.advance(const Duration(milliseconds: 250));
      await actions.tick();
      snapshot = actions.snapshotFor('ai_study');
      if (snapshot != null && snapshot.state == WorldActionState.acting) break;
    }
    expect(snapshot?.state, WorldActionState.acting,
        reason: '${snapshot?.state}/${snapshot?.reasonCode}');
    // AI 已占 StudyChair（同一 claim 账本）。
    final claims = await store.readActiveClaims(spaceId: 'owner_b');
    expect(claims, hasLength(1));
    expect(claims.single.resourceId, 'furn:StudyChair');
    expect(claims.single.holderId, 'ai_study');
    expect(claims.single.slotId, '0');

    // 玩家抢同一椅子 → seat_occupied；第三人搬椅 → object_in_use。
    final ownerSit = await cmd(actorOwner, 'seat.sit', 'furn:StudyChair', commandId: 'p-sit');
    expect(ownerSit.status, 409);
    expect(ownerSit.json['reason'], 'seat_occupied');
    final otherPick = await cmd(actorOther, 'item.pick', 'furn:StudyChair', commandId: 'p-pick');
    expect(otherPick.status, 409);
    expect(otherPick.json['reason'], 'object_in_use');

    // 取消动作 → 释放，玩家可坐。
    await actions.cancelAction('ai_study', reason: 'test_done');
    await actions.tick();
    expect(await store.readActiveClaims(spaceId: 'owner_b'), isEmpty);
    final ownerSit2 = await cmd(actorOwner, 'seat.sit', 'furn:StudyChair', commandId: 'p-sit-2');
    expect(ownerSit2.status, 200, reason: '${ownerSit2.json}');
  });

  test('座位被占时 AI 不绕过：动作取消（seat_occupied）', () async {
    // 玩家先占 StudyChair。
    final ownerSit = await cmd(actorOwner, 'seat.sit', 'furn:StudyChair', commandId: 'p-sit-first');
    expect(ownerSit.status, 200, reason: '${ownerSit.json}');

    final intent = AiLifeActivityIntent(
      actionId: 'life:ai_study:reading:${clock.now().millisecondsSinceEpoch}',
      residentId: 'ai_study',
      ownerId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
      windowStart: clock.now().toUtc(),
      windowEnd: clock.now().toUtc().add(const Duration(minutes: 20)),
    );
    await actions.submitIntent(intent);
    WorldActionSnapshot? snapshot;
    final ownerClaim = (await store.readActiveClaims(spaceId: 'owner_b')).single.claimId;
    for (var i = 0; i < 240; i++) {
      // 保持玩家占用：心跳续租，否则 6s TTL 后玩家租约自然释放（契约行为）。
      await interact.heartbeat(
        spaceId: 'owner_b',
        actor: actorOwner,
        claimIds: [ownerClaim],
      );
      clock.advance(const Duration(milliseconds: 250));
      await actions.tick();
      snapshot = actions.snapshotFor('ai_study');
      if (snapshot?.state == WorldActionState.cancelled ||
          snapshot?.state == WorldActionState.acting) {
        break;
      }
    }
    expect(snapshot?.state, WorldActionState.cancelled,
        reason: '${snapshot?.state}/${snapshot?.reasonCode}');
    expect(snapshot?.reasonCode, 'seat_occupied');
    // 玩家仍占座（未被抢座）；起身后 AI 可再次申请。
    final claims = await store.readActiveClaims(spaceId: 'owner_b');
    expect(claims, hasLength(1));
    expect(claims.single.holderId, 'owner_b');
    await cmd(actorOwner, 'seat.stand', 'furn:StudyChair', commandId: 'p-stand');
    await actions.submitIntent(intent);
    snapshot = null;
    for (var i = 0; i < 240; i++) {
      clock.advance(const Duration(milliseconds: 250));
      await actions.tick();
      snapshot = actions.snapshotFor('ai_study');
      if (snapshot?.state == WorldActionState.acting) break;
    }
    expect(snapshot?.state, WorldActionState.acting);
    expect((await store.readActiveClaims(spaceId: 'owner_b')).single.holderId, 'ai_study');
  });
}
