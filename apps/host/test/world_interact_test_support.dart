/// R3/W5 宿主 SQLite 测试夹具：真实 SqliteDatabase + 全部 world 迁移、
/// WorldModule 路由 + WorldSyncService/WorldInteractService + 捕获帧 sink。
library;


import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/context/world_action_events.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/interact_service.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/journey_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/runtime_store.dart';
import 'package:jingyu_host/src/world/sqlite_doors.dart';
import 'package:jingyu_host/src/world/sqlite_interact_store.dart';
import 'package:jingyu_host/src/world/sqlite_presence_service.dart';
import 'package:jingyu_host/src/world/sqlite_space_layout_store.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/visit_greeting.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'world_presence_service_contract.dart';

class InteractCaptureSink implements WorldFrameSink {
  final List<({String accountId, String deviceId, Frame frame})> delivered = [];

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isOk) {
      delivered.add((
        accountId: accountId,
        deviceId: deviceId,
        frame: decoded.value,
      ));
    }
  }

  List<WorldSnapshotFrame> snapshots(String accountId, String spaceId) => [
    for (final d in delivered)
      if (d.accountId == accountId &&
          d.frame is WorldSnapshotFrame &&
          (d.frame as WorldSnapshotFrame).spaceId == spaceId)
        d.frame as WorldSnapshotFrame,
  ];

  List<WorldEventFrame> events(String spaceId) => [
    for (final d in delivered)
      if (d.frame is WorldEventFrame &&
          (d.frame as WorldEventFrame).spaceId == spaceId)
        d.frame as WorldEventFrame,
  ];
}

class InteractSqliteWorld {
  InteractSqliteWorld._(
    this.db,
    this.clock,
    this.policy,
    this.presence,
    this.layouts,
    this.doors,
    this.module,
    this.sync,
    this.interact,
    this.runtime,
    this.sink,
    this.router,
    this.services,
  );

  final SqliteDatabase db;
  final FakeClock clock;
  final FakeVisitAccessPolicy policy;
  final SqlitePresenceService presence;
  final SqliteSpaceLayoutStore layouts;
  final SqliteDoorRegistry doors;
  final WorldModule module;
  final WorldSyncService sync;
  final WorldInteractService interact;
  final SqliteSpaceRuntimeStore runtime;
  final InteractCaptureSink sink;
  final Router router;
  final HostServices services;

  static Future<InteractSqliteWorld> open(
    String path, {
    FakeClock? clock,
    VisitGreetingPort? greetingPort,
    WorldActionEventHook? worldActionEventRecorder,
    WorldActionEventInTxHook? worldActionEventRecorderInTx,
    WorldActionRecoveryHook? worldActionRecoveryRecorder,
  }) async {
    final db = await SqliteDatabase.open(
      path,
      migrations: [...allMigrations, ...worldMigrations],
    );
    final fakeClock = clock ?? FakeClock(DateTime.utc(2026, 12, 20, 12));
    final policy = FakeVisitAccessPolicy();
    final presence = SqlitePresenceService(
      database: db,
      clock: fakeClock,
      policy: policy,
    );
    final layouts = SqliteSpaceLayoutStore(database: db, clock: fakeClock);
    final doors = SqliteDoorRegistry(database: db, clock: fakeClock);
    final interactStore = SqliteInteractStore(database: db);
    final runtime = SqliteSpaceRuntimeStore(database: db);
    final journeys = WorldJourneyService(
      presence: presence,
      clock: fakeClock,
      layouts: layouts,
      doors: doors,
      store: SqliteJourneyStore(database: db),
      worldActionEventRecorder: worldActionEventRecorder,
    );
    final module = WorldModule(
      layouts: layouts,
      presence: presence,
      journeys: journeys,
      doors: doors,
      interactStore: interactStore,
      runtime: runtime,
      policy: policy,
      database: db,
      greetingPort: greetingPort,
      clock: fakeClock,
      worldActionEventRecorder: worldActionEventRecorder,
      worldActionEventRecorderInTx: worldActionEventRecorderInTx,
      worldActionRecoveryRecorder: worldActionRecoveryRecorder,
    );
    final services = HostServices();
    await module.configure(services);
    final sync = services.get<WorldSyncService>();
    final interact = services.get<WorldInteractService>();
    final sink = InteractCaptureSink();
    sync.attachSink(sink);
    final router = Router();
    module.mount(router);
    return InteractSqliteWorld._(
      db,
      fakeClock,
      policy,
      presence,
      layouts,
      doors,
      module,
      sync,
      interact,
      runtime,
      sink,
      router,
      services,
    );
  }

  Future<void> close() async {
    await module.stop();
    await db.close();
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

  Future<HostResponse> command(
    Principal principal,
    String spaceId,
    String action,
    String objectId, {
    required String commandId,
    Map<String, Object?>? target,
    int? expected,
    int? layoutVersion,
  }) {
    final body = <String, Object?>{
      'commandId': commandId,
      'action': action,
      'objectId': objectId,
    };
    if (expected != null) body['expectedObjectRevision'] = expected;
    if (layoutVersion != null) body['layoutVersion'] = layoutVersion;
    if (target != null) body['target'] = target;
    return call(
      'POST',
      '/api/v1/world/spaces/$spaceId/interactions',
      principal: principal,
      body: body,
    );
  }

  Future<HostResponse> enter(Principal principal, String spaceId) => call(
    'POST',
    Routes.worldSpaceEnter.replaceFirst('{spaceId}', spaceId),
    principal: principal,
    body: const <String, Object?>{},
  );

  Future<void> place(
    String residentId,
    String home,
    String spaceId,
    double x,
    double z, {
    String cellId = 'ldk',
  }) async {
    final reg = await presence.registerResident(
      residentId: residentId,
      homeSpaceId: home,
    );
    assert(reg.isOk);
    final moved = await presence.move(
      residentId: residentId,
      spaceId: spaceId,
      position: Position(x, 0, z),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    assert(moved.isOk);
  }

  Future<String> visit(String visitorId, String hostOwnerId) async {
    policy.befriend(visitorId, hostOwnerId);
    if ((await presence.record(visitorId)).isErr) {
      await presence.registerResident(
        residentId: visitorId,
        homeSpaceId: 'villa_$visitorId',
      );
    }
    final token = (await presence.grantInvitation(
      hostOwnerId: hostOwnerId,
      visitorId: visitorId,
    ))
        .value;
    final visit = await presence.requestVisit(
      visitorId: visitorId,
      hostOwnerId: hostOwnerId,
      location: VisitLocation.indoor,
      invitationToken: token,
    );
    assert(visit.isOk);
    return visit.value.visitId;
  }
}

const ownerPhone = Principal(accountId: 'owner_b', deviceId: 'owner-phone');
const ownerPc = Principal(accountId: 'owner_b', deviceId: 'owner-pc');
const guestPhone = Principal(accountId: 'guest1', deviceId: 'guest-phone');
const guestPc = Principal(accountId: 'guest1', deviceId: 'guest-pc');
const ownerCPhone = Principal(accountId: 'owner_c', deviceId: 'owner-phone');
