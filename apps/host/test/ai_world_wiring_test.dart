/// v2.1 §9.5/E6 接线（注入侧）测试：WorldSnapshotPort → LifeScheduler /
/// 主动性上下文 / persona P2「当前所在」。覆盖：接地注入、失败不编造、
/// 细节提示不再要求编造、位置未知留空并清除旧值。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_persona_sync.dart';
import 'package:jingyu_host/src/ai/life/life_persona_sync_migration.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler_migration.dart';
import 'package:jingyu_host/src/ai/life/life_small_things_migration.dart';
import 'package:jingyu_host/src/ai/life/proactive_life_context.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/world_snapshot_port.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _aiAccount = 'ai';
const _profile = 'profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  ...personaMigrations,
  ...lifeMigrations,
  lifeSchedulerMigration,
  lifeSmallThingsMigration,
  lifePersonaSyncMigration,
];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late AesGcmColumnCipher cipher;
  late _FakeChat chat;
  late _FakeSnapshotPort port;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('ai-world-wiring-');
    db = await SqliteDatabase.open(
      '${directory.path}/life.sqlite',
      migrations: _migrations,
    );
    clock = FakeClock(DateTime.utc(2026, 11, 30, 0, 5)); // 08:05 UTC+8
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    chat = _FakeChat();
    port = _FakeSnapshotPort();
    for (final id in [_owner, _aiAccount]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES (?,?,?,0,0,?,0,0)''',
        [id, id, id == _aiAccount ? 'ai' : 'human', id == _aiAccount ? null : 'f'],
      );
    }
    await db.execute("INSERT INTO ai_operator VALUES (?,?)", [
      _aiAccount,
      _owner,
    ]);
    await db.execute("INSERT INTO ai_profile VALUES (?,?)", [
      _profile,
      _aiAccount,
    ]);
    final card = <String, Object?>{
      'p0': {'称呼': '她'},
      'p1': {'口吻': '温和'},
      'p2': {'当前心情': '平静'},
    };
    final sealed = cipher.encrypt(
      jsonEncode(card),
      aad: jsonEncode([_owner, _profile, 1, 'card']),
    );
    await db.execute(
      'INSERT INTO persona_cards(owner_id,ai_profile_id,version,locked,encrypted_card) VALUES(?,?,?,0,?)',
      [_owner, _profile, 1, sealed],
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  LifeScheduler scheduler() =>
      LifeScheduler(database: db, cipher: cipher, clock: clock, chat: chat.call)
        ..attachWorldSnapshotPort(port);

  void setPlanReply() => chat.planReply = jsonEncode({
    'items': [
      {
        'start': '09:00',
        'end': '10:00',
        'activity': 'reading',
        'place': 'home',
        'note': '读一本旧小说',
      },
    ],
  });

  test('晨间计划提示注入世界快照（房间/家具/措辞纪律）', () async {
    setPlanReply();
    await scheduler().ensurePlanForTick(_owner, ai);
    expect(port.calls, greaterThan(0));
    expect(chat.lastPlanPrompt, contains('【世界快照'));
    expect(chat.lastPlanPrompt, contains('客厅(room-1)'));
    expect(chat.lastPlanPrompt, contains('措辞纪律'));
    // 未知必须显式标注（家具语义缺失的字段进 unknown），不得假装知道物品名。
    expect(chat.lastPlanPrompt, contains('未知'));
    expect(chat.lastPlanPrompt, contains('home.rooms[].furniture'));
  });

  test('快照端口失败时计划提示不含世界段（不编造）', () async {
    port.snapshot = null;
    setPlanReply();
    await scheduler().ensurePlanForTick(_owner, ai);
    expect(chat.lastPlanPrompt, isNot(contains('【世界快照')));
    expect(chat.lastPlanPrompt, contains('活动 activity 只能从这份清单'));
  });

  test('细节提示接地：含世界快照且不再要求编造书名/菜名', () async {
    setPlanReply();
    final service = scheduler();
    final plan = await service.ensurePlanForTick(_owner, ai);
    final activityId = plan!.items.single.id;
    await service.detail(_owner, ai, activityId);
    expect(chat.lastDetailPrompt, contains('【世界快照'));
    expect(chat.lastDetailPrompt, contains('不要编造'));
    expect(chat.lastDetailPrompt, isNot(contains('写具体一点：读的是什么书')));
  });

  test('细节提示在无快照时同样禁止编造', () async {
    port.snapshot = null;
    setPlanReply();
    final service = scheduler();
    final plan = await service.ensurePlanForTick(_owner, ai);
    final activityId = plan!.items.single.id;
    await service.detail(_owner, ai, activityId);
    expect(chat.lastDetailPrompt, isNot(contains('【世界快照')));
    expect(chat.lastDetailPrompt, contains('不要编造'));
    expect(chat.lastDetailPrompt, isNot(contains('写具体一点')));
  });

  test('主动性上下文附带世界段（有计划时）；端口失败则为空但不影响计划场景', () async {
    setPlanReply();
    final service = scheduler();
    await service.ensurePlanForTick(_owner, ai);
    final context = LifeProactiveContext(scheduler: service);
    final value = await context.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(value, isNotNull);
    expect(value!.planScene, contains('看书'));
    expect(value.worldScene, isNotNull);
    expect(value.worldScene, contains('【世界快照'));
    expect(value.worldScene!.length, lessThanOrEqualTo(1024 + 4));

    port.snapshot = null;
    final fallback = await context.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(fallback!.planScene, contains('看书'));
    expect(fallback.worldScene, isNull);
  });

  test('persona P2：有房间事实写「当前所在」，未知时清掉旧值', () async {
    final sync = LifePersonaSync(database: db, cipher: cipher, clock: clock)
      ..attachWorldSnapshotPort(port);
    final persona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _aiAccount,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    LifeRecord record(String id) => LifeRecord(
      id: id,
      ai: ai,
      kind: LifeRecordKind.activity,
      at: clock.now(),
      state: const LifeState(
        activity: LifeActivity.reading,
        location: LifeLocation.home,
        energy: 70,
        mood: LifeMood.focused,
        presence: LifePresence.busy,
        focus: 80,
      ),
    );
    await sync.apply([record('activity_01')]);
    var card = (await persona.current(ai)).value;
    expect(card.layers.p2['当前所在'], '卧室');
    expect(card.layers.p2['当前心情'], '专注');

    // 房间变为未知（快照 selfRoomId=null）：清掉旧值，不让过期位置留作事实。
    port.snapshot = _buildSnapshot(selfRoomId: null);
    clock.advance(const Duration(minutes: 31));
    await sync.apply([record('activity_02')]);
    card = (await persona.current(ai)).value;
    expect(card.layers.p2.containsKey('当前所在'), isFalse);
    expect(card.layers.p2['当前心情'], isNotNull);
  });
}

WorldSnapshot _buildSnapshot({String? selfRoomId = 'room-2'}) => WorldSnapshot(
  asOf: '2026-11-30T00:05:00.000Z',
  selfResidentId: _aiAccount,
  selfSpaceId: _owner,
  selfMotion: 'sit',
  selfRoomId: selfRoomId,
  rooms: const [
    WorldSnapshotRoom(roomId: 'room-1', name: '客厅', furniture: []),
    WorldSnapshotRoom(
      roomId: 'room-2',
      name: '卧室',
      furniture: [WorldSnapshotFurniture(itemId: 'default-0', assetId: 'preset:modern:0')],
    ),
  ],
  occupants: const [],
  visitActiveCount: 0,
  visitCapacity: 4,
  reachableRooms: const ['room-1', 'room-2'],
  unknown: const [
    <String, Object?>{
      'field': 'home.rooms[].furniture',
      'reason': 'asset_semantics_missing',
    },
  ],
);

final class _FakeSnapshotPort implements WorldSnapshotPort {
  int calls = 0;
  WorldSnapshot? snapshot = _buildSnapshot();

  @override
  Future<Result<WorldSnapshot>> snapshotFor({
    required String ownerId,
    required String selfResidentId,
    String? activity,
    Map<String, Object?>? intent,
    Map<String, String> roles = const <String, String>{},
    Set<String> onlineApproximateResidents = const <String>{},
    String? lastTimeInRoom,
  }) async {
    calls++;
    final value = snapshot;
    if (value == null) {
      return err(FailureCode.unavailable, 'no snapshot');
    }
    return Ok(value);
  }
}

final class _FakeChat {
  int planCalls = 0;
  int detailCalls = 0;
  String? planReply;
  String? detailReply;
  String lastPlanPrompt = '';
  String lastDetailPrompt = '';

  Future<Result<ChatCompletion>> call({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) async {
    if (requestId.startsWith('lp_')) {
      planCalls++;
      lastPlanPrompt = turns.single.content;
      return Ok(
        ChatCompletion(
          text: planReply ?? '',
          inputTokens: 1,
          outputTokens: 1,
          totalTokens: 2,
        ),
      );
    }
    if (requestId.startsWith('ld_')) {
      detailCalls++;
      lastDetailPrompt = turns.single.content;
      return Ok(
        ChatCompletion(
          text: detailReply ?? '我在做手边的事。',
          inputTokens: 1,
          outputTokens: 1,
          totalTokens: 2,
        ),
      );
    }
    return err(FailureCode.modelUnavailable, 'unexpected fake request');
  }
}
