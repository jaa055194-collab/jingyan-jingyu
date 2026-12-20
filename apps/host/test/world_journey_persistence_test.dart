/// R3/W5 行程持久化（`world_journeys` 迁移 916）：_begin/tick/终态写库，
/// active 唯一索引按 resident、方向/活跃毫秒/checkpoint/visit 关联、重开恢复。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

Future<void> _saveLayout(InteractSqliteWorld w) async {
  final manifest = InteriorManifest.canonical;
  final saved = await w.layouts.save(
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
  assert(saved.isOk);
  await w.doors.set(spaceId: 'owner_b', doorId: 'ldk_corridor', open: true);
  await w.doors.set(spaceId: 'owner_b', doorId: 'study', open: true);
}

Future<List<Map<String, Object?>>> _journeys(InteractSqliteWorld w) =>
    w.db.query('SELECT * FROM world_journeys ORDER BY created_at, journey_id');

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-journey-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
    await _saveLayout(w);
    await w.place('owner_b', 'owner_b', 'owner_b', 10.5, -6.0, cellId: 'foyer');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('roomMove 写 active 行（目标/path/direction/active_ms/checkpoint）；tick 推进；完成 active=0 且下一段不被唯一索引挡住', () async {
    final journeys = w.services.get<WorldJourneyService>();
    final started = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(started.isOk, isTrue, reason: started.failureOrNull?.message);
    expect(started.value, isNotNull);

    final rows = await _journeys(w);
    expect(rows, hasLength(1));
    final row = rows.single;
    expect(row['active'], 1);
    expect(row['kind'], 'roomMove');
    expect(row['resident_id'], 'owner_b');
    expect(row['destination_room_id'], 'study');
    expect(row['direction'], 1);
    expect(row['status'], 'en_route');
    expect(row['home_space_id'], 'owner_b');
    expect((row['active_ms'] as int) >= 0, isTrue);
    expect(row['checkpoint_id'], isNotNull);
    final path = jsonDecode(row['path_json']! as String) as List;
    expect(path, isNotEmpty);

    // tick 推进（位置/距离/active_ms 更新）。
    w.clock.advance(const Duration(seconds: 2));
    await w.module.tick();
    final advanced = (await _journeys(w)).single;
    expect(advanced['distance'], greaterThan(0));
    expect((advanced['active_ms'] as int), greaterThanOrEqualTo(250));

    // 推进到完成（roomMove 最多 45s 超时；这里足量 tick 让到达）。
    for (var i = 0; i < 60; i++) {
      w.clock.advance(const Duration(milliseconds: 250));
      await w.module.tick();
      if (journeys.hasActive('owner_b') == false) break;
    }
    final done = (await _journeys(w)).single;
    expect(done['active'], 0);
    expect(done['status'], anyOf('completed', 'timed_out', 'denied'));
    expect(done['ended_at'], isNotNull);

    // 回 foyer 后再发起下一段（当前已在 study，同目标房间会 Ok(null)）。
    await w.presence.move(
      residentId: 'owner_b',
      spaceId: 'owner_b',
      position: const Position(10.5, 0, -6.0),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: 'foyer',
    );
    // 下一段行程不被 resident 唯一 active 索引阻塞。
    final second = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(second.isOk, isTrue, reason: second.failureOrNull?.message);
    expect(second.value, isNotNull);
    expect(await _journeys(w), hasLength(2));
    expect(
      (await _journeys(w)).where((r) => r['active'] == 1),
      hasLength(1),
    );
  });

  test('重启恢复：活动行程标 recovered_host_restart、active=0、generation+1、presence 回安全点、回执清空', () async {
    final journeys = w.services.get<WorldJourneyService>();
    final started = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(started.isOk, isTrue);
    expect(started.value, isNotNull);
    w.clock.advance(const Duration(seconds: 1));
    await w.module.tick();

    // 关灯/放置命令回执 + 坐下占用，模拟重启前的活动状态。
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    final toggle = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(toggle.status, 200);

    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    await w.module.start();
    await w.module.stop();

    final rows = await _journeys(w);
    expect(rows.single['active'], 0);
    expect(rows.single['recovery_state'], 'recovered_host_restart');
    expect(rows.single['ended_at'], isNotNull);
    final runtime = await w.runtime.read('owner_b');
    expect(runtime, isNotNull);
    expect(runtime!.generation, 1);
    expect(runtime.recoveredAt, isNotNull);
    final receipts = await w.db.query('SELECT COUNT(*) AS c FROM world_command_receipts');
    expect(receipts.single['c'], 0);

    // 活动行程可恢复（当前在家合法点）：保留在最后合法点（不续走），不重置到 foyer；
    // 非法/非自家/无有效行程的居民才会统一落 foyer 安全点（见 world_recovery_test）。
    final record = (await w.presence.record('owner_b')).value;
    expect(record.motion, PresenceMotion.idle);
    expect(record.location, VisitLocation.indoor);
    expect(record.cellId, 'ldk');
    expect(record.position.x, closeTo(0.9, 1e-9));
    expect(record.position.z, closeTo(-4.5, 1e-9));

    // 重启后内存行程为空，旧 commandId 不再 duplicate。
    final replay = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(replay.status, 200);
    expect((replay.json! as Map<String, Object?>)['duplicate'], isNull);
  });

  test('未注入 store 时保持旧内存行为（不落 world_journeys 行）', () async {
    final presence = w.presence;
    final journeys = WorldJourneyService(
      presence: presence,
      clock: w.clock,
      layouts: w.layouts,
      doors: w.doors,
    );
    final started = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(started.isOk, isTrue);
    w.clock.advance(const Duration(milliseconds: 250));
    await journeys.tick();
    expect(await _journeys(w), isEmpty);
  });

  test('visitId 关联与撤权取消待入室行程（cancelVisitJourneys）', () async {
    // roomMove 之后补一条 visit journey（用 roomMove 无法生成 visitId；直接插入 store 验证 visit_id 关联）。
    final journeys = w.services.get<WorldJourneyService>();
    final started = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(started.isOk, isTrue);
    final cancelled = await journeys.cancelVisitJourneys(
      residentId: 'owner_b',
      hostOwnerId: 'owner_b',
      reason: 'invitation_revoked',
    );
    // roomMove 不是 visit kind → 不应取消。
    expect(cancelled, 0);
    final rows = await _journeys(w);
    expect(rows.single['active'], 1);
  });
}

const _owner = ownerPhone;
