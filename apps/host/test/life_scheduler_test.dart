import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_rules.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler_migration.dart';
import 'package:jingyu_host/src/ai/life/life_service.dart';
import 'package:jingyu_host/src/ai/life/life_small_things_migration.dart';
import 'package:jingyu_host/src/ai/life/proactive_life_context.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _ai = 'ai';
const _profile = 'profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  ...personaMigrations,
  ...lifeMigrations,
  lifeSchedulerMigration,
  lifeSmallThingsMigration,
];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late AesGcmColumnCipher cipher;
  late _FakeChat chat;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('life-scheduler-');
    db = await SqliteDatabase.open(
      '${directory.path}/life.sqlite',
      migrations: _migrations,
    );
    clock = FakeClock(DateTime.utc(2026, 11, 30, 0, 5)); // 08:05 UTC+8
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    chat = _FakeChat();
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
    await _seedPersona(db, cipher);
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  LifeScheduler scheduler() => LifeScheduler(
    database: db,
    cipher: cipher,
    clock: clock,
    chat: chat.call,
  );

  test('每早用模型生成计划，只保留现有清单里的合法时段', () async {
    final service = scheduler();
    chat.planReply = jsonEncode({
      'items': [
        {
          'start': '09:00',
          'end': '10:00',
          'activity': 'reading',
          'place': 'home',
          'note': '读一本旧小说',
        },
        // start before wake cutoff: dropped
        {
          'start': '07:00',
          'end': '07:30',
          'activity': 'reading',
          'place': 'home',
          'note': '太早',
        },
        // unknown activity: dropped
        {
          'start': '10:10',
          'end': '10:40',
          'activity': 'napping',
          'place': 'home',
          'note': '不存在',
        },
        // unknown place: dropped
        {
          'start': '10:45',
          'end': '11:15',
          'activity': 'cooking',
          'place': 'moon',
          'note': '不存在',
        },
        {
          'start': '11:20',
          'end': '12:00',
          'activity': 'cooking',
          'place': 'neighborhood',
          'note': '去街区买点菜',
        },
      ],
    });

    final plan = await service.ensurePlanForTick(_owner, ai);
    expect(plan, isNotNull);
    expect(plan!.generatedBy, 'model');
    expect(plan.items.length, 2);
    expect(plan.items.map((item) => item.activity), [
      LifeActivity.reading,
      LifeActivity.cooking,
    ]);
    expect(plan.items.map((item) => item.place), [
      LifeLocation.home,
      LifeLocation.neighborhood,
    ]);
    expect(chat.planCalls, 1);
    // 0–2 small things come from the persona card pool only.
    expect(plan.smallThings.length, inInclusiveRange(0, 2));
    expect(
      plan.smallThings.every((value) => _smallPool.contains(value)),
      isTrue,
    );
    expect(plan.hobbies.length, 2);
    expect(plan.hobbies.map((hobby) => hobby.name), ['读小说', '养多肉']);
    expect(plan.hobbies.every((hobby) => hobby.progress >= 0), isTrue);
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM scheduler_state WHERE owner_id=? AND ai_profile_id=?',
        [_owner, _profile],
      )).single['c'],
      1,
    );
    // Same day never asks the model again.
    final again = await service.ensurePlanForTick(_owner, ai);
    expect(again?.generatedAt, plan.generatedAt);
    expect(chat.planCalls, 1);
    // Hobbies advance at most once per generated day.
    final hobbyProgress = {
      for (final hobby in plan.hobbies) hobby.name: hobby.progress,
    };
    final rows = await db.query(
      'SELECT name,progress FROM life_hobbies WHERE owner_id=? AND ai_profile_id=?',
      [_owner, _profile],
    );
    expect({
      for (final row in rows) row['name']: row['progress'],
    }, hobbyProgress);
  });

  test('模型失败或预算不足退回纯规则计划，之后不再重试', () async {
    final service = scheduler();
    chat.failure = FailureCode.budgetExhausted;
    final plan = await service.ensurePlanForTick(_owner, ai);
    expect(plan, isNotNull);
    expect(plan!.generatedBy, 'rule');
    expect(plan.items, isNotEmpty);
    expect(
      plan.items.every(
        (item) =>
            LifeActivity.values.contains(item.activity) &&
            LifeLocation.values.contains(item.place) &&
            item.end > item.start,
      ),
      isTrue,
    );
    expect(chat.failureCalls, 1);
    final again = await service.ensurePlanForTick(_owner, ai);
    expect(again?.generatedBy, 'rule');
    expect(chat.failureCalls, 1);
  });

  test('开机已过大半天时按当前时间重排剩余日程', () async {
    clock.set(DateTime.utc(2026, 11, 30, 7, 10)); // 15:10 UTC+8
    final service = scheduler();
    chat.planReply = jsonEncode({
      'items': [
        {
          'start': '08:00',
          'end': '09:00',
          'activity': 'reading',
          'place': 'home',
          'note': '上午的时段',
        },
        {
          'start': '15:30',
          'end': '16:30',
          'activity': 'reading',
          'place': 'home',
          'note': '现在之后的时段',
        },
      ],
    });
    final plan = await service.ensurePlanForTick(_owner, ai);
    expect(plan, isNotNull);
    expect(plan!.items.length, 1);
    expect(plan.items.single.start, 15 * 60 + 30);
    expect(plan.generatedBy, 'model');
    expect(chat.lastPlanPrompt, contains('已经过了大半天'));
  });

  test('规则心跳按计划推进，且心跳本身不再调模型', () async {
    _setClockLocal(clock, 9, 5);
    final service = LifeService(
      database: db,
      clock: clock,
      ruleSelector: defaultLifeRuleSelector(random: Random(1)),
      scheduler: scheduler(),
    );
    chat.planReply = jsonEncode({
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
    final first = await service.tickAll();
    expect(first.value.length, 1);
    expect(first.value.single.kind, LifeRecordKind.activity);
    expect(first.value.single.state!.activity, LifeActivity.reading);
    expect(first.value.single.state!.location, LifeLocation.home);
    expect(chat.planCalls, 1);
    chat
      ..planReply = null
      ..failure = FailureCode.modelUnavailable;
    _setClockLocal(clock, 9, 6);
    final second = await service.tickAll();
    expect(second.isOk, isTrue);
    expect(chat.planCalls, 1);
    expect(chat.failureCalls, 0);
  });

  test('关机空档只写一条 gap，不补造关机期间的活动', () async {
    final service = LifeService(
      database: db,
      clock: clock,
      ruleSelector: defaultLifeRuleSelector(random: Random(2)),
      scheduler: scheduler(),
    );
    chat.planReply = jsonEncode({
      'items': [
        {
          'start': '08:00',
          'end': '09:30',
          'activity': 'reading',
          'place': 'home',
          'note': '早上的事',
        },
      ],
    });
    final first = await service.tickAll();
    expect(first.value.single.kind, LifeRecordKind.activity);
    final firstAt = first.value.single.at;
    // Host was offline for eight hours; only one honest gap record is written.
    clock.set(DateTime.utc(2026, 11, 30, 8, 5)); // 16:05 UTC+8
    final gap = await service.tickAll();
    expect(gap.value.single.kind, LifeRecordKind.gap);
    expect(gap.value.single.gapStart, firstAt);
    _setClockLocal(clock, 16, 6);
    final resumed = await service.tickAll();
    expect(resumed.value.single.kind, LifeRecordKind.activity);
    final records = await LifeEngine.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
      ruleSelector: defaultLifeRuleSelector(random: Random(3)),
      gapThreshold: const Duration(minutes: 5),
    ).recentActivity(ai, limit: 50);
    final activities = records.value
        .where((record) => record.kind == LifeRecordKind.activity)
        .toList();
    expect(activities.length, 2);
    expect(
      records.value.where((record) => record.kind == LifeRecordKind.gap).length,
      1,
    );
  });

  test('按需补细节：首次一次模型，之后永久原样返回', () async {
    final service = scheduler();
    chat.planReply = jsonEncode({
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
    final plan = await service.ensurePlanForTick(_owner, ai);
    final activityId = plan!.items.single.id;
    chat.detailReply = '我在窗边翻一本旧小说，读到第三章了。';
    final first = await service.detail(_owner, ai, activityId);
    expect(first.isOk, isTrue);
    expect(first.value, chat.detailReply);
    expect(chat.detailCalls, 1);
    chat.detailReply = '这句话不应该被使用。';
    final second = await service.detail(_owner, ai, activityId);
    expect(second.value, first.value);
    expect(chat.detailCalls, 1);
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM life_activity_details',
      )).single['c'],
      1,
    );
    final missing = await service.detail(_owner, ai, 'la_missing');
    expect(missing.isErr, isTrue);
    expect(missing.failureOrNull!.code, FailureCode.notFound);
  });

  test('跟进可创建、按到期列出并在主动消息后标记已问', () async {
    final service = scheduler();
    final future = clock.now().add(const Duration(hours: 2));
    final created = await service.addFollowup(
      owner: _owner,
      ai: ai,
      what: '下午面试结束后问一句结果',
      dueAt: future,
    );
    expect(created.isOk, isTrue);
    final id = created.value.id;
    var followups = await service.followups(_owner, ai);
    expect(followups.single.id, id);
    expect(followups.single.what, '下午面试结束后问一句结果');
    await service.markFollowupAsked(_owner, ai, id);
    followups = await service.followups(_owner, ai);
    expect(followups, isEmpty);
  });

  test('主动消息上下文取自当天计划和已到期跟进，问过即标记；未来跟进不提前进提示', () async {
    _setClockLocal(clock, 9, 5);
    final service = scheduler();
    chat.planReply = jsonEncode({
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
    await service.ensurePlanForTick(_owner, ai);
    final now = clock.now();
    final due = await service.addFollowup(
      owner: _owner,
      ai: ai,
      what: '面试结果怎么样',
      dueAt: now.subtract(const Duration(minutes: 1)),
    );
    // 未来的跟进不提前进入 prompt（PR-1：去掉提前 12 小时；到期才进提示）。
    final future = await service.addFollowup(
      owner: _owner,
      ai: ai,
      what: '晚上问她电影好不好看',
      dueAt: now.add(const Duration(hours: 2)),
    );
    final context = LifeProactiveContext(scheduler: service);
    final value = await context.contextFor(ownerId: _owner, ai: ai, now: now);
    expect(value, isNotNull);
    expect(value!.planScene, contains('看书'));
    expect(value.planScene, contains('读一本旧小说'));
    expect(value.followupWhat, '面试结果怎么样');
    expect(value.followupId, due.value.id);
    await context.markFollowupAsked(
      ownerId: _owner,
      ai: ai,
      followupId: value.followupId!,
    );
    // 到期跟进已被标记为已问；队列里只剩未来那条，且尚未被问。
    final remaining = await service.followups(_owner, ai);
    expect(remaining.map((item) => item.id), [future.value.id]);
    expect(remaining.single.askedAt, isNull);
    // 只剩未来跟进时，上下文不带跟进（不提前追问）。
    final futureOnly = await context.contextFor(
      ownerId: _owner,
      ai: ai,
      now: now,
    );
    expect(futureOnly, isNotNull);
    expect(futureOnly!.followupWhat, isNull);
    expect(futureOnly.followupId, isNull);
    // 到期后才进入提示。
    clock.advance(const Duration(hours: 3));
    final later = await context.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(later, isNotNull);
    expect(later!.followupWhat, '晚上问她电影好不好看');
    expect(later.followupId, future.value.id);
  });
}

Future<void> _seedPersona(SqliteDatabase db, AesGcmColumnCipher cipher) async {
  final card = <String, Object?>{
    'p0': {'称呼': '她'},
    'p1': {'口吻': '温和'},
    'p2': {'当前心情': '平静'},
    'v2': {
      'life': {
        'routine': '早睡早起，午后看书',
        'hobbies': [
          {'name': '读小说', 'unit': '章'},
          {'name': '养多肉', 'unit': '株'},
        ],
        'places': ['街区', '朋友家'],
        'small_things': _smallPool,
      },
      'voice': {
        'samples': [
          {'user': '在干嘛', 'ai': '在窗边看书呀。'},
        ],
      },
    },
  };
  const version = 1;
  final sealed = cipher.encrypt(
    jsonEncode(card),
    aad: jsonEncode([_owner, _profile, version, 'card']),
  );
  await db.execute(
    '''INSERT INTO persona_cards(owner_id,ai_profile_id,version,locked,encrypted_card)
VALUES(?,?,?,0,?)''',
    [_owner, _profile, version, sealed],
  );
}

void _setClockLocal(FakeClock clock, int hour, int minute) {
  clock.set(
    DateTime.utc(2026, 11, 30, hour, minute).subtract(const Duration(hours: 8)),
  );
}

const _smallPool = ['楼下的猫又来了', '快递到了', '窗外的雨停了'];

final class _FakeChat {
  int planCalls = 0;
  int detailCalls = 0;
  int failureCalls = 0;
  String? planReply;
  String? detailReply;
  FailureCode? failure;
  String lastPlanPrompt = '';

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
    final failure = this.failure;
    if (failure != null) {
      failureCalls++;
      return err(failure, 'fake model failure');
    }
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
