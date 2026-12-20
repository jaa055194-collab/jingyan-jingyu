/// R3/W5 拜访/邀请/接待加固：邀请一次性/过期/撤销、拜访超时、拉黑即时撤权、
/// 30s 重连窗（暂停/恢复/不延长/末连接）、容量 4 原子准入与原地升级、接待在场。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/database_visit_access_policy.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_doors.dart';
import 'package:jingyu_host/src/world/sqlite_interact_store.dart';
import 'package:jingyu_host/src/world/runtime_store.dart';
import 'package:jingyu_host/src/world/sqlite_presence_service.dart';
import 'package:jingyu_host/src/world/sqlite_reception_settings_store.dart';
import 'package:jingyu_host/src/world/sqlite_space_layout_store.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';
import 'world_presence_service_contract.dart';

const _owner = ownerPhone;

Future<void> _placeAll(InteractSqliteWorld w) async {
  await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
  await w.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
}

List<Frame> _framesOf(InteractCaptureSink sink, String accountId) => [
  for (final d in sink.delivered)
    if (d.accountId == accountId) d.frame,
];

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-visit-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('邀请一次性/过期/撤销：invitation_used / invitation_expired / invitation_revoked（403 reason 透传）', () async {
    await w.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
    w.policy.befriend('guest1', 'owner_b');
    Future<HostResponse> requestIndoor(String token) => w.call(
      'POST',
      Routes.worldVisits,
      principal: guestPhone,
      body: {'hostOwnerId': 'owner_b', 'location': 'indoor', 'invitationToken': token},
    );
    Future<String> grant() async => (await w.presence.grantInvitation(hostOwnerId: 'owner_b', visitorId: 'guest1')).value;

    // 一次性：消费成功后同一 token 被拒 invitation_used。
    final token1 = await grant();
    final first = await requestIndoor(token1);
    expect(first.status, 200, reason: '${first.json}');
    final visitId = (first.json! as Map<String, Object?>)['visitId']! as String;
    await w.presence.endVisit(visitId);
    final reused = await requestIndoor(token1);
    expect(reused.status, 403);
    expect((reused.json! as Map<String, Object?>)['reason'], 'invitation_used');
    final reuseService = await w.presence.requestVisit(
      visitorId: 'guest1',
      hostOwnerId: 'owner_b',
      location: VisitLocation.indoor,
      invitationToken: token1,
    );
    expect(reuseService.failureOrNull?.message, 'invitation_used');

    // 撤销：旧 token invitation_revoked。
    final token2 = await grant();
    await w.presence.revokeInvitations(hostOwnerId: 'owner_b', visitorId: 'guest1');
    final revoked = await requestIndoor(token2);
    expect(revoked.status, 403);
    expect((revoked.json! as Map<String, Object?>)['reason'], 'invitation_revoked');

    // 过期：25h 后 invitation_expired。
    final token3 = await grant();
    w.clock.advance(const Duration(hours: 25));
    final expired = await requestIndoor(token3);
    expect(expired.status, 403);
    expect((expired.json! as Map<String, Object?>)['reason'], 'invitation_expired');
  });

  test('拜访超时：timed_out + ended_reason=visit_expired；访客回家、claim 释放、终止帧；容量释放', () async {
    await _placeAll(w);
    await w.visit('guest1', 'owner_b');
    await w.enter(_owner, 'owner_b');
    final entered = await w.enter(guestPhone, 'owner_b');
    expect(entered.status, 200, reason: '${entered.json}');
    final sit = await w.command(guestPhone, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g-sit');
    expect(sit.status, 200, reason: '${sit.json}');
    final guestFramesBefore = _framesOf(w.sink, 'guest1').length;

    w.clock.advance(const Duration(hours: 3));
    await w.module.tick();

    final row = (await w.db.query(
      "SELECT status, ended_reason, ended_at FROM world_visits WHERE visitor_id = 'guest1'",
    )).single;
    expect(row['status'], 'timed_out');
    expect(row['ended_reason'], 'visit_expired');
    expect(row['ended_at'], isNotNull);
    // 访客回家、claim 释放、座位恢复。
    final record = (await w.presence.record('guest1')).value;
    expect(record.spaceId, 'villa_guest');
    expect(await w.db.query("SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL"), hasLength(1));
    expect((await w.db.query("SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL")).single['c'], 0);
    final chair = (await w.db.query("SELECT state FROM world_object_state WHERE object_id = 'furn:LivingArmchair'")).single;
    expect(chair['state'], 'available');
    // 终止帧：visit.ended(visit_timed_out) + revoked(reason visit_timed_out)。
    final newFrames = _framesOf(w.sink, 'guest1').sublist(guestFramesBefore);
    final endedEvent = newFrames.whereType<WorldEventFrame>().where((e) => e.kind == 'visit.ended').toList();
    expect(endedEvent, isNotEmpty);
    expect(endedEvent.first.reason, WorldRevokeReason.visitTimedOut);
    final revoked = newFrames.whereType<WorldSnapshotFrame>().where((f) => f.revoked).toList();
    expect(revoked, isNotEmpty);
    expect(revoked.last.reason, WorldRevokeReason.visitTimedOut);
    // 审计含 visit.timeout_home。
    final audit = await w.presence.events(hostOwnerId: 'owner_b');
    expect(audit.map((e) => e.action), contains(PresenceEventAction.visitTimeoutHome));
  });

  test('拉黑即时撤权：tick 结束拜访（ended_reason=blocked）、释放 claim、终止帧 reason=blocked、入口 fail-closed', () async {
    await _placeAll(w);
    await w.visit('guest1', 'owner_b');
    await w.enter(_owner, 'owner_b');
    final entered = await w.enter(guestPhone, 'owner_b');
    expect(entered.status, 200);
    final sit = await w.command(guestPhone, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g-sit');
    expect(sit.status, 200, reason: '${sit.json}');
    final guestFramesBefore = _framesOf(w.sink, 'guest1').length;

    w.policy.block('guest1', 'owner_b');
    // 入口立即 fail-closed：enterHome / interactions。
    final deniedEnter = await w.enter(guestPhone, 'owner_b');
    expect(deniedEnter.status, 403);
    expect((deniedEnter.json! as Map<String, Object?>)['reason'], 'blocked');
    final deniedCmd = await w.command(guestPhone, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'g-light');
    expect(deniedCmd.status, 403);
    expect((deniedCmd.json! as Map<String, Object?>)['reason'], 'blocked');

    await w.module.tick();
    final row = (await w.db.query(
      "SELECT status, ended_reason FROM world_visits WHERE visitor_id = 'guest1'",
    )).single;
    expect(row['status'], 'ended');
    expect(row['ended_reason'], 'blocked');
    expect((await w.db.query('SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL')).single['c'], 0);
    expect((await w.presence.record('guest1')).value.spaceId, 'villa_guest');
    final newFrames = _framesOf(w.sink, 'guest1').sublist(guestFramesBefore);
    final endedEvent = newFrames.whereType<WorldEventFrame>().where((e) => e.kind == 'visit.ended').toList();
    expect(endedEvent.first.reason, WorldRevokeReason.blocked);
    final revoked = newFrames.whereType<WorldSnapshotFrame>().where((f) => f.revoked).toList();
    expect(revoked.last.reason, WorldRevokeReason.blocked);
  });

  test('30s 重连窗：断线即暂停（撤订阅/隐藏/释放 claim）、重入同 visitId 恢复；超时结算；重试不延长；末连接才暂停', () async {
    await _placeAll(w);
    final visitId = await w.visit('guest1', 'owner_b');
    await w.enter(_owner, 'owner_b');
    final entered = await w.enter(guestPhone, 'owner_b');
    expect(entered.status, 200);
    final sit = await w.command(guestPhone, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g-sit');
    expect(sit.status, 200, reason: '${sit.json}');

    // 两个设备：关掉一个不暂停；关掉最后一个才暂停。
    final genPhone = w.sync.onConnectionOpened(accountId: 'guest1', deviceId: 'guest-phone');
    final genPc = w.sync.onConnectionOpened(accountId: 'guest1', deviceId: 'guest-pc');
    await w.sync.pendingConnectionTasks;
    w.sync.onConnectionClosed(accountId: 'guest1', deviceId: 'guest-phone', controlGen: genPhone);
    await w.sync.pendingConnectionTasks;
    var row = (await w.db.query("SELECT paused_at, paused_until FROM world_visits WHERE visit_id = ?", [visitId])).single;
    expect(row['paused_at'], isNull, reason: '还有另一设备在线，不暂停');
    expect(await w.presence.activeVisitInSpace(visitorId: 'guest1', spaceId: 'owner_b'), isNotNull);
    // 座位仍在（phone 的 claim 释放后，pc 未占座；其余状态恢复）。
    expect((await w.db.query('SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL')).single['c'], 0);
    expect((await w.presence.record('guest1')).value.spaceId, 'owner_b');

    // 关闭最后一个设备 → 暂停 30s。
    w.sync.onConnectionClosed(accountId: 'guest1', deviceId: 'guest-pc', controlGen: genPc);
    await w.sync.pendingConnectionTasks;
    row = (await w.db.query("SELECT status, paused_at, paused_until FROM world_visits WHERE visit_id = ?", [visitId])).single;
    expect(row['status'], 'active');
    expect(row['paused_at'], isNotNull);
    expect(row['paused_until'], isNotNull);
    final pausedUntil = DateTime.parse(row['paused_until']! as String);
    expect(pausedUntil.difference(w.clock.now().toUtc()), const Duration(seconds: 30));
    // 暂停期间：隐藏（访客回自家）、不授予访问。
    expect((await w.presence.record('guest1')).value.spaceId, 'villa_guest');
    expect(await w.presence.activeVisitInSpace(visitorId: 'guest1', spaceId: 'owner_b'), isNull);
    final deniedDuringPause = await w.enter(guestPhone, 'owner_b');
    expect(deniedDuringPause.status, 403);

    // 重试不延长窗口：再次关闭不改变 paused_until。
    w.clock.advance(const Duration(seconds: 5));
    await w.presence.pauseVisitsForDisconnect(
      visitorId: 'guest1',
      now: w.clock.now().toUtc(),
      pauseWindow: const Duration(seconds: 30),
    );
    final row2 = (await w.db.query("SELECT paused_until FROM world_visits WHERE visit_id = ?", [visitId])).single;
    expect(row2['paused_until'], row['paused_until']);

    // 重连（新连接代次）→ enterHome 恢复原会话：同 visitId、回原位置、可再次占座。
    final genPhone2 = w.sync.onConnectionOpened(accountId: 'guest1', deviceId: 'guest-phone');
    await w.sync.pendingConnectionTasks;
    final reentered = await w.enter(guestPhone, 'owner_b');
    expect(reentered.status, 200, reason: '${reentered.json}');
    final resumedRow = (await w.db.query("SELECT status, paused_at, paused_until FROM world_visits WHERE visit_id = ?", [visitId])).single;
    expect(resumedRow['status'], 'active');
    expect(resumedRow['paused_at'], isNull);
    expect(resumedRow['paused_until'], isNull);
    final activeVisits = await w.presence.activeVisits('owner_b');
    expect(activeVisits.where((v) => v.visitId == visitId), hasLength(1));
    expect(activeVisits, hasLength(1), reason: '重入不多占名额');
    expect((await w.presence.record('guest1')).value.spaceId, 'owner_b');
    final sitAgain = await w.command(guestPhone, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g-sit2');
    expect(sitAgain.status, 200, reason: '${sitAgain.json}');

    // 再次断线，窗口过后 tick 结算 timed_out + disconnect_timeout，容量释放。
    w.sync.onConnectionClosed(accountId: 'guest1', deviceId: 'guest-phone', controlGen: genPhone2);
    await w.sync.pendingConnectionTasks;
    w.clock.advance(const Duration(seconds: 31));
    await w.module.tick();
    final ended = (await w.db.query("SELECT status, ended_reason FROM world_visits WHERE visit_id = ?", [visitId])).single;
    expect(ended['status'], 'timed_out');
    expect(ended['ended_reason'], 'disconnect_timeout');
    expect(await w.presence.activeVisits('owner_b'), isEmpty);
    expect((await w.db.query('SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL')).single['c'], 0);
    final expiredEnter = await w.enter(guestPhone, 'owner_b');
    expect(expiredEnter.status, 403);
  });

  test('访客容量 4 原子准入：3 人在场 + 2 新并发只进 1；小院原位升级不多占；满员时同访客重试不多占', () async {
    await w.place('owner_b', 'owner_b', 'owner_b', 10.5, -6.0, cellId: 'foyer');
    w.policy.befriend('guest1', 'owner_b');
    for (var i = 1; i <= 6; i++) {
      await w.place('g$i', 'villa_g$i', 'owner_b', 10.5, -6.0, cellId: 'foyer');
      w.policy.befriend('g$i', 'owner_b');
    }
    Future<Result<VisitSession>> yard(String visitor) => w.presence.requestVisit(
      visitorId: visitor,
      hostOwnerId: 'owner_b',
      location: VisitLocation.yard,
    );
    for (final g in ['g1', 'g2', 'g3']) {
      expect((await yard(g)).isOk, isTrue);
    }
    final results = await Future.wait([yard('g4'), yard('g5')]);
    expect(results.where((r) => r.isOk), hasLength(1), reason: '3 人在场 + 2 新只进 1');
    expect(results.where((r) => r.isErr), hasLength(1));
    expect(results.where((r) => r.isErr).single.failureOrNull?.code, FailureCode.conflict);
    expect(await w.presence.activeVisits('owner_b'), hasLength(4));

    // 小院原位升级：g1（yard）→ indoor 用邀请，不占新名额（仍 4 个）。
    final token = (await w.presence.grantInvitation(hostOwnerId: 'owner_b', visitorId: 'g1')).value;
    final upgraded = await w.presence.requestVisit(
      visitorId: 'g1',
      hostOwnerId: 'owner_b',
      location: VisitLocation.indoor,
      invitationToken: token,
    );
    expect(upgraded.isOk, isTrue, reason: upgraded.failureOrNull?.message);
    expect(upgraded.value.location, VisitLocation.indoor);
    expect(await w.presence.activeVisits('owner_b'), hasLength(4));

    // 满员时同一访客重试（同层级）不多占（重试刚成功的那位）。
    final winner = results[0].isOk ? 'g4' : 'g5';
    final retry = await yard(winner);
    expect(retry.isOk, isTrue, reason: retry.failureOrNull?.message);
    expect(await w.presence.activeVisits('owner_b'), hasLength(4));
    // 新访客被拒（容量）。
    final g6 = await yard('g6');
    expect(g6.isErr, isTrue);
    expect(g6.failureOrNull?.code, FailureCode.conflict);
  });

  group('接待：主人在场（world_space_runtime + TTL）与 aiReceivesWhileAbsent', () {
    late Directory d;
    late SqliteDatabase db;
    late FakeClock clock;
    late DatabaseVisitAccessPolicy policy;
    late SqlitePresenceService presence;
    late WorldModule module;
    late WorldSyncService sync;
    late Router router;
    late SqliteReceptionSettingsStore reception;

    const pOwner = Principal(accountId: 'owner_b', deviceId: 'owner-phone');
    const pGuest = Principal(accountId: 'guest1', deviceId: 'guest-phone');

    Future<void> addHuman(String id) => db.execute(
      "INSERT INTO account VALUES (?,?,'human',0,0,'h',0,0)",
      [id, id],
    );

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

    setUp(() async {
      d = await Directory.systemTemp.createTemp('w5-reception-');
      db = await SqliteDatabase.open(
        '${d.path}/host.sqlite',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          friendshipMigration,
          ...worldMigrations,
        ],
      );
      clock = FakeClock(DateTime.utc(2026, 12, 20, 12));
      policy = DatabaseVisitAccessPolicy(database: db, clock: clock);
      presence = SqlitePresenceService(
        database: db,
        clock: clock,
        policy: policy,
      );
      reception = SqliteReceptionSettingsStore(database: db, clock: clock);
      final layouts = SqliteSpaceLayoutStore(database: db, clock: clock);
      final doors = SqliteDoorRegistry(database: db, clock: clock);
      module = WorldModule(
        layouts: layouts,
        presence: presence,
        doors: doors,
        runtime: SqliteSpaceRuntimeStore(database: db),
        interactStore: SqliteInteractStore(database: db),
        policy: policy,
        database: db,
        reception: reception,
        clock: clock,
      );
      final services = HostServices();
      await module.configure(services);
      sync = services.get<WorldSyncService>();
      sync.attachSink(InteractCaptureSink());
      router = Router();
      module.mount(router);
      await addHuman('owner_b');
      await addHuman('guest1');
      await db.execute("INSERT INTO friendships VALUES ('guest1','owner_b',0)");
      for (final id in ['owner_b', 'guest1']) {
        await presence.registerResident(
          residentId: id,
          homeSpaceId: id == 'owner_b' ? 'owner_b' : 'villa_guest',
        );
      }
    });

    tearDown(() async {
      await module.stop();
      await db.close();
      await d.delete(recursive: true);
    });

    Future<HostResponse> visitIndoor() async {
      final token = (await presence.grantInvitation(
        hostOwnerId: 'owner_b',
        visitorId: 'guest1',
      ))
          .value;
      return call(
        'POST',
        Routes.worldVisits,
        principal: pGuest,
        body: {
          'hostOwnerId': 'owner_b',
          'location': 'indoor',
          'invitationToken': token,
        },
      );
    }

    test('无 runtime 行保持旧近似；主人连接打开/关闭驱动在线状态', () async {
      expect(await policy.isHostPresent('owner_b'), isTrue, reason: '无 runtime 行 → 旧行为');
      final gen = sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
      await sync.pendingConnectionTasks;
      expect(await policy.isHostPresent('owner_b'), isTrue);
      sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: gen);
      await sync.pendingConnectionTasks;
      expect(await policy.isHostPresent('owner_b'), isFalse);

      // 主人不在 + aiReceivesWhileAbsent=false → 拒绝 host_absent（403 reason）。
      await reception.set(ownerId: 'owner_b', aiReceivesWhileAbsent: false);
      final denied = await visitIndoor();
      expect(denied.status, 403);
      expect((denied.json! as Map<String, Object?>)['reason'], 'host_absent');
      // 打开开关 → AI 接待允许。
      await reception.set(ownerId: 'owner_b', aiReceivesWhileAbsent: true);
      final allowed = await visitIndoor();
      expect(allowed.status, 200, reason: '${allowed.json}');
    });

    test('主人在线 TTL：last_seen 超窗视为不在；tick 节流刷新后恢复在场', () async {
      await reception.set(ownerId: 'owner_b', aiReceivesWhileAbsent: false);
      final gen = sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
      await sync.pendingConnectionTasks;
      expect(await policy.isHostPresent('owner_b'), isTrue);
      clock.advance(const Duration(seconds: 61));
      expect(await policy.isHostPresent('owner_b'), isFalse, reason: '超过 60s TTL');
      final denied = await visitIndoor();
      expect(denied.status, 403);
      expect((denied.json! as Map<String, Object?>)['reason'], 'host_absent');
      // tick 节流刷新在线主人 last_seen（连接仍在）。
      await module.tick();
      expect(await policy.isHostPresent('owner_b'), isTrue);
      final allowed = await visitIndoor();
      expect(allowed.status, 200, reason: '${allowed.json}');
      sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: gen);
      await sync.pendingConnectionTasks;
    });

    test('owner 未打开连接但 runtime 行存在且 owner_online=0 → 视为不在场', () async {
      final gen = sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
      await sync.pendingConnectionTasks;
      sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: gen);
      await sync.pendingConnectionTasks;
      expect(await policy.isHostPresent('owner_b'), isFalse);
      await reception.set(ownerId: 'owner_b', aiReceivesWhileAbsent: false);
      final denied = await visitIndoor();
      expect(denied.status, 403);
      expect((denied.json! as Map<String, Object?>)['reason'], 'host_absent');
    });
  });
}
