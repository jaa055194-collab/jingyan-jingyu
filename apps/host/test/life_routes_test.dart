import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/life/life_presence.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive_module.dart';
import 'package:jingyu_host/src/ai/life/proactive_history.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:jingyu_host/src/world/sqlite_presence_service.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _other = 'other';
const _ai = 'ai';
const _profile = 'profile';
const _conversation = 'owner-ai-direct-conversation';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late AesGcmColumnCipher cipher;
  late Router router;
  late LifeScheduler scheduler;
  late LifeService lifeService;
  late OwnerModelProactive proactive;
  late String token;
  late Map<String, String> tokens;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('life-routes-');
    clock = FakeClock(DateTime.utc(2026, 11, 30, 1, 5)); // 09:05 UTC+8
    final config = HostConfig(dataDir: directory.path);
    final storage = defaultModules(
      config,
      clock,
    ).whereType<StorageModule>().single;
    db = await SqliteDatabase.open(
      storage.databasePath,
      migrations: storage.migrations,
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i + 7));
    token = base64UrlEncode(
      List<int>.generate(16, (i) => i + 3),
    ).replaceAll('=', '');
    final otherToken = base64UrlEncode(
      List<int>.generate(16, (i) => i + 90),
    ).replaceAll('=', '');
    tokens = {_owner: token, _other: otherToken};
    for (final id in [_owner, _other, _ai]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES (?,?,?,0,0,?,0,0)''',
        [id, id, id == _ai ? 'ai' : 'human', id == _ai ? null : 'fixture'],
      );
    }
    await db.execute("INSERT INTO ai_operator VALUES (?,?)", [_ai, _owner]);
    await db.execute("INSERT INTO ai_profile VALUES (?,?)", [_profile, _ai]);
    final expires = clock
        .now()
        .add(const Duration(days: 30))
        .millisecondsSinceEpoch;
    for (final entry in tokens.entries) {
      final hash = sha256.convert(utf8.encode(entry.value)).toString();
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '${entry.key}-device',
        entry.key,
        'Test device',
        hash,
        expires,
        clock.now().millisecondsSinceEpoch,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '${entry.key}-device',
        sha256.convert(utf8.encode('refresh-${entry.value}')).toString(),
        expires,
      ]);
    }
    await _seedPersona(db, cipher);
    await db.execute(
      '''INSERT INTO owner_model_proactive
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,quiet_start,quiet_end,interval_minutes,conversation_id,chat_revision,nominal_at,due_at,observed_through,daily_limit,changed_at,changed_by)
VALUES(?,?,1,540,480,1380,480,1440,?,1,?,?,?,3,?,?)''',
      [
        _owner,
        _profile,
        _conversation,
        clock.now().millisecondsSinceEpoch,
        clock.now().millisecondsSinceEpoch,
        clock.now().millisecondsSinceEpoch,
        clock.now().toIso8601String(),
        'owner',
      ],
    );

    final chat = _FakeChat();
    scheduler = LifeScheduler(
      database: db,
      cipher: cipher,
      clock: clock,
      chat: chat.call,
    );
    final presence = SqlitePresenceService(database: db, clock: clock);
    final bridge = LifePresenceBridge(
      database: db,
      presence: presence,
      clock: clock,
    );
    lifeService = LifeService(
      database: db,
      clock: clock,
      ruleSelector: defaultLifeRuleSelector(random: Random(4)),
      scheduler: scheduler,
      presenceBridge: bridge,
    );
    final history = ProactiveHistoryStore(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    proactive = OwnerModelProactive(
      database: db,
      messages: SqliteMessageStore(database: db, cipher: cipher, clock: clock),
      clock: clock,
      chat: _unusedChat,
      history: history,
    );
    router = Router()..currentOwner = 'life-test';
    LifeModule(
      database: db,
      clock: clock,
      service: lifeService,
      personaSync: LifePersonaSync(database: db, cipher: cipher, clock: clock),
      scheduler: scheduler,
      presenceBridge: bridge,
      enableTimer: false,
    ).mount(router);
    OwnerModelProactiveModule(proactive, enableTimer: false).mount(router);
    // Generate today's plan and one rule heartbeat so the read routes have data.
    await scheduler.ensurePlanForTick(_owner, ai);
    await lifeService.tickAll();
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
    String? actor = _owner,
  }) async {
    final match = router.match(method, path);
    expect(match, isNotNull, reason: '$method $path is not mounted');
    final bearer = actor == null ? null : tokens[actor];
    return match!.handler(
      HostRequest(
        method: method,
        path: path,
        query: query,
        body: body,
        headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
        principal: actor == null
            ? null
            : Principal(accountId: actor, deviceId: '$actor-device'),
        pathParams: match.pathParams,
      ),
    );
  }

  Future<Map<String, Object?>> ok(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
    String? actor = _owner,
  }) async {
    final response = await call(
      method,
      path,
      body: body,
      query: query,
      actor: actor,
    );
    expect(response.status, 200, reason: '$method $path: ${response.json}');
    return (response.json! as Map).cast<String, Object?>();
  }

  String profilePath(String suffix) => '/api/v1/ai-profiles/$_profile/$suffix';

  test('GET /life 保留旧字段并追加 activityId/place/activities', () async {
    final json = await ok('GET', profilePath('life'));
    expect(json['state'], isA<Map<String, Object?>>());
    expect(json['recent'], isA<List<Object?>>());
    expect(json['policy'], isA<Map<String, Object?>>());
    expect(json['activityId'], isNotNull);
    final place = json['place']! as Map<String, Object?>;
    expect(place['kind'], 'home');
    expect(place['spaceId'], _owner);
    final activities = (json['activities']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(activities, isNotEmpty);
    expect(
      activities.first.keys,
      containsAll(['start', 'end', 'activity', 'place', 'note']),
    );
    expect(activities.first['start'], matches(RegExp(r'^\d{2}:\d{2}$')));
    expect(
      await call('GET', profilePath('life'), actor: null),
      isA<HostResponse>().having((r) => r.status, 'status', 401),
    );
    expect((await call('GET', profilePath('life'), actor: _other)).status, 404);
  });

  test('GET /life/plan 返回日程/小事/爱好/跟进', () async {
    final json = await ok('GET', profilePath('life/plan'));
    expect(json['day'], '2026-11-30');
    expect(json['generatedAt'], isA<String>());
    final items = (json['items']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(items, isNotEmpty);
    expect(
      items.first.keys,
      containsAll(['start', 'end', 'activity', 'place', 'note']),
    );
    expect(items.first['place'], isIn(['home', 'street', 'friend', 'villa']));
    expect(json['smallThings'], isA<List<Object?>>());
    final hobbies = (json['hobbies']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(hobbies.first.keys, containsAll(['name', 'unit', 'progress']));
    expect(json['followups'], isA<List<Object?>>());
    expect(
      (await call('GET', profilePath('life/plan'), actor: _other)).status,
      404,
    );
    expect(
      (await call('GET', profilePath('life/plan'), actor: null)).status,
      401,
    );
  });

  test('POST /life/detail 幂等返回详情，坏请求与未知活动正确报错', () async {
    final life = await ok('GET', profilePath('life'));
    final activityId = life['activityId']! as String;
    final first = await ok(
      'POST',
      profilePath('life/detail'),
      body: {'activityId': activityId},
    );
    expect(first['activityId'], activityId);
    expect(first['detail'], isA<String>());
    final second = await ok(
      'POST',
      profilePath('life/detail'),
      body: {'activityId': activityId},
    );
    expect(second['detail'], first['detail']);
    expect(
      (await call('POST', profilePath('life/detail'), body: {'bad': 1})).status,
      400,
    );
    expect(
      (await call(
        'POST',
        profilePath('life/detail'),
        body: {'activityId': 'la_missing'},
      )).status,
      404,
    );
    expect(
      (await call(
        'POST',
        profilePath('life/detail'),
        body: {'activityId': activityId},
        actor: null,
      )).status,
      401,
    );
  });

  test('主动消息 GET 带 actor/changedAt/reason，history/revert 路由可用', () async {
    final settingsPath = profilePath('owner-model-proactive');
    var settings = await ok('GET', settingsPath);
    expect(settings['actor'], isNull);
    expect(settings.containsKey('changedAt'), isTrue);
    expect(settings.containsKey('reason'), isTrue);
    expect(settings['dailyLimit'], 3);

    final adjusted = await proactive.selfAdjust(
      owner: _owner,
      ai: ai,
      expectedRevision: 1,
      reason: '想多陪你一点',
      dailyLimit: 2,
      intervalMinutes: 120,
    );
    expect(adjusted.isOk, isTrue);
    settings = await ok('GET', settingsPath);
    expect(settings['actor'], 'self');
    expect(settings['reason'], '想多陪你一点');
    expect(settings['dailyLimit'], 2);

    var history = await ok('GET', profilePath('owner-model-proactive/history'));
    var items = (history['items']! as List).cast<Map<String, Object?>>();
    expect(items.single['revision'], 2);
    expect(items.single['actor'], 'self');
    expect(items.single['reason'], '想多陪你一点');
    expect(items.single['before'], isA<Map<String, Object?>>());
    expect(items.single['after'], isA<Map<String, Object?>>());

    final reverted = await ok(
      'POST',
      profilePath('owner-model-proactive/revert'),
      body: {'targetRevision': 2, 'expectedRevision': 2},
    );
    expect(reverted['revision'], 3);
    expect(reverted['actor'], 'owner');
    history = await ok('GET', profilePath('owner-model-proactive/history'));
    items = (history['items']! as List).cast<Map<String, Object?>>();
    expect(items.length, 2);
    expect(items.first['reason'], '回滚到版本 2');

    expect(
      (await call(
        'POST',
        profilePath('owner-model-proactive/revert'),
        body: {'targetRevision': 1},
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        profilePath('owner-model-proactive/history'),
        actor: _other,
      )).status,
      404,
    );
    expect(
      (await call(
        'GET',
        profilePath('owner-model-proactive/history'),
        actor: null,
      )).status,
      401,
    );
  });

  test('她自主调整后客户端 GET 可见 actor/reason 与当前值', () async {
    for (final entry in [
      (seq: 1, at: DateTime.utc(2025, 12, 31, 1)),
      (seq: 2, at: DateTime.utc(2026, 1, 1, 1)),
    ]) {
      await db.execute(
        '''INSERT INTO messages
