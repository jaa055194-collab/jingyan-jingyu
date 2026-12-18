/// R3/W3 宿主门状态持久化、对象版本、CAS、占用延迟关门与两端收敛。
///
/// 覆盖：
/// * `world_doors`（迁移 912）落库 + 重开数据库/重启后加载（open/closed、
///   revision 跨重启单调、pendingClose 与发起人保留）；
/// * `expectedRevision` CAS（门路由与 `/world/actions`）——不匹配 409 且不改门；
/// * 关闭门洞被占用时延迟关门（门保持 open + pendingClose + revision+1），
///   清空后下一 tick 自动落 closed（revision 再 +1）并发 `door.changed` + 新快照；
/// * 两台设备收到相同 seq 的同一快照（doors 带 revision/pendingClose）；
/// * 非 canonical 门（`front`）直接关闭，不参与占用延迟；动作门权限 owner/
///   indoor 访客（yard 访客被拒 + door.denied 审计/事件）。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_doors.dart';
import 'package:jingyu_host/src/world/sqlite_presence_service.dart';
import 'package:jingyu_host/src/world/sqlite_space_layout_store.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

const String _home = 'owner_b';
const Principal _ownerPhone = Principal(accountId: _home, deviceId: 'phone');
const Principal _ownerPc = Principal(accountId: _home, deviceId: 'pc');
const Principal _guestPhone = Principal(accountId: 'guest', deviceId: 'g1');

class _CaptureSink implements WorldFrameSink {
  final List<({String accountId, String deviceId, Frame frame})> delivered =
      <({String accountId, String deviceId, Frame frame})>[];

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isErr) return;
    delivered.add((
      accountId: accountId,
      deviceId: deviceId,
      frame: decoded.value,
    ));
  }

  List<WorldSnapshotFrame> snapshots(String accountId, String deviceId) => [
    for (final d in delivered)
      if (d.accountId == accountId &&
          d.deviceId == deviceId &&
          d.frame is WorldSnapshotFrame)
        d.frame as WorldSnapshotFrame,
  ];

  List<WorldEventFrame> events(String accountId, String deviceId) => [
    for (final d in delivered)
      if (d.accountId == accountId &&
          d.deviceId == deviceId &&
          d.frame is WorldEventFrame)
        d.frame as WorldEventFrame,
  ];
}

class _SqliteWorld {
  _SqliteWorld(
    this.db,
    this.clock,
    this.policy,
    this.presence,
    this.layouts,
    this.doors,
    this.module,
    this.sync,
    this.sink,
    this.router,
  );

  final SqliteDatabase db;
  final FakeClock clock;
  final FakeVisitAccessPolicy policy;
  final SqlitePresenceService presence;
  final SqliteSpaceLayoutStore layouts;
  final SqliteDoorRegistry doors;
  final WorldModule module;
  final WorldSyncService sync;
  final _CaptureSink sink;
  final Router router;
  bool _closed = false;

  bool get isOpen => !_closed;

  static Future<_SqliteWorld> open(String path) async {
    final db = await SqliteDatabase.open(
      path,
      migrations: [...allMigrations, ...worldMigrations],
    );
    final clock = FakeClock(DateTime.utc(2026, 12, 18, 12));
    final policy = FakeVisitAccessPolicy();
    final presence = SqlitePresenceService(
      database: db,
      clock: clock,
      policy: policy,
    );
    final layouts = SqliteSpaceLayoutStore(database: db, clock: clock);
    final doors = SqliteDoorRegistry(database: db, clock: clock);
    final module = WorldModule(
      layouts: layouts,
      presence: presence,
      doors: doors,
      clock: clock,
    );
    final services = HostServices();
    await module.configure(services);
    final sync = services.get<WorldSyncService>();
    final sink = _CaptureSink();
    sync.attachSink(sink);
    final router = Router();
    module.mount(router);
    return _SqliteWorld(
      db,
      clock,
      policy,
      presence,
      layouts,
      doors,
      module,
      sync,
      sink,
      router,
    );
  }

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

  String doorPath(String doorId) => Routes.worldSpaceDoor
      .replaceFirst('{spaceId}', _home)
      .replaceFirst('{doorId}', doorId);

