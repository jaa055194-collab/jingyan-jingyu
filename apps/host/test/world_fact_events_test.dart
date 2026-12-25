/// PR-2C-2：世界动作回执进入 organism_events，五态证据、恢复与纯重放。
///
/// 使用真实 SQLite + defaultMigrationPlan + 真实 owner/AI 直连授权；世界状态机
/// 使用真实 W3/W4/W5 服务。覆盖裁决的五条合入阻断用例。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/context/world_action_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_commitment_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/world_action_projection.dart';
import 'package:jingyu_host/src/ai/organism/world_fact_events.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/config.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/action_machine.dart';
import 'package:jingyu_host/src/world/action_service.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interact_service.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/journey_store.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/runtime_store.dart';
import 'package:jingyu_host/src/world/sqlite_interact_store.dart';
import 'package:jingyu_host/src/world/world_recovery_service.dart';
import 'package:test/test.dart';

const _owner = 'world-org-owner';
const _ai = 'world-org-ai';
const _profile = 'world-org-profile';
const _otherOwner = 'world-org-other-owner';
const _otherAi = 'world-org-other-ai';
const _otherProfile = 'world-org-other-profile';

Future<void> _seedAccount(Database db, String id, String kind) => db.execute(
  'INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
  [id, id, kind, kind == 'ai' ? null : 'fixture'],
);

Future<void> _seedInstance(
  Database db, {
  String owner = _owner,
  String ai = _ai,
  String profile = _profile,
}) async {
  await _seedAccount(db, owner, 'human');
  await _seedAccount(db, ai, 'ai');
  await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [ai, owner]);
  await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [profile, ai]);
}

Future<int> _openGrant(
  Database db,
  FakeClock clock, {
  String owner = _owner,
  String profile = _profile,
  int expectedRevision = 0,
}) async {
  final opened = await OwnerAiDirectConsent(
    database: db,
    clock: clock,
  ).open(
    ownerId: owner,
    aiProfileId: profile,
    expectedRevision: expectedRevision,
  );
  expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
  return opened.value['revision']! as int;
}

WorldFactEventRecorder _recorder(
  Database db,
  FakeClock clock, {
  OrganismCommitmentSwitch config = OrganismCommitmentSwitch.shadow,
}) => WorldFactEventRecorder(
  database: db,
  clock: clock,
  config: config,
  grantActiveInTx:
      (tx, {required String ownerId, required String aiProfileId}) async =>
          await OwnerAiDirectConsent.resolveForAiInTx(
            tx,
            ownerAccountId: ownerId,
            aiProfileId: aiProfileId,
          ) !=
          null,
);

WorldActionEvidenceEvent _actionEvent(
  String actionId,
  String state, {
  DateTime? at,
  String activity = 'reading',
  String? reason,
}) => WorldActionEvidenceEvent.action(
  actionId: actionId,
  actorId: _ai,
  state: state,
  occurredAt: at ?? DateTime.utc(2026, 12, 24, 12),
  payload: <String, Object?>{
    'activity': activity,
    'reason': ?reason,
  },
);

final class _WorldHarness {
  _WorldHarness(this.db, this.clock, this.recorder)
    : presence = InMemoryPresenceService(clock: clock),
      layouts = InMemorySpaceLayoutStore(clock: clock),
      doors = DoorRegistry(clock: clock) {
    interact = WorldInteractService(
      presence: presence,
      layouts: layouts,
      store: SqliteInteractStore(database: db),
      clock: clock,
      worldActionEventRecorder: recorder.recordEventIfAbsent,
      worldActionEventRecorderInTx: recorder.recordEventIfAbsentInTx,
    );
    actions = WorldActionService(
      presence: presence,
      layouts: layouts,
      doors: doors,
      clock: clock,
      interact: interact,
      worldActionEventRecorder: recorder.recordEvent,
    );
    journeys = WorldJourneyService(
      presence: presence,
      clock: clock,
      layouts: layouts,
      doors: doors,
      store: SqliteJourneyStore(database: db),
      worldActionEventRecorder: recorder.recordEvent,
    );
    recovery = WorldRecoveryService(
      database: db,
      presence: presence,
      runtime: InMemorySpaceRuntimeStore(),
      clock: clock,
      worldActionRecoveryRecorder: recorder.reconcileNonTerminalInTx,
    );
  }

