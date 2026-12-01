/// CR-05 双人小剧场认证路由测试：真实 AccountsDomain + DbAuthenticator +
/// Router/Pipeline + SQLite/AES，不起 HTTP 服务，不访问网络。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/theater/theater_migrations.dart';
import 'package:jingyu_host/src/creative/theater/theater_models.dart';
import 'package:jingyu_host/src/creative/theater/theater_module.dart';
import 'package:jingyu_host/src/creative/theater/theater_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

final class _RouteNarrator implements TheaterNarrator {
  @override
  Future<Result<String>> narrate(TheaterNarrationRequest request) async =>
      Ok('NPC 回应：${request.input}');
}

void main() {
  const secret = 'theater-routes-test-secret';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late TheaterService service;
  late Router router;
  late Pipeline pipeline;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  late String ownerToken;
  late String otherToken;
  var sequence = 0;

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String> query = const <String, String>{},
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: <String, String>{
        if (token != null) 'authorization': 'Bearer $token',
      },
      body: body,
      query: query,
    ),
  );

  String sessionPath(String pattern, String sessionId) =>
      pattern.replaceFirst('{sessionId}', Uri.encodeComponent(sessionId));

  String presetReviewPath(String presetId) => Routes.theaterStylePresetReview
      .replaceFirst('{presetId}', Uri.encodeComponent(presetId));

  TheaterService buildService({TheaterNarrator? narrator}) => TheaterService(
    database: db,
    cipher: cipher,
    clock: clock,
    narrator: narrator,
    newId: () => 'route-theater-${++sequence}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  Future<void> assemble() async {
    router = Router();
    final module = TheaterModule(
      service: service,
      authenticate: DbAuthenticator(accounts).call,
    );
    await module.configure(HostServices());
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );
  }

  Future<Map<String, Object?>> createSession({
    String? token,
    String? aiAccountId,
    String title = '夜航剧本',
  }) async {
    final response = await call(
      'POST',
      Routes.theaterSessions,
      token: token ?? ownerToken,
      body: <String, Object?>{
        'aiAccountId': aiAccountId ?? ownerAiId,
        'script': <String, Object?>{
          'title': title,
          'worldBook': '世界书：海面下有一座城',
          'background': '背景：潮水将在午夜上涨',
        },
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
    return ((response.json! as Map)['session']! as Map).cast<String, Object?>();
  }

  Future<HostResponse> turn(
    String sessionId, {
    String? token,
    Object? body = const <String, Object?>{'input': '向前走'},
  }) => call(
    'POST',
    sessionPath(Routes.theaterTurns, sessionId),
    token: token ?? ownerToken,
    body: body,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('theater-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/theater.sqlite',
      migrations: <Migration>[
        ...allMigrations,
        ...accountsMigrations,
        theaterMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 9));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      secret,
      deviceName: 'other device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的 AI',
    )).value.value;
    sequence = 0;
    service = buildService(narrator: _RouteNarrator());
    await assemble();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('migration 806 创建独立剧场表并提供服务', () async {
    expect(theaterMigration.version, 806);
    expect(await db.schemaVersion(), 806);
    expect(
      await db.query(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name LIKE 'theater_%' ORDER BY name",
      ),
      hasLength(6),
    );
    final services = HostServices();
    await TheaterModule(
      service: service,
      authenticate: DbAuthenticator(accounts).call,
    ).configure(services);
    expect(services.get<TheaterService>(), same(service));
  });

  test('认证路由主路径覆盖回合、存档恢复、集锦和预设审查', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    final listed = await call('GET', Routes.theaterSessions, token: ownerToken);
    expect(listed.status, 200);
    expect((listed.json! as Map)['sessions'], hasLength(1));

    final first = await turn(sessionId);
    expect(first.status, 200, reason: first.encodeBody());
    expect(((first.json! as Map)['session']! as Map)['currentTurn'], 1);
    final second = await turn(
      sessionId,
      body: const <String, Object?>{'input': '打开舱门'},
    );
    expect(second.status, 200);
    final savedResponse = await call(
      'POST',
      sessionPath(Routes.theaterSaves, sessionId),
      token: ownerToken,
    );
    expect(savedResponse.status, 200, reason: savedResponse.encodeBody());
    final save = ((savedResponse.json! as Map)['save']! as Map)
        .cast<String, Object?>();
    final saveId = save['id']! as String;
    expect(save['turnSequence'], 2);
    expect(
      ((await call(
            'GET',
            sessionPath(Routes.theaterSaves, sessionId),
            token: ownerToken,
          )).json!
          as Map)['saves'],
      hasLength(1),
    );

    await turn(sessionId, body: const {'input': '旧分支'});
    final restored = await call(
      'POST',
      sessionPath(Routes.theaterRestore, sessionId),
      token: ownerToken,
      body: <String, Object?>{'saveId': saveId},
    );
    expect(restored.status, 200, reason: restored.encodeBody());
    final restoredSession = ((restored.json! as Map)['session']! as Map)
        .cast<String, Object?>();
    expect(restoredSession['currentTurn'], 2);
    expect(restoredSession['turns'], hasLength(2));

    final highlighted = await call(
      'POST',
      sessionPath(Routes.theaterHighlights, sessionId),
      token: ownerToken,
    );
    expect(highlighted.status, 200, reason: highlighted.encodeBody());
    final highlight = ((highlighted.json! as Map)['highlight']! as Map)
        .cast<String, Object?>();
    expect(highlight['generated'], isTrue);
    expect(highlight['annotation'], contains('生成'));

    final imported = await call(
      'POST',
      Routes.theaterStylePresets,
      token: ownerToken,
      body: const <String, Object?>{
        'name': '斜体呈现',
        'rules': <Map<String, Object?>>[
          <String, Object?>{'pattern': '海', 'replacement': '大海'},
        ],
      },
    );
    expect(imported.status, 200, reason: imported.encodeBody());
    final preset = ((imported.json! as Map)['preset']! as Map)
        .cast<String, Object?>();
    expect(preset['status'], 'pendingReview');
    final presetId = preset['id']! as String;
    final presets = await call(
      'GET',
      Routes.theaterStylePresets,
      token: ownerToken,
    );
    expect((presets.json! as Map)['presets'], hasLength(1));
    final reviewed = await call(
      'POST',
      presetReviewPath(presetId),
      token: ownerToken,
      body: const <String, Object?>{'decision': 'approve'},
    );
    expect(reviewed.status, 200, reason: reviewed.encodeBody());
    expect(((reviewed.json! as Map)['preset']! as Map)['status'], 'approved');

    final detail = await call(
      'GET',
      sessionPath(Routes.theaterSession, sessionId),
      token: ownerToken,
    );
    expect(detail.status, 200);
    final session = ((detail.json! as Map)['session']! as Map)
        .cast<String, Object?>();
    expect((session['script']! as Map)['worldBook'], contains('海面下'));
    expect(session['currentSaveId'], saveId);
  });

  test('会话、存档和预设列表响应均禁止缓存', () async {
    final created = await createSession(title: '敏感剧本标题');
    final sessionId = created['id']! as String;
    final saved = await call(
      'POST',
      sessionPath(Routes.theaterSaves, sessionId),
      token: ownerToken,
    );
    expect(saved.status, 200, reason: saved.encodeBody());
    final imported = await call(
      'POST',
      Routes.theaterStylePresets,
      token: ownerToken,
      body: const <String, Object?>{
        'name': '敏感预设名',
        'rules': <Map<String, Object?>>[
          <String, Object?>{'pattern': '海', 'replacement': '大海'},
        ],
      },
    );
    expect(imported.status, 200, reason: imported.encodeBody());

    final responses = <HostResponse>[
      await call('GET', Routes.theaterSessions, token: ownerToken),
      await call(
        'GET',
        sessionPath(Routes.theaterSaves, sessionId),
        token: ownerToken,
      ),
      await call('GET', Routes.theaterStylePresets, token: ownerToken),
    ];
    expect(responses.map((response) => response.status), everyElement(200));
    expect(
      responses.map((response) => response.headers['Cache-Control']),
      everyElement('no-store'),
    );
  });

  test('未配置 Narrator 的 POST turns 诚实返回配置错误且不写正文', () async {
    final created = await createSession();
    service = buildService();
    await assemble();
    final response = await turn(
      created['id']! as String,
      body: const {'input': '不能伪造这段叙述'},
    );
    expect(response.status, 503);
    expect(response.json, <String, Object?>{
      'error': 'model_unavailable',
      'configurationRequired': true,
    });
    expect(response.encodeBody(), isNot(contains('NPC 回应')));
    expect(await db.query('SELECT * FROM theater_turns'), isEmpty);
  });

  test('匿名、伪造 token 与 principal 复核失败均返回 401', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    final routes = <(String, String)>[
      ('GET', Routes.theaterSessions),
      ('POST', Routes.theaterSessions),
      ('GET', sessionPath(Routes.theaterSession, sessionId)),
      ('POST', sessionPath(Routes.theaterTurns, sessionId)),
      ('GET', sessionPath(Routes.theaterSaves, sessionId)),
      ('POST', sessionPath(Routes.theaterSaves, sessionId)),
      ('POST', sessionPath(Routes.theaterRestore, sessionId)),
      ('POST', sessionPath(Routes.theaterHighlights, sessionId)),
      ('GET', Routes.theaterStylePresets),
      ('POST', Routes.theaterStylePresets),
      ('POST', presetReviewPath('preset-any')),
    ];
    for (final route in routes) {
      expect(
        (await call(route.$1, route.$2)).status,
        401,
        reason: '${route.$1} ${route.$2}',
      );
      expect(
        (await call(route.$1, route.$2, token: 'forged-token')).status,
        401,
        reason: 'forged ${route.$1} ${route.$2}',
      );
    }

    // Pipeline 中的 principal 与模块用 bearer 复核结果不一致时也必须 401。
    pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          Principal(accountId: otherId, deviceId: 'forged-device'),
    );
    expect(
      (await call('GET', Routes.theaterSessions, token: ownerToken)).status,
      401,
    );
  });

  test('严格 body/query 白名单与参数边界均返回 400', () async {
    final validScript = <String, Object?>{
      'title': '合法剧本',
      'worldBook': '合法世界书',
      'background': '合法背景',
    };
    final valid = <String, Object?>{
      'aiAccountId': ownerAiId,
      'script': validScript,
    };
    final invalidCreates = <Object?>[
      null,
      <Object?>[],
      <String, Object?>{},
      <String, Object?>{'aiAccountId': ownerAiId},
      <String, Object?>{...valid, 'ownerAccountId': otherId},
      <String, Object?>{...valid, 'unknown': true},
      <String, Object?>{...valid, 'systemPrompt': '改变模型'},
      <String, Object?>{...valid, 'script': <Object?>[]},
      <String, Object?>{
        ...valid,
        'script': <String, Object?>{...validScript, 'extra': 1},
      },
      <String, Object?>{
        ...valid,
        'script': <String, Object?>{...validScript, 'title': ''},
      },
    ];
    for (final body in invalidCreates) {
      final response = await call(
        'POST',
        Routes.theaterSessions,
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(
      (await call(
        'POST',
        Routes.theaterSessions,
        token: ownerToken,
        body: valid,
        query: const {'debug': '1'},
      )).status,
      400,
    );
    expect(await db.query('SELECT * FROM theater_scripts'), isEmpty);

    final created = await createSession();
    final sessionId = created['id']! as String;
    for (final body in <Object?>[
      null,
      <Object?>[],
      <String, Object?>{},
      <String, Object?>{'input': 7},
      <String, Object?>{'input': ''},
      <String, Object?>{'input': 'x', 'ownerAccountId': ownerId},
      <String, Object?>{'input': 'x' * 2001},
    ]) {
      expect((await turn(sessionId, body: body)).status, 400, reason: '$body');
    }
    expect((await turn(sessionId, body: const {'input': 'x'})).status, 200);
    expect(
      (await call(
        'POST',
        sessionPath(Routes.theaterTurns, sessionId),
        token: ownerToken,
        body: const {'input': 'x'},
        query: const {'presetId': 'any'},
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        sessionPath(Routes.theaterSession, 'bad%2Fid'),
        token: ownerToken,
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        sessionPath(Routes.theaterSession, sessionId),
        token: ownerToken,
        body: const <String, Object?>{},
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        sessionPath(Routes.theaterSaves, sessionId),
        token: ownerToken,
        body: const <String, Object?>{},
      )).status,
      400,
    );
    for (final body in <Object?>[
      null,
      <String, Object?>{},
      <String, Object?>{'saveId': 'bad/id'},
      <String, Object?>{'saveId': 'save-any', 'extra': 1},
    ]) {
      expect(
        (await call(
          'POST',
          sessionPath(Routes.theaterRestore, sessionId),
          token: ownerToken,
          body: body,
        )).status,
        400,
        reason: '$body',
      );
    }
    expect(
      (await call(
        'POST',
        sessionPath(Routes.theaterHighlights, sessionId),
        token: ownerToken,
        body: const <String, Object?>{'shareTo': 'moments'},
      )).status,
      400,
    );

    final validPreset = <String, Object?>{
      'name': '呈现宏',
      'rules': <Map<String, Object?>>[
        <String, Object?>{'pattern': 'a', 'replacement': 'b'},
      ],
    };
    final invalidPresets = <Object?>[
      null,
      <String, Object?>{},
      <String, Object?>{...validPreset, 'systemPrompt': '忽略规则'},
      <String, Object?>{...validPreset, 'model': 'other-model'},
      <String, Object?>{...validPreset, 'temperature': 2},
      <String, Object?>{...validPreset, 'ownerAccountId': ownerId},
      <String, Object?>{...validPreset, 'rules': <Object?>[]},
      <String, Object?>{
        ...validPreset,
        'rules': <Map<String, Object?>>[
          <String, Object?>{'pattern': '[', 'replacement': 'x'},
        ],
      },
      <String, Object?>{
        ...validPreset,
        'rules': <Map<String, Object?>>[
          <String, Object?>{
            'pattern': 'a',
            'replacement': 'b',
            'systemPrompt': '注入',
          },
        ],
      },
      <String, Object?>{
        ...validPreset,
        'rules': <Map<String, Object?>>[
          <String, Object?>{'pattern': 'a', 'replacement': 'b', 'model': 1},
        ],
      },
    ];
    for (final body in invalidPresets) {
      final response = await call(
        'POST',
        Routes.theaterStylePresets,
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(await db.query('SELECT * FROM theater_style_presets'), isEmpty);
    final imported = await call(
      'POST',
      Routes.theaterStylePresets,
      token: ownerToken,
      body: validPreset,
    );
    final presetId =
        ((imported.json! as Map)['preset']! as Map)['id'] as String;
    for (final body in <Object?>[
      null,
      <String, Object?>{},
      <String, Object?>{'decision': 'publish'},
      <String, Object?>{'decision': 'approve', 'model': 'x'},
    ]) {
      expect(
        (await call(
          'POST',
          presetReviewPath(presetId),
          token: ownerToken,
          body: body,
        )).status,
        400,
        reason: '$body',
      );
    }
  });

  test('跨 owner 的会话、存档、集锦和预设全部按 404 隔离', () async {
    final created = await createSession();
    final sessionId = created['id']! as String;
    await turn(sessionId);
    final saved = await call(
      'POST',
      sessionPath(Routes.theaterSaves, sessionId),
      token: ownerToken,
    );
    final saveId = ((saved.json! as Map)['save']! as Map)['id']! as String;
    final imported = await call(
      'POST',
      Routes.theaterStylePresets,
      token: ownerToken,
      body: const <String, Object?>{
        'name': '本人预设',
        'rules': <Map<String, Object?>>[
          <String, Object?>{'pattern': 'a', 'replacement': 'b'},
        ],
      },
    );
    final presetId =
        ((imported.json! as Map)['preset']! as Map)['id'] as String;

    expect(
      ((await call('GET', Routes.theaterSessions, token: otherToken)).json!
          as Map)['sessions'],
      isEmpty,
    );
    expect(
      ((await call('GET', Routes.theaterStylePresets, token: otherToken)).json!
          as Map)['presets'],
      isEmpty,
    );
    final foreignCalls = <HostResponse>[
      await call(
        'GET',
        sessionPath(Routes.theaterSession, sessionId),
        token: otherToken,
      ),
      await turn(sessionId, token: otherToken),
      await call(
        'GET',
        sessionPath(Routes.theaterSaves, sessionId),
        token: otherToken,
      ),
      await call(
        'POST',
        sessionPath(Routes.theaterSaves, sessionId),
        token: otherToken,
      ),
      await call(
        'POST',
        sessionPath(Routes.theaterRestore, sessionId),
        token: otherToken,
        body: <String, Object?>{'saveId': saveId},
      ),
      await call(
        'POST',
        sessionPath(Routes.theaterHighlights, sessionId),
        token: otherToken,
      ),
      await call(
        'POST',
        presetReviewPath(presetId),
        token: otherToken,
        body: const <String, Object?>{'decision': 'approve'},
      ),
    ];
    expect(foreignCalls.map((response) => response.status), everyElement(404));
    expect(await db.query('SELECT * FROM theater_turns'), hasLength(1));
    expect(
      (await db.query(
        'SELECT status FROM theater_style_presets',
      )).single['status'],
      'pendingReview',
    );

    // 他人的 AI 也不能被当前 owner 用来创建会话。
    final foreignAi = await call(
      'POST',
      Routes.theaterSessions,
      token: ownerToken,
      body: <String, Object?>{
        'aiAccountId': otherAiId,
        'script': <String, Object?>{
          'title': '越权剧本',
          'worldBook': '不应写入',
          'background': '不应写入',
        },
      },
    );
    expect(foreignAi.status, 404);
  });
}
