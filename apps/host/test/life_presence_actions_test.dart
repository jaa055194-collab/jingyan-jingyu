/// R3/W4 生活心跳接动作服务：心跳只提交活动意向、不覆盖位置；presence 标签按
/// 真实动作相位与公开可见性输出，不提前宣称“在家做饭”，不泄露私密动作。
library;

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

final class _FakeActions implements AiLifeActionService {
  final List<AiLifeActivityIntent> intents = <AiLifeActivityIntent>[];
  final List<String> cancelled = <String>[];
  AiLifeActionView? view;

  @override
  Future<Result<void>> submitIntent(AiLifeActivityIntent intent) async {
    intents.add(intent);
    return const Ok<void>(null);
  }

  @override
  Future<void> cancelAction(String residentId, {required String reason}) async {
    cancelled.add(residentId);
  }

  @override
  Future<AiLifeActionView?> actionView(String residentId) async => view;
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

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late SqlitePresenceService presence;
  late _FakeActions actions;
  late LifePresenceBridge bridge;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('life-action-presence-');
    db = await SqliteDatabase.open(
      '${directory.path}/presence.sqlite',
      migrations: _migrations,
    );
    clock = FakeClock(DateTime.utc(2026, 12, 19, 2));
    for (final id in [_owner, _ai]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES (?,?,?,0,0,?,0,0)''',
        [id, id, id == _ai ? 'ai' : 'human', id == _ai ? null : 'fixture'],
      );
    }
    await db.execute('INSERT INTO ai_operator VALUES (?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES (?,?)', [_profile, _ai]);
    presence = SqlitePresenceService(database: db, clock: clock);
    actions = _FakeActions();
    bridge = LifePresenceBridge(
      database: db,
      presence: presence,
      clock: clock,
      actions: actions,
    );
    await presence.registerResident(residentId: _ai, homeSpaceId: _owner);
    await presence.move(
      residentId: _ai,
      spaceId: _owner,
      position: const Position(-5.25, 0, 5.75),
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: 'study',
    );
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  test('家中清醒：只提交活动意向一次，按相位写公开标签，不覆盖动作位置', () async {
    final windowStart = DateTime.utc(2026, 12, 19, 2);
    final windowEnd = DateTime.utc(2026, 12, 19, 2, 30);
    actions.view = const AiLifeActionView(
      phase: 'enRoute',
      publicLabel: '看书',
      redacted: false,
      performing: false,
      arrived: false,
    );
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.reading,
        location: LifeLocation.home,
        presence: LifePresence.available,
      ),
      windowStart: windowStart,
      windowEnd: windowEnd,
    );
    expect(actions.intents, hasLength(1));
    final intent = actions.intents.single;
    expect(intent.residentId, _ai);
    expect(intent.ownerId, _owner);
    expect(intent.homeSpaceId, _owner);
    expect(intent.activity, 'reading');
    expect(intent.windowStart, windowStart);
    expect(intent.windowEnd, windowEnd);
    expect(intent.actionId, isNotEmpty);
    expect(intent.fromRoomId, 'study');
    var record = (await presence.record(_ai)).value;
    // 途中只显示“准备看书”，不提前宣称已经在看书。
    expect(record.label, '在家准备看书');
    // 心跳不把动作位置覆盖成哈希占位点。
    expect(record.position.x, -5.25);
    expect(record.position.z, 5.75);
    expect(record.cellId, 'study');

    // 同活动/同窗口的下一拍：不重复提交，仍只刷新标签；动作开始后才显示“在家看书”。
    actions.view = const AiLifeActionView(
      phase: 'acting',
      publicLabel: '看书',
      redacted: false,
      performing: true,
      arrived: true,
    );
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.reading,
        location: LifeLocation.home,
        presence: LifePresence.available,
      ),
      windowStart: windowStart,
      windowEnd: windowEnd,
    );
    expect(actions.intents, hasLength(1));
    record = (await presence.record(_ai)).value;
    expect(record.label, '在家看书');
    expect(record.position.x, -5.25);
    expect(record.cellId, 'study');
  });

  test('私密动作按公开可见性显示，不泄露真实动作/房间', () async {
    actions.view = const AiLifeActionView(
      phase: 'acting',
      publicLabel: '休息',
      redacted: true,
      performing: true,
      arrived: true,
    );
    final windowStart = DateTime.utc(2026, 12, 19, 2);
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.sleeping,
        location: LifeLocation.home,
        presence: LifePresence.available,
      ),
      windowStart: windowStart,
      windowEnd: windowStart.add(const Duration(minutes: 30)),
    );
    expect(actions.intents.single.activity, 'sleeping');
    final record = (await presence.record(_ai)).value;
    expect(record.label, '在家休息');
    expect(record.label, isNot(contains('睡觉')));
    final persisted = await bridge.record(_owner, ai);
    expect(persisted!.toJson().toString(), isNot(contains('睡觉')));
    expect(persisted.toJson().toString(), isNot(contains('master')));
  });

  test('离开家/街区时取消活动动作，再走既有外出行走映射', () async {
    final windowStart = DateTime.utc(2026, 12, 19, 2);
    actions.view = const AiLifeActionView(
      phase: 'acting',
      publicLabel: '浇花',
      redacted: false,
      performing: true,
      arrived: true,
    );
    await bridge.sync(
      owner: _owner,
      ai: ai,
      aiAccountId: _ai,
      state: _state(
        activity: LifeActivity.wateringPlants,
        location: LifeLocation.home,
        presence: LifePresence.available,
      ),
      windowStart: windowStart,
      windowEnd: windowStart.add(const Duration(minutes: 30)),
    );
    expect(actions.intents, hasLength(1));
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
    expect(actions.cancelled, contains(_ai));
    // 不传窗口也不重复提交家中动作。
    expect(actions.intents, hasLength(1));
    final record = (await presence.positions('street')).value.single;
    expect(record.label, '在街区浇花');
  });
}