  String doorsPath() => Routes.worldSpaceDoors.replaceFirst('{spaceId}', _home);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await db.close();
  }
}

Future<void> _registerOwner(_SqliteWorld world) async {
  final r = await world.presence.registerResident(
    residentId: _home,
    homeSpaceId: _home,
  );
  expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
}

Future<Map<String, Object?>> _doorRoute(
  _SqliteWorld world,
  String doorId, {
  Object? body,
  Principal? principal,
}) async {
  final response = await world.call(
    'POST',
    world.doorPath(doorId),
    principal: principal ?? _ownerPhone,
    body: body,
  );
  expect(response.status, 200, reason: '${response.json}');
  return response.json! as Map<String, Object?>;
}

Future<List<Map<String, Object?>>> _listDoors(_SqliteWorld world) async {
  final response = await world.call(
    'GET',
    world.doorsPath(),
    principal: _ownerPhone,
  );
  expect(response.status, 200, reason: '${response.json}');
  final doors = (response.json! as Map<String, Object?>)['doors']!
      as List<Object?>;
  return doors.cast<Map<String, Object?>>();
}

Map<String, Object?> _doorOf(
  List<Map<String, Object?>> doors,
  String doorId,
) => doors.singleWhere((door) => door['doorId'] == doorId);

void main() {
  late Directory dir;
  late String dbPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('world-doors-');
    dbPath = '${dir.path}/host.sqlite';
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {
      // Windows 上偶发文件占用；临时目录由系统清理。
    }
  });

  test('门状态跨重开持久化；revision 跨重启单调递增', () async {
    final first = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (first.isOpen) await first.close();
    });
    await _registerOwner(first);

    final opened = await _doorRoute(first, 'front', body: {'open': true});
    final openedState = opened['doorState']! as Map<String, Object?>;
    expect(openedState['doorId'], 'front');
    expect(openedState['state'], 'open');
    expect(openedState['revision'], 1);
    // 落库而不是只写内存：直接查表验证。
    final rows = await first.db.query(
      'SELECT state, revision, pending_close FROM world_doors '
      'WHERE space_id = ? AND door_id = ?',
      [_home, 'front'],
    );
    expect(rows, hasLength(1));
    expect(rows.single['state'], 'open');
    expect(rows.single['revision'], 1);
    expect(rows.single['pending_close'], 0);
    await first.close();

    // 重开数据库（模拟宿主重启）：loadPersisted 后恢复 open。
    final second = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (second.isOpen) await second.close();
    });
    await second.doors.loadPersisted();
    var doors = await _listDoors(second);
    expect(_doorOf(doors, 'front')['state'], 'open');
    expect(_doorOf(doors, 'front')['revision'], 1);

    // 关闭 → revision 2；再开 → revision 3（跨重启继续递增，不回到 1）。
    final closed = await _doorRoute(second, 'front', body: {'open': false});
    expect(
      (closed['doorState']! as Map<String, Object?>)['revision'],
      2,
    );
    final reopened = await _doorRoute(second, 'front', body: {'open': true});
    expect(
      (reopened['doorState']! as Map<String, Object?>)['revision'],
      3,
    );
    await second.close();

    final third = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (third.isOpen) await third.close();
    });
    await third.doors.loadPersisted();
    doors = await _listDoors(third);
    expect(_doorOf(doors, 'front')['state'], 'open');
    expect(_doorOf(doors, 'front')['revision'], 3);
  });

  test('WorldModule.start 载入持久化门状态（宿主启动路径）', () async {
    final first = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (first.isOpen) await first.close();
    });
    await _registerOwner(first);
    await _doorRoute(first, 'front', body: {'open': true});
    await first.close();

    final second = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (second.isOpen) await second.close();
    });
    // 未 start 前缓存未加载：GET doors 看不到任何持久化门（内存仓库无行）。
    final beforeStart = await _listDoors(second);
    expect(beforeStart, isEmpty);
    await second.module.start();
    final afterStart = await _listDoors(second);
    expect(_doorOf(afterStart, 'front')['state'], 'open');
    expect(_doorOf(afterStart, 'front')['revision'], 1);
    await second.module.stop();
  });

  test('expectedRevision CAS：不匹配 409 且不改门，匹配才推进 revision', () async {
    final world = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (world.isOpen) await world.close();
    });
    await _registerOwner(world);

    final opened = await _doorRoute(
      world,
      'front',
      body: {'open': true, 'expectedRevision': 0},
    );
    expect(
      (opened['doorState']! as Map<String, Object?>)['revision'],
      1,
    );

    // 过期版本：409，门保持 open rev1。
    final stale = await world.call(
      'POST',
      world.doorPath('front'),
      principal: _ownerPhone,
      body: {'open': false, 'expectedRevision': 0},
    );
    expect(stale.status, 409);
    var doors = await _listDoors(world);
    expect(_doorOf(doors, 'front')['state'], 'open');
    expect(_doorOf(doors, 'front')['revision'], 1);

    final closed = await _doorRoute(
      world,
      'front',
      body: {'open': false, 'expectedRevision': 1},
    );
    expect(
      (closed['doorState']! as Map<String, Object?>)['state'],
      'closed',
    );
    expect(
      (closed['doorState']! as Map<String, Object?>)['revision'],
      2,
    );

    // /world/actions 同样支持 expectedRevision CAS。
    world.clock.advance(const Duration(milliseconds: 300));
    final action = await world.call(
      'POST',
      Routes.worldActions,
      principal: _ownerPhone,
      body: {
        'commandId': 'open-1',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
        'expectedRevision': 2,
      },
    );
    expect(action.status, 200, reason: '${action.json}');
    final actionJson = action.json! as Map<String, Object?>;
    expect(actionJson['doorState'], 'open');
    expect(actionJson['doorRevision'], 3);
    expect(actionJson['pendingClose'], isFalse);

    // 过期 CAS 动作：409，不改门。
    world.clock.advance(const Duration(milliseconds: 300));
    final staleAction = await world.call(
      'POST',
      Routes.worldActions,
      principal: _ownerPhone,
      body: {
        'commandId': 'close-stale',
        'kind': WorldActionKind.doorClose,
        'spaceId': _home,
        'targetId': 'front',
        'expectedRevision': 2,
      },
    );
    expect(staleAction.status, 409);
    doors = await _listDoors(world);
    expect(_doorOf(doors, 'front')['state'], 'open');
    expect(_doorOf(doors, 'front')['revision'], 3);

    // commandId 幂等重放：返回同一对象版本，不推进 revision。
    world.clock.advance(const Duration(milliseconds: 300));
    final replay = await world.call(
      'POST',
      Routes.worldActions,
      principal: _ownerPhone,
      body: {
        'commandId': 'open-1',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
        'expectedRevision': 2,
      },
    );
    expect(replay.status, 200);
    final replayJson = replay.json! as Map<String, Object?>;
    expect(replayJson['duplicate'], isTrue);
    expect(replayJson['doorRevision'], 3);
    doors = await _listDoors(world);
    expect(_doorOf(doors, 'front')['revision'], 3);

    // 重复 open（已 open 且非 pending）：幂等，不推进 revision、不写审计。
    final eventsBefore = (await world.presence.events(hostOwnerId: _home))
        .where((e) => e.action == PresenceEventAction.doorChanged)
        .length;
    world.clock.advance(const Duration(milliseconds: 300));
    final repeated = await world.call(
      'POST',
      Routes.worldActions,
      principal: _ownerPhone,
      body: {
        'commandId': 'open-again',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
        'expectedRevision': 3,
      },
    );
    expect(repeated.status, 200);
    final repeatedJson = repeated.json! as Map<String, Object?>;
    expect(repeatedJson['doorRevision'], 3);
    expect(repeatedJson['duplicate'], isFalse);
    expect(
      (await world.presence.events(hostOwnerId: _home))
          .where((e) => e.action == PresenceEventAction.doorChanged)
          .length,
      eventsBefore,
      reason: '重复 open 没有真实变化，不应再写 door.changed 审计',
    );
  });

  test(
    '占用延迟关门：门保持 open+pendingClose，清空后自动落 closed，双设备同 seq 收敛',
    () async {
      final world = await _SqliteWorld.open(dbPath);
      addTearDown(() async {
        if (world.isOpen) await world.close();
      });
      await _registerOwner(world);
      // ldk_corridor 门洞：hinge(0.05,1) dir(1,0) width 0.9 → 中心 (0.5,1)；
      // 占用区沿门洞 x∈[-0.25,1.15]、垂直 z∈[0.25,1.75]。
      final placed = await world.presence.move(
        residentId: _home,
        spaceId: _home,
        position: const Position(0.5, 0, 1.0),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
      );
      expect(placed.isOk, isTrue);

      // 两台设备都 watch 该空间。
      for (final principal in [_ownerPhone, _ownerPc]) {
        final watched = await world.call(
          'POST',
          Routes.worldWatch,
          principal: principal,
          body: {
            'spaceIds': [_home],
          },
        );
        expect(watched.status, 200, reason: '${watched.json}');
      }

      // 开门 → rev1，tick 后两台设备收到同一快照。
      final opened = await _doorRoute(world, 'ldk_corridor', body: {'open': true});
      expect(
        (opened['doorState']! as Map<String, Object?>)['revision'],
        1,
      );
      await world.sync.tick();
      var phoneSnap = world.sink.snapshots(_home, 'phone').last;
      var pcSnap = world.sink.snapshots(_home, 'pc').last;
      expect(phoneSnap.seq, pcSnap.seq);
      expect(phoneSnap.doors, pcSnap.doors);
      expect(
        phoneSnap.doors,
        contains(
          equals({
            'doorId': 'ldk_corridor',
            'state': 'open',
            'revision': 1,
          }),
        ),
      );

      // 门洞有人 → 关门被延迟：状态仍 open、pendingClose=true、revision=2。
      final deferred = await _doorRoute(
        world,
        'ldk_corridor',
        body: {'open': false},
      );
      final deferredState = deferred['doorState']! as Map<String, Object?>;
      expect(deferredState['state'], 'open');
      expect(deferredState['pendingClose'], isTrue);
      expect(deferredState['revision'], 2);
      expect(deferred['deferred'], isTrue);
      expect(deferred['pendingClose'], isTrue);
      final listed = _doorOf(
        await _listDoors(world),
        'ldk_corridor',
      );
      expect(listed['state'], 'open');
      expect(listed['pendingClose'], isTrue);
      expect(listed['revision'], 2);

      // 延迟事件 + 快照：两台设备拿到相同 seq/doors，snapshot 带 pendingClose。
      await world.sync.tick();
      phoneSnap = world.sink.snapshots(_home, 'phone').last;
      pcSnap = world.sink.snapshots(_home, 'pc').last;
      expect(phoneSnap.seq, pcSnap.seq);
      expect(phoneSnap.doors, pcSnap.doors);
      expect(
        phoneSnap.doors,
        contains(
          equals({
            'doorId': 'ldk_corridor',
            'state': 'open',
            'revision': 2,
            'pendingClose': true,
          }),
        ),
      );
      final deferredEvent = world.sink
          .events(_home, 'phone')
          .lastWhere((e) => e.kind == WorldEventKind.doorChanged);
      expect(deferredEvent.doorId, 'ldk_corridor');
      expect(deferredEvent.reason, WorldEventReason.closeDeferred);
      expect(
        world.sink
            .events(_home, 'pc')
            .where((e) => e.kind == WorldEventKind.doorChanged)
            .last
            .reason,
        WorldEventReason.closeDeferred,
      );

      // 仍被占用：再 tick 不会自动关。
      final seqBefore = phoneSnap.seq;
      await world.sync.tick();
      expect(
        _doorOf(await _listDoors(world), 'ldk_corridor')['state'],
        'open',
      );
      expect(world.sink.snapshots(_home, 'phone').last.seq, seqBefore);

      // 居民离开占用区（z=0 距门线 1m > 0.75m）→ 下一 tick 自动 closed rev3。
      final left = await world.presence.move(
        residentId: _home,
        spaceId: _home,
        position: const Position(0.5, 0, 0.0),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
      );
      expect(left.isOk, isTrue);
      await world.sync.tick();
      phoneSnap = world.sink.snapshots(_home, 'phone').last;
      pcSnap = world.sink.snapshots(_home, 'pc').last;
      expect(phoneSnap.seq, pcSnap.seq);
      expect(phoneSnap.doors, pcSnap.doors);
      expect(
        phoneSnap.doors,
        contains(
          equals({
            'doorId': 'ldk_corridor',
            'state': 'closed',
            'revision': 3,
          }),
        ),
      );
      final closedEvent = world.sink
          .events(_home, 'phone')
          .lastWhere((e) => e.kind == WorldEventKind.doorChanged);
      expect(closedEvent.doorId, 'ldk_corridor');
      expect(closedEvent.reason, 'closed');
      expect(
        world.sink
            .events(_home, 'pc')
            .where((e) => e.kind == WorldEventKind.doorChanged)
            .last
            .doorId,
        'ldk_corridor',
      );
      final stored = _doorOf(await _listDoors(world), 'ldk_corridor');
      expect(stored['state'], 'closed');
      expect(stored['revision'], 3);
      expect(stored.containsKey('pendingClose'), isFalse);
      // 审计记录自动关门（actor = 原关门请求者）与 revision 3。
      final audit = (await world.presence.events(hostOwnerId: _home))
          .where((e) => e.action == PresenceEventAction.doorChanged)
          .toList();
      expect(audit.last.details['doorId'], 'ldk_corridor');
      expect(audit.last.details['state'], 'closed');
      expect(audit.last.details['revision'], 3);
      expect(audit.last.visitorId, _home);
    },
  );

  test('pendingClose 跨重启保留；重启后清空占用即自动关门（revision 继续 +1）', () async {
    final first = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (first.isOpen) await first.close();
    });
    await _registerOwner(first);
    await first.presence.move(
      residentId: _home,
      spaceId: _home,
      position: const Position(0.5, 0, 1.0),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
    );
    await _doorRoute(first, 'ldk_corridor', body: {'open': true});
    final deferred = await _doorRoute(
      first,
      'ldk_corridor',
      body: {'open': false},
    );
    expect(
      (deferred['doorState']! as Map<String, Object?>)['pendingClose'],
      isTrue,
    );
    expect(
      (deferred['doorState']! as Map<String, Object?>)['revision'],
      2,
    );
    await first.close();

    final second = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (second.isOpen) await second.close();
    });
    await second.doors.loadPersisted();
    final listed = _doorOf(await _listDoors(second), 'ldk_corridor');
    expect(listed['state'], 'open');
    expect(listed['pendingClose'], isTrue);
    expect(listed['revision'], 2);

    // 占用者位置同样持久化；移出后 tick 自动关。
    final left = await second.presence.move(
      residentId: _home,
      spaceId: _home,
      position: const Position(0.5, 0, 0.0),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
    );
    expect(left.isOk, isTrue);
    await second.sync.tick();
    final stored = _doorOf(await _listDoors(second), 'ldk_corridor');
    expect(stored['state'], 'closed');
    expect(stored['revision'], 3);
    expect(stored.containsKey('pendingClose'), isFalse);
    // 自动关门的审计 actor 来自持久化的 pending 发起人。
    final audit = (await second.presence.events(hostOwnerId: _home))
        .where((e) => e.action == PresenceEventAction.doorChanged)
        .toList();
    expect(audit.last.details['revision'], 3);
    expect(audit.last.visitorId, _home);
  });

  test('非 canonical 门与非占用位置立即关门（不延迟）', () async {
    final world = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (world.isOpen) await world.close();
    });
    await _registerOwner(world);
    // 居民在 (0,0,0)：远离 ldk_corridor 门洞（z=1 门线，占用带 z∈[0.25,1.75]）。
    await world.presence.move(
      residentId: _home,
      spaceId: _home,
      position: const Position(0, 0, 0),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
    );

    // 非 canonical 门 'front'：直接关。
    await _doorRoute(world, 'front', body: {'open': true});
    final frontClosed = await _doorRoute(
      world,
      'front',
      body: {'open': false},
    );
    final frontState = frontClosed['doorState']! as Map<String, Object?>;
    expect(frontState['state'], 'closed');
    expect(frontState['revision'], 2);
    expect(frontState.containsKey('pendingClose'), isFalse);
    expect(frontClosed.containsKey('deferred'), isFalse);

    // canonical 门但无人占用：同样立即关。
    await _doorRoute(world, 'ldk_corridor', body: {'open': true});
    final closed = await _doorRoute(
      world,
      'ldk_corridor',
      body: {'open': false},
    );
    final state = closed['doorState']! as Map<String, Object?>;
    expect(state['state'], 'closed');
    expect(state['revision'], 2);
    expect(state.containsKey('pendingClose'), isFalse);
  });

  test('动作门权限：yard 访客被拒 + door.denied 审计/事件；indoor 访客可开关门', () async {
    final world = await _SqliteWorld.open(dbPath);
    addTearDown(() async {
      if (world.isOpen) await world.close();
    });
    await _registerOwner(world);
    world.policy.befriend('guest', _home);
    final registered = await world.presence.registerResident(
      residentId: 'guest',
      homeSpaceId: 'villa_guest',
    );
    expect(registered.isOk, isTrue);

    // watch 空间（owner 观察事件流）。
    await world.call(
      'POST',
      Routes.worldWatch,
      principal: _ownerPhone,
      body: {
        'spaceIds': [_home],
      },
    );

    // yard 拜访：不能开关门。
    final yard = await world.presence.requestVisit(
      visitorId: 'guest',
      hostOwnerId: _home,
      location: VisitLocation.yard,
    );
    expect(yard.isOk, isTrue, reason: yard.failureOrNull?.message);
    world.clock.advance(const Duration(milliseconds: 300));
    final denied = await world.call(
      'POST',
      Routes.worldActions,
      principal: _guestPhone,
      body: {
        'commandId': 'yard-open',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
      },
    );
    expect(denied.status, 403);
    final deniedEvents = world.sink
        .events(_home, 'phone')
        .where((e) => e.kind == WorldEventKind.doorDenied)
        .toList();
    expect(deniedEvents, isNotEmpty);
    expect(deniedEvents.last.actorId, 'guest');
    expect(deniedEvents.last.doorId, 'front');
    final deniedAudit = (await world.presence.events(hostOwnerId: _home))
        .where((e) => e.action == PresenceEventAction.doorDenied)
        .toList();
    expect(deniedAudit, isNotEmpty);
    expect(deniedAudit.last.details['doorId'], 'front');
    // 门没有被打开（列表里没有 front 行）。
    expect(
      (await _listDoors(world)).where((d) => d['doorId'] == 'front'),
      isEmpty,
    );

    // 结束 yard，改为 indoor 拜访：可开门。
    await world.presence.endVisit(yard.value.visitId);
    final token = (await world.presence.grantInvitation(
      hostOwnerId: _home,
      visitorId: 'guest',
    ))
        .value;
    final indoor = await world.presence.requestVisit(
      visitorId: 'guest',
      hostOwnerId: _home,
      location: VisitLocation.indoor,
      invitationToken: token,
    );
    expect(indoor.isOk, isTrue, reason: indoor.failureOrNull?.message);

    world.clock.advance(const Duration(milliseconds: 300));
    final allowed = await world.call(
      'POST',
      Routes.worldActions,
      principal: _guestPhone,
      body: {
        'commandId': 'indoor-open',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
      },
    );
    expect(allowed.status, 200, reason: '${allowed.json}');
    final allowedJson = allowed.json! as Map<String, Object?>;
    expect(allowedJson['doorState'], 'open');
    expect(allowedJson['doorRevision'], 1);
    expect(
      _doorOf(await _listDoors(world), 'front')['state'],
      'open',
    );

    // 一次真实变化只发一条 door.changed 事件；重复 open 不再发。
    await world.sync.tick();
    final changedBefore = world.sink
        .events(_home, 'phone')
        .where((e) => e.kind == WorldEventKind.doorChanged)
        .length;
    world.clock.advance(const Duration(milliseconds: 300));
    final again = await world.call(
      'POST',
      Routes.worldActions,
      principal: _guestPhone,
      body: {
        'commandId': 'indoor-open-again',
        'kind': WorldActionKind.doorOpen,
        'spaceId': _home,
        'targetId': 'front',
      },
    );
    expect(again.status, 200);
    await world.sync.tick();
    expect(
      world.sink
          .events(_home, 'phone')
          .where((e) => e.kind == WorldEventKind.doorChanged)
          .length,
      changedBefore,
    );
  });
}
