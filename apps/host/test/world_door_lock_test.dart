/// R3/W5 真实锁门：owner 才能锁/解锁，locked 持久化、重开保持、不可被
/// open/toggle 打开、不可穿越（W4 roomMove / `/world/actions` room）、CAS、非 owner 403。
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

Future<void> _saveManifestLayout(InteractSqliteWorld w, String spaceId) async {
  final manifest = InteriorManifest.canonical;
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
}

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-door-lock-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
    await w.place('owner_b', 'owner_b', 'owner_b', 10.5, -6.0, cellId: 'foyer');
    await _saveManifestLayout(w, 'owner_b');
    await w.place('guest1', 'villa_guest', 'owner_b', 10.5, -6.0, cellId: 'foyer');
    await w.visit('guest1', 'owner_b');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('owner 锁门落库 locked 并重开保持；open/toggle 打不开；unlock 恢复', () async {
    Future<HostResponse> door(Map<String, Object?> body, {Principal? principal}) =>
        w.call('POST', '/api/v1/world/spaces/owner_b/doors/study', principal: principal ?? _owner, body: body);

    final locked = await door({'locked': true});
    expect(locked.status, 200, reason: '${locked.json}');
    final state = (locked.json! as Map<String, Object?>)['doorState'] as Map<String, Object?>;
    expect(state['state'], 'locked');
    expect(state['revision'], 1);

    final row = await w.db.query("SELECT state FROM world_doors WHERE space_id = 'owner_b' AND door_id = 'study'");
    expect(row.single['state'], 'locked');

    // locked 不可被 open:true 打开（状态不变、revision 不变）。
    final open = await door({'open': true});
    expect(open.status, 200);
    expect(((open.json! as Map<String, Object?>)['doorState'] as Map)['state'], 'locked');
    expect(((open.json! as Map<String, Object?>)['doorState'] as Map)['revision'], 1);
    // 缺省 toggle 也打不开。
    final toggle = await door({});
    expect(((toggle.json! as Map<String, Object?>)['doorState'] as Map)['state'], 'locked');

    // 重开 DB：locked 仍在。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    final reopened = await w.db.query("SELECT state, revision FROM world_doors WHERE space_id = 'owner_b' AND door_id = 'study'");
    expect(reopened.single['state'], 'locked');
    expect(reopened.single['revision'], 1);

    // 解锁回 closed，revision+1；再可开门。
    final unlocked = await door({'locked': false});
    expect(unlocked.status, 200);
    expect(((unlocked.json! as Map<String, Object?>)['doorState'] as Map)['state'], 'closed');
    expect(((unlocked.json! as Map<String, Object?>)['doorState'] as Map)['revision'], 2);
    final openAgain = await door({'open': true});
    expect(((openAgain.json! as Map<String, Object?>)['doorState'] as Map)['state'], 'open');
    expect(((openAgain.json! as Map<String, Object?>)['doorState'] as Map)['revision'], 3);
  });

  test('非 owner 不能锁/解锁（403）；open+locked 同给 400；expectedRevision CAS', () async {
    final guestLock = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _guest,
      body: {'locked': true},
    );
    expect(guestLock.status, 403);
    expect((guestLock.json! as Map<String, Object?>)['error'], 'forbidden');

    final both = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'open': true, 'locked': true},
    );
    expect(both.status, 400);

    final locked = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': true},
    );
    expect(locked.status, 200);
    final stale = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': false, 'expectedRevision': 0},
    );
    expect(stale.status, 409);
    final cas = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': false, 'expectedRevision': 1},
    );
    expect(cas.status, 200);
    expect(((cas.json! as Map<String, Object?>)['doorState'] as Map)['state'], 'closed');
  });

  test('locked 门不可穿越：`/world/actions` room 被拒；W4 roomMove 不通（Ok(null)）', () async {
    final locked = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': true},
    );
    expect(locked.status, 200);

    // 从 corridor 进 study：locked → door_closed（403）。
    await w.presence.move(
      residentId: 'owner_b',
      spaceId: 'owner_b',
      position: const Position(-10.5, 0, 1.5),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: 'corridor',
    );
    final room = await w.call(
      'POST',
      '/api/v1/world/actions',
      principal: _owner,
      body: {'commandId': 'r1', 'kind': 'room', 'spaceId': 'owner_b', 'cellId': 'study'},
    );
    expect(room.status, 403);
    expect((room.json! as Map<String, Object?>)['error'], 'forbidden');
    final denied = await w.presence.events(hostOwnerId: 'owner_b');
    expect(
      denied.where((e) => e.action == PresenceEventAction.walkDenied && e.details['reason'] == 'door_closed'),
      isNotEmpty,
    );

    // W4 roomMove：locked 铰链门切断路径 → Ok(null)（不移动、不穿门）。
    final journeys = w.services.get<WorldJourneyService>();
    final move = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(move.isOk, isTrue);
    expect(move.value, isNull);

    // 解锁后打开该门，W4 roomMove 路径恢复（W3 仅 open 门可通行）。
    await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': false},
    );
    await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'open': true},
    );
    await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/ldk_corridor',
      principal: _owner,
      body: {'open': true},
    );
    final unlocked = await journeys.startRoomMove(
      residentId: 'owner_b',
      homeSpaceId: 'owner_b',
      activity: 'reading',
    );
    expect(unlocked.isOk, isTrue);
    expect(unlocked.value, isNotNull);
  });

  test('锁门/解锁写 door.changed 审计与 world.event（state=locked/closed）', () async {
    // 先订阅再锁门，world.event 才有接收者。
    await w.enter(_owner, 'owner_b');
    await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/doors/study',
      principal: _owner,
      body: {'locked': true},
    );
    final audit = await w.presence.events(hostOwnerId: 'owner_b');
    final changed = audit.where(
      (e) => e.action == PresenceEventAction.doorChanged && e.details['state'] == 'locked',
    );
    expect(changed, hasLength(1));
    expect(changed.single.details['doorId'], 'study');
    final events = w.sink.events('owner_b').where((e) => e.kind == 'door.changed' && e.reason == 'locked');
    expect(events, hasLength(1));
  });
}
