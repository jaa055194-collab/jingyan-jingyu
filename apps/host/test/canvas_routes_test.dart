/// CR-01 灵魂画布认证 HTTP 路由测试：真实 AccountsDomain + DbAuthenticator +
/// Router/Pipeline/SQLite/AES，覆盖双端差集主路径、参与粒度、共创导出、
/// 匿名/伪造 401、跨 owner 404、body/query 白名单与非法参数 400。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_migrations.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_module.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_service.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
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

const _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  privateConversationMigration,
  canvasMigration,
];

void main() {
  const password = 'canvas-routes-test-password';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late CanvasService service;
  late CanvasModule module;
  late Pipeline pipeline;
  late String ownerToken;
  late String ownerSecondToken;
  late String otherToken;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  var nextId = 0;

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

  String sessionPath(String pattern, String id) =>
      pattern.replaceFirst('{sessionId}', Uri.encodeComponent(id));

  Map<String, Object?> stroke(
    String clientStrokeId, {
    String color = '#336699',
    String tool = 'pen',
    List<Object?>? points,
  }) => <String, Object?>{
    'clientStrokeId': clientStrokeId,
    'color': color,
    'tool': tool,
    'points':
        points ??
        <Object?>[
          <String, Object?>{'x': 12.5, 'y': -7.25},
          <String, Object?>{'x': 13, 'y': 8},
        ],
  };

  Future<Map<String, Object?>> createSession({
    String? token,
    String? aiAccountId,
    String? conversationId = 'conversation-canvas-1',
  }) async {
    final response = await call(
      'POST',
      Routes.canvasSessions,
      token: token ?? ownerToken,
      body: <String, Object?>{
        'aiAccountId': aiAccountId ?? ownerAiId,
        'conversationId': conversationId,
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
    final body = (response.json! as Map).cast<String, Object?>();
    return (body['session']! as Map).cast<String, Object?>();
  }

  Future<Map<String, Object?>> append(
    String sessionId,
    List<Object?> strokes, {
    String? token,
  }) async {
    final response = await call(
      'POST',
      sessionPath(Routes.canvasStrokes, sessionId),
      token: token ?? ownerToken,
      body: <String, Object?>{'strokes': strokes},
    );
    expect(response.status, 200, reason: response.encodeBody());
    return (response.json! as Map).cast<String, Object?>();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('canvas-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/canvas.sqlite',
      migrations: _migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 2));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 1, 2, 3));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    ownerSecondToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device-2',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;

    nextId = 0;
    Future<void> addDirect(String id, String a, String b) {
      final low = a.compareTo(b) < 0 ? a : b;
      final high = low == a ? b : a;
      return db.execute(
        'INSERT INTO direct_conversations(id,account_low,account_high,created_at)'
        ' VALUES(?,?,?,0)',
        <Object?>[id, low, high],
      );
    }

    await addDirect('conversation-canvas-1', ownerId, ownerAiId);
    await addDirect('conversation-other', otherId, otherAiId);
    service = CanvasService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'canvas-route-${++nextId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    module = CanvasModule(
      service: service,
      authenticate: DbAuthenticator(accounts).call,
    );
    final services = HostServices();
    await module.configure(services);
    expect(services.get<CanvasService>(), same(service));
    final router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'authenticated main path syncs two polling endpoints, changes participation and exports co-created manifest',
    () async {
      final created = await createSession();
      final sessionId = created['id']! as String;
      expect(created['aiAccountId'], ownerAiId);
      expect(created['conversationId'], 'conversation-canvas-1');
      expect(created['participation'], 'off');
      expect(created['lastSeq'], 0);
      expect(await db.schemaVersion(), greaterThanOrEqualTo(804));
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=804',
        ),
        hasLength(1),
      );

      final listed = await call(
        'GET',
        Routes.canvasSessions,
        token: ownerToken,
      );
      expect(listed.status, 200);
      expect(listed.headers['Cache-Control'], 'no-store');
      final sessions = ((listed.json! as Map)['sessions']! as List)
          .cast<Map<String, Object?>>();
      expect(sessions, <Map<String, Object?>>[created]);
      final metadata = await call(
        'GET',
        sessionPath(Routes.canvasSession, sessionId),
        token: ownerToken,
      );
      expect(metadata.status, 200);
      expect((metadata.json! as Map)['session'], created);

      final first = await append(sessionId, <Object?>[
        stroke('route-client-1'),
      ]);
      final second = await append(sessionId, <Object?>[
        stroke('route-client-2'),
      ]);
      final firstStroke = (first['strokes']! as List).single;
      final secondStroke = (second['strokes']! as List).single;
      expect((firstStroke as Map)['seq'], 1);
      expect((secondStroke as Map)['seq'], 2);

      final incremental = await call(
        'GET',
        sessionPath(Routes.canvasStrokes, sessionId),
        token: ownerToken,
        query: const <String, String>{'afterSeq': '1', 'limit': '10'},
      );
      expect(incremental.status, 200, reason: incremental.encodeBody());
      final incrementalBody = (incremental.json! as Map)
          .cast<String, Object?>();
      expect(incrementalBody['strokes'], <Object?>[secondStroke]);
      expect(incrementalBody['lastSeq'], 2);

      // 同一 owner 的两台真实登录设备必须取得同一服务端权威内容。
      final endpointA = await call(
        'GET',
        sessionPath(Routes.canvasStrokes, sessionId),
        token: ownerToken,
      );
      final endpointB = await call(
        'GET',
        sessionPath(Routes.canvasStrokes, sessionId),
        token: ownerSecondToken,
      );
      expect(endpointA.status, 200);
      expect(endpointB.json, endpointA.json);
      expect((endpointB.json! as Map)['strokes'], <Object?>[
        firstStroke,
        secondStroke,
      ]);

      final participation = await call(
        'PUT',
        sessionPath(Routes.canvasParticipation, sessionId),
        token: ownerToken,
        body: const <String, Object?>{'mode': 'perStroke'},
      );
      expect(participation.status, 200, reason: participation.encodeBody());
      expect(
        ((participation.json! as Map)['session']! as Map)['participation'],
        'perStroke',
      );

      final exported = await call(
        'POST',
        sessionPath(Routes.canvasExport, sessionId),
        token: ownerToken,
      );
      expect(exported.status, 200, reason: exported.encodeBody());
      final manifest = ((exported.json! as Map)['export']! as Map)
          .cast<String, Object?>();
      expect(manifest['coCreated'], isTrue);
      expect(manifest['watermarkText'], '共创');
      expect(manifest['strokeCount'], 2);
      expect(manifest['exportedAt'], '2026-12-02T01:02:03.000Z');
      expect(manifest['manifestKind'], 'canvas-stroke-manifest-v1');
      expect(manifest.containsKey('imageBytes'), isFalse);
      final storedExport = (await db.query(
        'SELECT * FROM canvas_exports',
      )).single;
      expect(storedExport['co_created'], 1);
      expect(storedExport['watermark_text'], '共创');
      expect(storedExport['stroke_count'], 2);
    },
  );

  test(
    'anonymous and forged credentials receive 401 on every canvas route',
    () async {
      final routes = <(String, String)>[
        ('GET', Routes.canvasSessions),
        ('POST', Routes.canvasSessions),
        ('GET', sessionPath(Routes.canvasSession, 'missing')),
        ('GET', sessionPath(Routes.canvasStrokes, 'missing')),
        ('POST', sessionPath(Routes.canvasStrokes, 'missing')),
        ('PUT', sessionPath(Routes.canvasParticipation, 'missing')),
        ('POST', sessionPath(Routes.canvasExport, 'missing')),
      ];
      for (final token in <String?>[null, 'forged-token']) {
        for (final (method, path) in routes) {
          final response = await call(method, path, token: token);
          expect(response.status, 401, reason: '$token $method $path');
        }
      }
      expect(await db.query('SELECT * FROM canvas_sessions'), isEmpty);
    },
  );

  test(
    'strict body and query validation returns 400 and does not write',
    () async {
      final validCreate = <String, Object?>{
        'aiAccountId': ownerAiId,
        'conversationId': null,
      };
      final badCreates = <Object?>[
        null,
        <Object?>[],
        <String, Object?>{},
        <String, Object?>{'aiAccountId': ownerAiId, 'extra': true},
        <String, Object?>{...validCreate, 'ownerAccountId': otherId},
        <String, Object?>{...validCreate, 'aiAccountId': 7},
        <String, Object?>{...validCreate, 'aiAccountId': 'bad/id'},
        <String, Object?>{...validCreate, 'conversationId': 7},
        <String, Object?>{...validCreate, 'conversationId': 'bad/id'},
        // 不存在或属于他人/其它账号对的会话 id 一律拒绝。
        <String, Object?>{
          ...validCreate,
          'conversationId': 'conversation-unknown',
        },
        <String, Object?>{
          ...validCreate,
          'conversationId': 'conversation-other',
        },
      ];
      for (final body in badCreates) {
        final response = await call(
          'POST',
          Routes.canvasSessions,
          token: ownerToken,
          body: body,
        );
        expect(response.status, 400, reason: '$body ${response.encodeBody()}');
      }
      for (final ai in <String>[otherId, otherAiId, 'missing']) {
        final response = await call(
          'POST',
          Routes.canvasSessions,
          token: ownerToken,
          body: <String, Object?>{...validCreate, 'aiAccountId': ai},
        );
        expect(response.status, 404);
      }
      expect(
        (await call(
          'POST',
          Routes.canvasSessions,
          token: ownerToken,
          query: const <String, String>{'debug': '1'},
          body: validCreate,
        )).status,
        400,
      );
      expect(
        (await call(
          'GET',
          Routes.canvasSessions,
          token: ownerToken,
          query: <String, String>{'owner': otherId},
        )).status,
        400,
      );
      expect(
        (await call(
          'GET',
          Routes.canvasSessions,
          token: ownerToken,
          body: const <String, Object?>{},
        )).status,
        400,
      );
      expect(await db.query('SELECT * FROM canvas_sessions'), isEmpty);

      final sessionId = (await createSession())['id']! as String;
      final strokesPath = sessionPath(Routes.canvasStrokes, sessionId);
      final validStroke = stroke('valid-client');
      final badBatches = <Object?>[
        null,
        <Object?>[],
        <String, Object?>{},
        <String, Object?>{'strokes': <Object?>[]},
        <String, Object?>{'strokes': validStroke},
        <String, Object?>{
          'strokes': <Object?>[validStroke],
          'actorId': ownerId,
        },
        <String, Object?>{
          'strokes': <Object?>[
            <String, Object?>{...validStroke, 'extra': 1},
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[
            <String, Object?>{...validStroke}..remove('color'),
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[stroke('bad id!')],
        },
        <String, Object?>{
          'strokes': <Object?>[stroke('bad-color', color: 'red')],
        },
        <String, Object?>{
          'strokes': <Object?>[stroke('bad-tool', tool: 'crayon')],
        },
        <String, Object?>{
          'strokes': <Object?>[stroke('no-points', points: <Object?>[])],
        },
        <String, Object?>{
          'strokes': <Object?>[
            stroke(
              'too-many-points',
              points: List<Object?>.generate(
                2049,
                (i) => <String, Object?>{'x': i, 'y': i},
              ),
            ),
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[
            stroke(
              'bad-point',
              points: <Object?>[
                <String, Object?>{'x': '1', 'y': 2},
              ],
            ),
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[
            stroke(
              'extra-point',
              points: <Object?>[
                <String, Object?>{'x': 1, 'y': 2, 'z': 3},
              ],
            ),
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[
            stroke(
              'nan',
              points: <Object?>[
                <String, Object?>{'x': double.nan, 'y': 2},
              ],
            ),
          ],
        },
        <String, Object?>{
          'strokes': <Object?>[
            stroke(
              'infinity',
              points: <Object?>[
                <String, Object?>{'x': 1, 'y': double.infinity},
              ],
            ),
          ],
        },
        <String, Object?>{
          'strokes': List<Object?>.generate(51, (i) => stroke('client-$i')),
        },
      ];
      for (final body in badBatches) {
        final response = await call(
          'POST',
          strokesPath,
          token: ownerToken,
          body: body,
        );
        expect(response.status, 400, reason: '$body ${response.encodeBody()}');
      }
      for (final query in <Map<String, String>>[
        const <String, String>{'unknown': '1'},
        const <String, String>{'afterSeq': '-1'},
        const <String, String>{'afterSeq': 'nope'},
        const <String, String>{'limit': '0'},
        const <String, String>{'limit': '201'},
        const <String, String>{'limit': 'nope'},
      ]) {
        expect(
          (await call(
            'GET',
            strokesPath,
            token: ownerToken,
            query: query,
          )).status,
          400,
          reason: '$query',
        );
      }
      expect(
        (await call(
          'GET',
          strokesPath,
          token: ownerToken,
          body: const <String, Object?>{},
        )).status,
        400,
      );

      final participationPath = sessionPath(
        Routes.canvasParticipation,
        sessionId,
      );
      for (final body in <Object?>[
        null,
        <String, Object?>{},
        <String, Object?>{'mode': 'each'},
        <String, Object?>{'participation': 'off'},
        <String, Object?>{'mode': 'off', 'actorId': ownerId},
      ]) {
        expect(
          (await call(
            'PUT',
            participationPath,
            token: ownerToken,
            body: body,
          )).status,
          400,
        );
      }
      expect(
        (await call(
          'PUT',
          participationPath,
          token: ownerToken,
          query: const <String, String>{'debug': '1'},
          body: const <String, Object?>{'mode': 'off'},
        )).status,
        400,
      );
      expect(
        (await call(
          'POST',
          sessionPath(Routes.canvasExport, sessionId),
          token: ownerToken,
          body: const <String, Object?>{},
        )).status,
        400,
      );
      expect(
        (await call(
          'GET',
          sessionPath(Routes.canvasSession, 'bad/id'),
          token: ownerToken,
        )).status,
        400,
      );
      expect(await db.query('SELECT * FROM canvas_strokes'), isEmpty);
      expect(await db.query('SELECT * FROM canvas_exports'), isEmpty);
    },
  );

  test(
    'cross-owner metadata, strokes, participation and export are invisible 404',
    () async {
      final sessionId = (await createSession())['id']! as String;
      await append(sessionId, <Object?>[stroke('owner-only')]);
      final listed = await call(
        'GET',
        Routes.canvasSessions,
        token: otherToken,
      );
      expect((listed.json! as Map)['sessions'], isEmpty);

      final requests = <(String, String, Object?)>[
        ('GET', sessionPath(Routes.canvasSession, sessionId), null),
        ('GET', sessionPath(Routes.canvasStrokes, sessionId), null),
        (
          'POST',
          sessionPath(Routes.canvasStrokes, sessionId),
          <String, Object?>{
            'strokes': <Object?>[stroke('foreign')],
          },
        ),
        (
          'PUT',
          sessionPath(Routes.canvasParticipation, sessionId),
          const <String, Object?>{'mode': 'turn'},
        ),
        ('POST', sessionPath(Routes.canvasExport, sessionId), null),
      ];
      for (final (method, path, body) in requests) {
        final response = await call(
          method,
          path,
          token: otherToken,
          body: body,
        );
        expect(response.status, 404, reason: '$method $path');
      }
      expect(await db.query('SELECT * FROM canvas_strokes'), hasLength(1));
      expect(
        (await db.query(
          'SELECT participation FROM canvas_sessions',
        )).single['participation'],
        'off',
      );
      expect(await db.query('SELECT * FROM canvas_exports'), isEmpty);
    },
  );
}
