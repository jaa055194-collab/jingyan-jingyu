/// R3/W5 启动恢复（重启回安全点）与恢复快照：
/// generation+1、active claims 释放(host_restart)、held 物件回 safe 位、
/// 有效拜访保留并回最后合法点/主人安全点、无效拜访结束、行程标记、回执清空、
/// 审计、GET /recovery 只返回本人、再次重启 generation 再 +1。
library;

import 'dart:io';

import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

const _owner = ownerPhone;
const _guest = guestPhone;

Future<void> _saveLayout(InteractSqliteWorld w, String spaceId, {bool manifestBacked = true}) async {
  final manifest = InteriorManifest.canonical;
  if (manifestBacked) {
    final saved = await w.layouts.save(
      spaceId: spaceId,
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
    assert(saved.isOk);
  } else {
    final saved = await w.layouts.save(
      spaceId: spaceId,
      expectedVersion: 0,
      style: RoomStyle.seaside,
      rooms: const [RoomLayout(roomId: 'living', name: '客厅', furniture: [])],
    );
    assert(saved.isOk);
  }
}

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-recovery-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  Future<void> _prepareActiveWorld() async {
    // 主人（默认 manifest 布局，无保存行）在家任意合法室内点 + 持有植物。
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    // 主人在客厅先切灯（wrong_room 校验：灯必须在 ldk）。
    final toggle = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(toggle.status, 200, reason: '${toggle.json}');
    // 访客（legacy 布局家）在主人家书房坐 StudyChair。
    await w.place('guest1', 'villa_guest', 'owner_b', -5.25, 6.0, cellId: 'study');
    await w.visit('guest1', 'owner_b');
    // 主人移到茶室拿起植物（held 物件重启回 safe 位）。
    await w.place('owner_b', 'owner_b', 'owner_b', 3.0, -5.6, cellId: 'tea');
    final pick = await w.command(_owner, 'owner_b', 'item.pick', 'furn:PlantTea', commandId: 'p1');
    expect(pick.status, 200, reason: '${pick.json}');
    final sit = await w.command(_guest, 'owner_b', 'seat.sit', 'furn:StudyChair', commandId: 'g-sit');
    expect(sit.status, 200, reason: '${sit.json}');
    // legacy 居民（legacy 家）也在家；访客自家也是 legacy 布局。
    await w.place('legacy_ai', 'legacy_home', 'legacy_home', 0, 0, cellId: 'living');
    await _saveLayout(w, 'legacy_home', manifestBacked: false);
    await _saveLayout(w, 'villa_guest', manifestBacked: false);
    // 活动行程（roomMove：foyer → study）；打开 foyer→study 所需铰链门。
    await _saveLayout(w, 'owner_b');
    await w.doors.set(spaceId: 'owner_b', doorId: 'ldk_corridor', open: true);
    await w.doors.set(spaceId: 'owner_b', doorId: 'study', open: true);
    await w.presence.move(
      residentId: 'owner_b',
      spaceId: 'owner_b',
      position: const Position(10.5, 0, -6.0),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: 'foyer',
    );
    final journeys = w.services.get<WorldJourneyService>();
    final started = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
    expect(started.value, isNotNull);
  }

  test('重启：claims 全释放、held 物件回 safe 位、有效拜访保留并回主人家安全点、presence 落安全点、回执清空、审计、代次+1；再次重启再 +1', () async {
    await _prepareActiveWorld();
    final beforeClaims = await w.db.query('SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL');
    expect((beforeClaims.single['c'] as int) > 0, isTrue);

    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    await w.module.start();
    await w.module.stop();
    // module.stop 会置 presence/journeys 离线；后续动作前重新上线（模拟新进程运行中）。
    await w.presence.setOnline(true);
    await w.services.get<WorldJourneyService>().setOnline(true);

    // 1) claims 全释放（host_restart）。
    final claims = await w.db.query('SELECT released_at, release_reason FROM world_interaction_leases');
    expect(claims, isNotEmpty);
    for (final claim in claims) {
      expect(claim['released_at'], isNotNull);
      expect(claim['release_reason'], 'host_restart');
    }
    expect((await w.db.query('SELECT COUNT(*) AS c FROM world_interaction_leases WHERE released_at IS NULL')).single['c'], 0);

    // 2) held 物件回 safe 位（默认 manifest 位）；座位 available。
    final plant = (await w.db.query("SELECT state, room_id, x, z FROM world_object_state WHERE object_id = 'furn:PlantTea'")).single;
    expect(plant['state'], 'placed');
    expect(plant['room_id'], 'tea');
    expect(plant['x'], closeTo(3.2, 1e-9));
    expect(plant['z'], closeTo(-7.2, 1e-9));
    final chair = (await w.db.query("SELECT state FROM world_object_state WHERE object_id = 'furn:StudyChair'")).single;
    expect(chair['state'], 'available');

    // 3) 有效拜访保留：guest 未被拉黑、接待允许 → visit 仍 active，presence 落主人家安全点
    //    （foyer 10.5,-6，不在门洞占用区；legacy 家回 (0,0,0.5)）。
    final visit = (await w.db.query("SELECT status, ended_reason, paused_at FROM world_visits WHERE visitor_id = 'guest1'")).single;
    expect(visit['status'], 'active');
    expect(visit['ended_reason'], isNull);
    final guestRecord = (await w.presence.record('guest1')).value;
    expect(guestRecord.spaceId, 'owner_b');
    expect(guestRecord.location, VisitLocation.indoor);
    expect(guestRecord.cellId, 'foyer');
    expect(guestRecord.position.x, closeTo(10.5, 1e-9));
    expect(guestRecord.position.z, closeTo(-6.0, 1e-9));
    expect(guestRecord.motion, PresenceMotion.idle);
    // 主人自宅 foyer 安全点。
    final ownerRecord = (await w.presence.record('owner_b')).value;
    expect(ownerRecord.spaceId, 'owner_b');
    expect(ownerRecord.location, VisitLocation.indoor);
    expect(ownerRecord.cellId, 'foyer');
    expect(ownerRecord.position.x, closeTo(10.5, 1e-9));
    expect(ownerRecord.position.z, closeTo(-6.0, 1e-9));
    // legacy 居民回 legacy 兜底 (0,0,0.5)，location/cellId 清空。
    final legacyRecord = (await w.presence.record('legacy_ai')).value;
    expect(legacyRecord.spaceId, 'legacy_home');
    expect(legacyRecord.position.x, 0);
    expect(legacyRecord.position.y, 0);
    expect(legacyRecord.position.z, 0.5);
    expect(legacyRecord.location, isNull);
    expect(legacyRecord.cellId, isNull);

    // 4) 行程标记 recovered_host_restart；回执清空；审计存在。
    final journey = (await w.db.query('SELECT active, recovery_state FROM world_journeys')).single;
    expect(journey['active'], 0);
    expect(journey['recovery_state'], 'recovered_host_restart');
    expect((await w.db.query('SELECT COUNT(*) AS c FROM world_command_receipts')).single['c'], 0);
    final audit = await w.db.query("SELECT DISTINCT action FROM world_presence_events");
    final actions = audit.map((r) => r['action']).toSet();
    expect(actions, contains('recovery.safe_point'));
    expect(actions, contains('visit.recovered'));
    expect(actions, contains('journey.recovered'));

    // 5) runtime：generation 1 + recovered_at + owner 离线。
    final runtime = await w.runtime.read('owner_b');
    expect(runtime, isNotNull);
    expect(runtime!.generation, 1);
    expect(runtime.recoveredAt, isNotNull);
    expect(runtime.ownerOnline, isFalse);

    // 6) GET /recovery：owner 本人 foyer 安全点 + generation/restarted + journeys（含 roomMove）。
    final recovery = await w.call(
      'GET',
      '/api/v1/world/spaces/owner_b/recovery',
      principal: _owner,
    );
    expect(recovery.status, 200, reason: '${recovery.json}');
    final json = recovery.json! as Map<String, Object?>;
    expect(json['spaceId'], 'owner_b');
    expect(json['generation'], 1);
    expect(json['restarted'], isTrue);
    expect(json['epoch'], w.sync.epoch);
    expect(json['endedVisitIds'], isEmpty);
    final self = json['self']! as Map<String, Object?>;
    expect(self['residentId'], 'owner_b');
    expect(self['spaceId'], 'owner_b');
    expect(self['x'], closeTo(10.5, 1e-9));
    expect(self['z'], closeTo(-6.0, 1e-9));
    expect(self['roomId'], 'foyer');
    final journeys = json['journeys']! as List<Object?>;
    expect(journeys, hasLength(1));
    expect((journeys.single! as Map<String, Object?>)['destinationRoomId'], 'study');

    // 访客查同一空间：允许（有拜访），self 在主人家安全点；陌生无 presence 者 404。
    final guestRecovery = await w.call(
      'GET',
      '/api/v1/world/spaces/owner_b/recovery',
      principal: _guest,
    );
    expect(guestRecovery.status, 200);
    expect((guestRecovery.json! as Map<String, Object?>)['self'] is Map, isTrue);
    final stranger = await w.call(
      'GET',
      '/api/v1/world/spaces/owner_b/recovery',
      principal: const Principal(accountId: 'stranger', deviceId: 'd'),
    );
    expect(stranger.status, 404);
    final unauth = await w.call('GET', '/api/v1/world/spaces/owner_b/recovery');
    expect(unauth.status, 401);

    // 7) 再次重启 generation 再 +1；重启后旧命令不再 duplicate。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    await w.module.start();
    await w.module.stop();
    // module.stop 会置 presence/journeys 离线；后续动作前重新上线（模拟新进程运行中）。
    await w.presence.setOnline(true);
    await w.services.get<WorldJourneyService>().setOnline(true);
    expect((await w.runtime.read('owner_b'))!.generation, 2);
    // 回合法房间再重放（重启恢复回执已清空；foyer 安全点不在 ldk，不可切 ldk 灯）。
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    final replay = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(replay.status, 200);
    expect((replay.json! as Map<String, Object?>)['duplicate'], isNull);
  });

  test('无效拜访（拉黑）在重启时结束 timed_out + ended_reason=host_restart 并回自家安全点', () async {
    await _prepareActiveWorld();
    // 拉黑访客：重启时 visit 无效 → 结束并回访客自家安全点（legacy 家）。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    w.policy.block('guest1', 'owner_b');
    await w.module.start();
    await w.module.stop();
    // module.stop 会置 presence/journeys 离线；后续动作前重新上线（模拟新进程运行中）。
    await w.presence.setOnline(true);
    await w.services.get<WorldJourneyService>().setOnline(true);
    final visit = (await w.db.query("SELECT status, ended_reason FROM world_visits WHERE visitor_id = 'guest1'")).single;
    expect(visit['status'], 'timed_out');
    expect(visit['ended_reason'], 'host_restart');
    final record = (await w.presence.record('guest1')).value;
    expect(record.spaceId, 'villa_guest');
    expect(record.position.z, closeTo(0.5, 1e-9));
    expect(record.location, isNull);
    expect(record.cellId, isNull);
    final audit = await w.db.query(
      "SELECT COUNT(*) AS c FROM world_presence_events WHERE action = 'visit.ended'",
    );
    expect((audit.single['c'] as int) >= 1, isTrue);
  });
}
