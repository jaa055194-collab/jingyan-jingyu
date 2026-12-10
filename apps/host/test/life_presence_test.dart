import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_presence.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler_migration.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/journey.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_presence_service.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _ai = 'ai';
const _profile = 'profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  ...lifeMigrations,
  lifeSchedulerMigration,
  ...worldMigrations,
];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late SqlitePresenceService presence;
  late LifePresenceBridge bridge;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('life-presence-');
    db = await SqliteDatabase.open(
      '${directory.path}/presence.sqlite',
      migrations: _migrations,
    );
    clock = FakeClock(DateTime.utc(2026, 11, 30, 1));
    for (final id in [_owner, _ai]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES (?,?,?,0,0,?,0,0)''',
        [id, id, id == _ai ? 'ai' : 'human', id == _ai ? null : 'fixture'],
      );
    }
    await db.execute("INSERT INTO ai_operator VALUES (?,?)", [_ai, _owner]);
    await db.execute("INSERT INTO ai_profile VALUES (?,?)", [_profile, _ai]);
    presence = SqlitePresenceService(database: db, clock: clock);
    bridge = LifePresenceBridge(database: db, presence: presence, clock: clock);
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  test('家=自己的空间，街区=公共街道，朋友家/别墅=另一处', () async {
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.reading,
        location: LifeLocation.home,
        presence: LifePresence.available,
      ),
    );
    var record = (await presence.record(_ai)).value;
    expect(record.spaceId, _owner);
    expect(record.label, '在家看书');
    expect(record.status, 'online');
    expect(record.motion, PresenceMotion.sit);
    expect((await presence.positions(_owner)).value.single.residentId, _ai);

    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.wateringPlants,
        location: LifeLocation.neighborhood,
        presence: LifePresence.available,
      ),
    );
    record = (await presence.positions('street')).value.single;
    expect(record.label, '在街区浇花');
    expect(record.motion, PresenceMotion.walk);

    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.eating,
        location: LifeLocation.friendsHome,
        presence: LifePresence.busy,
      ),
    );
    record = (await presence.positions('friend')).value.single;
    expect(record.status, 'busy');

    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.daydreaming,
        location: LifeLocation.villa,
        presence: LifePresence.away,
      ),
    );
    record = (await presence.positions('villa')).value.single;
    expect(record.status, 'away');
    expect(record.label, '离开');
  });

  test('离线/离开显示离开且不编造位置', () async {
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.sleeping,
        location: LifeLocation.home,
        presence: LifePresence.offline,
      ),
    );
    final record = (await presence.record(_ai)).value;
    expect(record.status, 'offline');
    expect(record.label, '离开');
    final persisted = await bridge.record(_owner, ai);
    expect(persisted, isNotNull);
    expect(persisted!.statusLabel, '离开');
    expect(persisted.place.kind, 'home');
    // Host shutdown marks the persisted label as left without moving anyone.
    await bridge.markHostOffline();
    final offline = await bridge.record(_owner, ai);
    expect(offline!.statusLabel, '离开');
  });

  test('旧 JSON 无 label/status 时省略这两个字段，旧记录不回归', () async {
    await presence.registerResident(residentId: 'human', homeSpaceId: 'human');
    final json = (await presence.record('human')).value.toJson();
    expect(json.containsKey('label'), isFalse);
    expect(json.containsKey('status'), isFalse);
  });

  test('没有 life_presence 表时 positions 退化为旧记录', () async {
    final plainDir = await Directory.systemTemp.createTemp(
      'life-presence-old-',
    );
    addTearDown(() => plainDir.delete(recursive: true));
    final plain = await SqliteDatabase.open(
      '${plainDir.path}/old.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...worldMigrations,
      ],
    );
    addTearDown(plain.close);
    await plain.execute(
      'INSERT INTO world_presence('
      'resident_id,space_id,home_space_id,x,y,z,motion,updated_at'
      ") VALUES('ai','owner','owner',1,0,1,'idle','2026-11-30T01:00:00.000Z')",
    );
    final service = SqlitePresenceService(database: plain, clock: clock);
    final record = (await service.positions('owner')).value.single;
    expect(record.residentId, 'ai');
    expect(record.label, isNull);
    expect(record.status, isNull);
  });

  test(
    'neighborhood starts a real stroll and later life ticks do not teleport it',
    () async {
      final journeys = WorldJourneyService(presence: presence, clock: clock);
      final strollingBridge = LifePresenceBridge(
        database: db,
        presence: presence,
        clock: clock,
        journeys: journeys,
      );
      await strollingBridge.sync(
        owner: _owner,
        ai: ai,
        aiAccountId: _ai,
        state: _state(
          activity: LifeActivity.wateringPlants,
          location: LifeLocation.neighborhood,
          presence: LifePresence.available,
        ),
      );

      final stroll = journeys.current(_ai);
      expect(stroll, isNotNull);
      expect(stroll!.status, JourneyStatus.strolling);
      expect(journeys.hasActive(_ai), isTrue);
      var record = (await presence.record(_ai)).value;
      expect(record.spaceId, _owner);
      expect(record.position.x, 0);
      expect(record.position.z, 0.5);
      expect(record.label, '在街区浇花');
      expect(await presence.activeVisits(_owner), isEmpty);

      clock.advance(const Duration(milliseconds: 250));
      await journeys.tick();
      final walking = (await presence.record(_ai)).value;
      expect(walking.position.z, -0.5);
      expect(walking.motion, PresenceMotion.walk);

      // A later heartbeat changes the life metadata, not the in-flight route.
      await strollingBridge.sync(
        owner: _owner,
        ai: ai,
        aiAccountId: _ai,
        state: _state(
          activity: LifeActivity.reading,
          location: LifeLocation.home,
          presence: LifePresence.available,
        ),
      );
      final unchanged = (await presence.record(_ai)).value;
      expect(unchanged.position.x, walking.position.x);
      expect(unchanged.position.z, walking.position.z);
      expect(unchanged.updatedAt, walking.updatedAt);
      expect(journeys.current(_ai)!.journeyId, stroll.journeyId);

      for (var i = 0; i < 100 && journeys.hasActive(_ai); i++) {
        clock.advance(const Duration(milliseconds: 250));
        await journeys.tick();
      }
      expect(journeys.hasActive(_ai), isFalse);
      expect(journeys.current(_ai)!.status, JourneyStatus.completed);
      expect(journeys.current(_ai)!.visitId, isNull);
      record = (await presence.record(_ai)).value;
      expect(record.spaceId, _owner);
      expect(record.position.x, 0);
      expect(record.position.z, 0.5);
      expect(record.motion, PresenceMotion.idle);
      expect(record.label, '在家看书');
      expect(await presence.activeVisits(_owner), isEmpty);
    },
  );
}

LifeState _state({
  required LifeActivity activity,
  required LifeLocation location,
  required LifePresence presence,
}) => LifeState(
  activity: activity,
  location: location,
  energy: 70,
  mood: LifeMood.calm,
  presence: presence,
  focus: 60,
);