(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at)
VALUES(?,?,?,?,?,'text','encrypted-body',?)''',
        [
          'auto-${entry.seq}',
          _conversation,
          entry.seq,
          _ai,
          'mp_${entry.seq}',
          entry.at.toIso8601String(),
        ],
      );
    }
    final adjusted = await proactive.autoAdjustNow(owner: _owner, ai: ai);
    expect(adjusted.isOk, isTrue);
    expect(adjusted.value['changed'], true);
    final settings = await ok('GET', profilePath('owner-model-proactive'));
    expect(settings['actor'], 'self');
    expect(settings['reason'], '主人两天没回，先少打扰一点');
    expect(settings['dailyLimit'], 1);
    expect(settings['changedAt'], isA<String>());
    final history = await ok(
      'GET',
      profilePath('owner-model-proactive/history'),
    );
    final items = (history['items']! as List).cast<Map<String, Object?>>();
    expect(items.length, 1);
    expect(items.single['actor'], 'self');
    expect(items.single['reason'], '主人两天没回，先少打扰一点');
  });
}

Future<void> _seedPersona(SqliteDatabase db, AesGcmColumnCipher cipher) async {
  const version = 1;
  final card = <String, Object?>{
    'p0': {'称呼': '她'},
    'p1': {'口吻': '温和'},
    'p2': {'当前心情': '平静'},
    'v2': {
      'life': {
        'routine': '早睡早起',
        'hobbies': [
          {'name': '读小说', 'unit': '章'},
        ],
        'places': ['街区'],
        'small_things': ['楼下的猫又来了', '快递到了'],
      },
      'voice': {
        'samples': [
          {'user': '在干嘛', 'ai': '在窗边看书呀。'},
        ],
      },
    },
  };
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

final class _FakeChat {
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
      return Ok(
        ChatCompletion(
          text: jsonEncode({
            'items': [
              {
                'start': '09:00',
                'end': '10:00',
                'activity': 'reading',
                'place': 'home',
                'note': '读一本旧小说',
              },
            ],
          }),
          inputTokens: 1,
          outputTokens: 1,
          totalTokens: 2,
        ),
      );
    }
    if (requestId.startsWith('ld_')) {
      return Ok(
        ChatCompletion(
          text: '我在窗边翻一本旧小说，读到第三章。',
          inputTokens: 1,
          outputTokens: 1,
          totalTokens: 2,
        ),
      );
    }
    return err(FailureCode.modelUnavailable, 'unexpected request');
  }
}

Future<Result<ChatCompletion>> _unusedChat({
  required String ownerId,
  required AiId ai,
  required List<ChatTurn> turns,
  required String requestId,
  required BudgetLayer layer,
  required TrustedChatContext context,
  int? maxTokens,
  String? expectedProviderId,
  String? expectedModel,
}) async => err(FailureCode.modelUnavailable, 'not used');