  final SqliteDatabase db;
  final FakeClock clock;
  final WorldFactEventRecorder recorder;
  final InMemoryPresenceService presence;
  final InMemorySpaceLayoutStore layouts;
  final DoorRegistry doors;
  late final WorldInteractService interact;
  late final WorldActionService actions;
  late WorldJourneyService journeys;
  late final WorldRecoveryService recovery;

  /// 重启后进程内行程为空；模拟新进程重新构造 W3 服务（presence 保持已恢复安全点）。
  void restartJourneys() {
    journeys = WorldJourneyService(
      presence: presence,
      clock: clock,
      layouts: layouts,
      doors: doors,
      store: SqliteJourneyStore(database: db),
      worldActionEventRecorder: recorder.recordEvent,
    );
  }

  Future<void> saveLayout() async {
    final manifest = InteriorManifest.canonical;
    final saved = await layouts.save(
      spaceId: _owner,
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
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
    await openDoors();
  }

  Future<void> openDoors() async {
    for (final door in InteriorManifest.canonical.doors.values) {
      if (door.isHinged) {
        await doors.set(spaceId: _owner, doorId: door.id, open: true);
      }
    }
  }

  Future<void> placeAi(
    double x,
    double z, {
    String cellId = 'foyer',
  }) async {
    await presence.registerResident(residentId: _ai, homeSpaceId: _owner);
    final moved = await presence.move(
      residentId: _ai,
      spaceId: _owner,
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    expect(moved.isOk, isTrue, reason: moved.failureOrNull?.message);
  }

  AiLifeActivityIntent intent({
    String actionId = 'life:world-org-ai:reading:1',
    String activity = 'reading',
    Duration duration = const Duration(minutes: 20),
  }) => AiLifeActivityIntent(
    actionId: actionId,
    residentId: _ai,
    ownerId: _owner,
    homeSpaceId: _owner,
    activity: activity,
    windowStart: clock.now().toUtc(),
    windowEnd: clock.now().toUtc().add(duration),
    fromRoomId: 'foyer',
  );
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('world-facts-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    clock = FakeClock(DateTime.utc(2026, 12, 24, 12));
    await _seedInstance(db);
    await _seedInstance(
      db,
      owner: _otherOwner,
      ai: _otherAi,
      profile: _otherProfile,
    );
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  OrganismEventStore eventStore([Database? database]) => OrganismEventStore(
    database: database ?? db,
    clock: clock,
  );

  Future<List<OrganismEvent>> events({
    String owner = _owner,
    String profile = _profile,
    String? stableSourceId,
  }) => eventStore().listEvents(
    ownerId: owner,
    aiProfileId: profile,
    sourceDomain: 'world',
    stableSourceId: stableSourceId,
  );

  WorldActionProjection projection([
    OrganismCommitmentSwitch? config,
    Database? database,
  ]) => WorldActionProjection(
    database: database ?? db,
    clock: clock,
    config:
        config ?? OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile'),
  );

  test('五态按固定 revision 折叠；乱序不回退，重复回执幂等', () async {
    await _openGrant(db, clock);
    final recorder = _recorder(db, clock);
    const id = 'life:world-org-ai:reading:five-states';
    for (final state in const [
      WorldActionEvidenceState.planned,
      WorldActionEvidenceState.inProgress,
      WorldActionEvidenceState.resultUnknown,
      WorldActionEvidenceState.failed,
      WorldActionEvidenceState.completed,
    ]) {
      await recorder.recordEvent(_actionEvent(id, state));
    }
    var recorded = await events(stableSourceId: 'action:$id');
    expect(recorded.map((event) => event.sourceRevision), [1, 2, 3, 4, 5]);
    expect(recorded.map((event) => event.instanceSeq), [1, 2, 3, 4, 5]);
    expect(recorded.map((event) => event.kind), [
      'world.action.planned',
      'world.action.in_progress',
      'world.action.result_unknown',
      'world.action.failed',
      'world.action.completed',
    ]);
    expect(recorded.last.evidenceLevel, 'host_receipt');
    expect(recorded.take(4).every((e) => e.evidenceLevel == 'host_decision'), isTrue);
    expect(recorded.every((e) => e.audience == 'owner_private'), isTrue);

    // 同键同内容只返回既有行；事件到达顺序不是业务修订顺序。
    await recorder.recordEvent(_actionEvent(id, WorldActionEvidenceState.completed));
    await recorder.recordEvent(_actionEvent(id, WorldActionEvidenceState.planned));
    recorded = await events(stableSourceId: 'action:$id');
    expect(recorded, hasLength(5), reason: '同键同内容幂等，迟到旧修订不新增也不覆盖');
    await expectLater(
      recorder.recordEvent(
        _actionEvent(
          id,
          WorldActionEvidenceState.failed,
          activity: 'different-content',
        ),
      ),
      throwsA(isA<StateError>()),
      reason: '同键异内容必须拒绝，事务内调用方据此回滚业务事务',
    );
    final facts = replayWorldActionFacts(recorded.reversed);
    expect(facts, hasLength(1));
    expect(facts.single.state, WorldActionEvidenceState.completed);
    expect(facts.single.sourceRevision, 5);
    expect(facts.single.isAuthoritativeCompletion, isTrue);

    final other = replayWorldActionFacts([
      ...recorded,
      ...await events(stableSourceId: 'action:missing'),
    ], currentAuthEpoch: recorded.first.authEpoch + 1);
    expect(other, isEmpty, reason: '旧授权代次不得进入当前可用投影');
  });

  test('独立开关、访客与其他账号隔离；环境变量默认 off', () async {
    await _openGrant(db, clock);
    final event = _actionEvent('switch-test', WorldActionEvidenceState.planned);
    for (final raw in const ['off', 'invalid', 'pilot:other:instance']) {
      await _recorder(
        db,
        clock,
        config: OrganismCommitmentSwitch.parse(raw),
      ).recordEvent(event);
    }
    expect(await events(), isEmpty);

    await _recorder(db, clock).recordEvent(
      WorldActionEvidenceEvent.interact(
        actorId: 'visitor-without-ai-profile',
        deviceKey: 'phone',
        commandId: 'visitor-command',
        state: WorldActionEvidenceState.completed,
        occurredAt: clock.now(),
        payload: const {'interaction': 'light.toggle'},
      ),
    );
    await _recorder(db, clock).recordEvent(
      _actionEvent('other-action', WorldActionEvidenceState.completed),
    );
    await _recorder(db, clock).recordEvent(
      WorldActionEvidenceEvent.action(
        actionId: 'other-ai-action',
        actorId: _otherAi,
        state: WorldActionEvidenceState.completed,
        occurredAt: clock.now(),
        payload: const {'activity': 'reading'},
      ),
    );
    expect(await events(), hasLength(1));
    expect(await events(owner: _otherOwner, profile: _otherProfile), isEmpty,
        reason: '其他 AI 没有自己的直连授权，且不会混入本 AI 历史');

    final config = HostConfig.fromEnvironment(const {
      'JINGYU_ORGANISM_LIFE_PROJECTION': 'shadow',
      'JINGYU_ORGANISM_WORLD_PROJECTION': 'pilot:world-org-owner:world-org-profile',
    });
    expect(config.organismWorldProjection, 'pilot:world-org-owner:world-org-profile');
    expect(config.organismLifeProjection, 'shadow');
    expect(HostConfig.fromEnvironment(const {}).organismWorldProjection, isNull);
    expect(OrganismCommitmentSwitch.parse(null).mode, OrganismCommitmentMode.off);
  });

  test('阻断①：W5 成功回执后的 presence 失败并补偿，最终没有 completed', () async {
    await _openGrant(db, clock);
    final world = _WorldHarness(db, clock, _recorder(db, clock));
    await world.saveLayout();
    await world.placeAi(-5.25, 6.0, cellId: 'study');
    await world.presence.setOnline(false);
    final outcome = await world.interact.handleCommand(
      spaceId: _owner,
      actor: const InteractActor(kind: 'ai', id: _ai),
      commandId: 'seat-compensated',
      action: 'seat.sit',
      objectId: 'furn:StudyChair',
      actionId: 'parent-action',
    );
    expect(outcome.status, 503, reason: '${outcome.json}');
    const stable = 'interact:world-org-ai::seat-compensated';
    final recorded = await events(stableSourceId: stable);
    expect(recorded.map((event) => event.sourceRevision), containsAll([1, 2, 4]));
    expect(recorded.where((event) => event.sourceRevision == 5), isEmpty);
    expect(recorded.singleWhere((event) => event.sourceRevision == 4).payload['reason'],
        'presence_failed');
    expect(replayWorldActionFacts(recorded).single.isAuthoritativeCompletion, isFalse);
    expect(await db.query('SELECT * FROM world_command_receipts'), isEmpty);
  });

  test('W5 无后置步骤事务内完成；同名命令跨设备不碰撞', () async {
    await _openGrant(db, clock);
    final world = _WorldHarness(db, clock, _recorder(db, clock));
    await world.saveLayout();
    await world.placeAi(0.9, -4.5, cellId: 'ldk');
    for (final device in const ['phone', 'desktop']) {
      final outcome = await world.interact.handleCommand(
        spaceId: _owner,
        actor: InteractActor(kind: 'ai', id: _ai, deviceId: device),
        commandId: 'same-command',
        action: 'light.toggle',
        objectId: 'light:ldk:ceiling',
      );
      expect(outcome.status, 200, reason: '${outcome.json}');
      final recorded = await events(
        stableSourceId: 'interact:world-org-ai:$device:same-command',
      );
      expect(recorded.map((event) => event.sourceRevision), [1, 5]);
      expect(recorded.last.evidenceLevel, 'host_receipt');
    }
    // 重启/TTL 清掉回执后同 commandId 重试：同修订同稳定载荷幂等，不改变业务结果。
    await db.execute(
      "DELETE FROM world_command_receipts WHERE account_id=? AND device_id='phone' "
      "AND command_id='same-command'",
      [_ai],
    );
    clock.advance(const Duration(seconds: 1));
    final retry = await world.interact.handleCommand(
      spaceId: _owner,
      actor: const InteractActor(kind: 'ai', id: _ai, deviceId: 'phone'),
      commandId: 'same-command',
      action: 'light.toggle',
      objectId: 'light:ldk:ceiling',
    );
    expect(retry.status, 200, reason: '${retry.json}');
    expect(
      await events(stableSourceId: 'interact:world-org-ai:phone:same-command'),
      hasLength(2),
    );
  });

  test('阻断②④：W4 重启 unknown 后权威完成仅一次；W5 占座 cause 指向父动作', () async {
    await _openGrant(db, clock);
    final world = _WorldHarness(db, clock, _recorder(db, clock));
    await world.saveLayout();
    await world.placeAi(10.5, -6.0);
    final intent = world.intent();
    expect((await world.actions.submitIntent(intent)).isOk, isTrue);
    var snapshot = world.actions.snapshotFor(_ai);
    for (var i = 0; i < 240 && snapshot?.state != WorldActionState.acting; i++) {
      clock.advance(const Duration(milliseconds: 250));
      await world.actions.tick();
      snapshot = world.actions.snapshotFor(_ai);
    }
    expect(snapshot?.state, WorldActionState.acting, reason: '${snapshot?.state}/${snapshot?.reasonCode}');
    final actionStable = 'action:${intent.actionId}';
    final seatStable = 'interact:world-org-ai::w4:seat:${intent.actionId}';
    final seat = await events(stableSourceId: seatStable);
    expect(seat.where((event) => event.sourceRevision == 5), hasLength(1));
    expect(seat.last.causeId, actionStable);
    expect(replayWorldActionFacts(await events(stableSourceId: actionStable)).single.state,
        WorldActionEvidenceState.inProgress);

    await world.recovery.recoverOnStart();
    var actionEvents = await events(stableSourceId: actionStable);
    expect(actionEvents.where((event) => event.sourceRevision == 3), hasLength(1));
    expect(replayWorldActionFacts(actionEvents).single.state,
        WorldActionEvidenceState.resultUnknown);

    // 旧进程的权威完成可以迟到补全 unknown；重复 tick/恢复均不重复、不倒退。
    for (var i = 0; i < 4 && world.actions.snapshotFor(_ai)?.state != WorldActionState.completed; i++) {
      clock.advance(const Duration(minutes: 5));
      await world.actions.tick();
    }
    expect(world.actions.snapshotFor(_ai)?.state, WorldActionState.completed);
    await world.actions.tick();
    await world.recovery.recoverOnStart();
    actionEvents = await events(stableSourceId: actionStable);
    expect(actionEvents.where((event) => event.sourceRevision == 5), hasLength(1));
    expect(actionEvents.where((event) => event.sourceRevision == 3), hasLength(1));
    expect(replayWorldActionFacts(actionEvents).single.state,
        WorldActionEvidenceState.completed);
  });

  test('阻断③：W3 关门、超时与重启均不能声称到达；实际到达才可 completed', () async {
    await _openGrant(db, clock);
    final world = _WorldHarness(db, clock, _recorder(db, clock));
    await world.saveLayout();
    await world.placeAi(10.5, -6.0);

    Future<WorldJourney> start() async {
      final result = await world.journeys.startRoomMove(
        residentId: _ai,
        homeSpaceId: _owner,
        activity: 'reading',
      );
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      return result.value! as WorldJourney;
    }

    Future<List<OrganismEvent>> journeyEvents(String id) =>
        events(stableSourceId: 'journey:$id');

    final blocked = await start();
    await world.doors.set(spaceId: _owner, doorId: 'study', open: false);
    for (var i = 0; i < 180 && world.journeys.hasActive(_ai); i++) {
      clock.advance(const Duration(milliseconds: 250));
      await world.journeys.tick();
    }
    expect(world.journeys.current(_ai)?.status, JourneyStatus.denied);
    final blockedEvents = await journeyEvents(blocked.journeyId);
    expect(replayWorldActionFacts(blockedEvents).single.state,
        WorldActionEvidenceState.failed);
    expect(replayWorldActionFacts(blockedEvents).single.isAuthoritativeCompletion, isFalse);

    await world.openDoors();
    await world.placeAi(10.5, -6.0);
    final timedOut = await start();
    await world.presence.setOnline(false);
    for (var i = 0; i < 180; i++) {
      clock.advance(const Duration(milliseconds: 250));
      await world.journeys.tick();
    }
    await world.presence.setOnline(true);
    clock.advance(const Duration(milliseconds: 250));
    await world.journeys.tick();
    expect(world.journeys.current(_ai)?.status, JourneyStatus.timedOut);
    expect(replayWorldActionFacts(await journeyEvents(timedOut.journeyId)).single.state,
        WorldActionEvidenceState.failed);

    await world.placeAi(10.5, -6.0);
    final restarted = await start();
    clock.advance(const Duration(milliseconds: 250));
    await world.journeys.tick();
    await world.recovery.recoverOnStart();
    expect(replayWorldActionFacts(await journeyEvents(restarted.journeyId)).single.state,
        WorldActionEvidenceState.resultUnknown);
    world.restartJourneys();

    // 新服务/新行程：只有 presence 已确认到达目标房间才写 authoritative completed。
    await world.placeAi(10.5, -6.0);
    final arrived = await start();
    for (var i = 0; i < 180 && world.journeys.hasActive(_ai); i++) {
      clock.advance(const Duration(milliseconds: 250));
      await world.journeys.tick();
    }
    expect(world.journeys.current(_ai)?.status, JourneyStatus.completed);
    final arrivedFacts = replayWorldActionFacts(await journeyEvents(arrived.journeyId));
    expect(arrivedFacts.single.state, WorldActionEvidenceState.completed);
    expect(arrivedFacts.single.payload['actualRoomId'], 'study');
    final unknownBefore = (await events()).where((e) => e.sourceRevision == 3).length;
    await world.recovery.recoverOnStart();
    expect((await events()).where((e) => e.sourceRevision == 3).length, unknownBefore,
        reason: '已确认 completed 不得因后续重启倒退');
  });

  test('阻断⑤：撤权、删源、切号、旧备份恢复均不复活；重放零外部写入', () async {
    await _openGrant(db, clock);
    final recorder = _recorder(db, clock);
    await recorder.recordEvent(_actionEvent('revoke-source', WorldActionEvidenceState.completed));
    final reader = projection();
    expect(await reader.project(ownerId: _owner, aiProfileId: _profile), hasLength(1));
    expect(
      await reader.project(ownerId: _otherOwner, aiProfileId: _otherProfile),
      isEmpty,
      reason: '切号不读取本实例事件',
    );

    Future<Map<String, int>> tableCounts() async => {
      for (final table in const [
        'organism_events',
        'world_journeys',
        'world_command_receipts',
        'world_object_state',
        'world_presence',
        'messages',
      ])
        table: (await db.query('SELECT COUNT(*) AS c FROM $table')).single['c']! as int,
    };
    final beforeReplay = await tableCounts();
    replayWorldActionFacts(await events());
    await reader.project(ownerId: _owner, aiProfileId: _profile);
    expect(await tableCounts(), beforeReplay,
        reason: '重放零模型/消息/工具/计费/世界写入；此处数据库行数完全不变');

    final revoked = await OwnerAiDirectConsent(database: db, clock: clock).revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: 1,
    );
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    expect(await reader.project(ownerId: _owner, aiProfileId: _profile), isEmpty);
    await recorder.recordEvent(_actionEvent('after-revoke', WorldActionEvidenceState.completed));
    expect(await events(stableSourceId: 'action:after-revoke'), isEmpty);

    await _openGrant(db, clock, expectedRevision: 2);
    expect(await reader.project(ownerId: _owner, aiProfileId: _profile), isEmpty,
        reason: '新授权代次不复活旧事实');
    expect(
      replayWorldActionFacts(
        await events(),
        deletedSourceIds: const {'action:revoke-source'},
      ),
      isEmpty,
      reason: '删源后的稳定来源 ID 被显式排除',
    );
    await db.execute('DELETE FROM ai_profile WHERE id=?', [_profile]);
    expect(await reader.project(ownerId: _owner, aiProfileId: _profile), isEmpty);

    // restored 是删除前旧快照：事件和有效授权仍在；live 的 owner 删除水位重放后，
    // 可用投影仍必须为空。
    final restored = await SqliteDatabase.open(':memory:', migrations: defaultMigrationPlan());
    addTearDown(restored.close);
    await _seedInstance(restored);
    await _openGrant(restored, clock);
    await _recorder(restored, clock).recordEvent(
      _actionEvent('old-backup-fact', WorldActionEvidenceState.completed),
    );
    final live = await SqliteDatabase.open(':memory:', migrations: defaultMigrationPlan());
    addTearDown(live.close);
    await _seedAccount(live, _owner, 'human');
    await live.transaction((tx) async {
      await DeleteWatermarkStore(database: live, clock: clock).advanceInTx(
        tx,
        ownerId: _owner,
        scopeKey: 'account',
        kind: DeleteWatermarkKind.owner,
        sequence: clock.now().millisecondsSinceEpoch + 1000,
      );
    });
    await replayDeleteWatermarks(live: live, restored: restored);
    expect(
      await projection(null, restored).project(ownerId: _owner, aiProfileId: _profile),
      isEmpty,
      reason: '旧备份中的事件和授权不得绕过删除水位复活',
    );
  });
}
