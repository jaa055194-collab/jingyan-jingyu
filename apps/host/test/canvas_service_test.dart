/// CR-01 灵魂画布 service 契约测试：真实 SQLite + AES-GCM，覆盖归属、
/// 服务端 seq/差集同步、clientStrokeId 幂等、AI off/on、共创导出清单、
/// 严格笔画校验、密文落库、跨 owner 隔离与同库文件重启持久化。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_migrations.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_models.dart';
import 'package:jingyu_host/src/creative/canvas/canvas_service.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

const _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  privateConversationMigration,
  canvasMigration,
];

void main() {
  const password = 'canvas-service-test-password';
  late Directory directory;
  late String databasePath;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late CanvasService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ownerAi;
  late AccountId otherAi;
  var nextId = 0;

  CanvasStrokeInput stroke(
    String clientStrokeId, {
    String color = '#336699',
    String tool = 'pen',
    List<CanvasPoint>? points,
  }) => CanvasStrokeInput(
    clientStrokeId: clientStrokeId,
    color: color,
    tool: tool,
    points:
        points ??
        const <CanvasPoint>[
          CanvasPoint(x: 12.5, y: -7.25),
          CanvasPoint(x: 13, y: 8),
        ],
  );

  Future<void> addDirect(String id, AccountId a, AccountId b) {
    final low = a.value.compareTo(b.value) < 0 ? a.value : b.value;
    final high = low == a.value ? b.value : a.value;
    return db.execute(
      'INSERT INTO direct_conversations(id,account_low,account_high,created_at)'
      ' VALUES(?,?,?,0)',
      <Object?>[id, low, high],
    );
  }

  Future<Map<String, Object?>> createSession({AccountId? asOwner}) async {
    final result = await service.create(
      ownerAccountId: (asOwner ?? owner).value,
      aiAccountId: ownerAi.value,
      conversationId: 'conversation-canvas-1',
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Map<String, Object?>> append(
    String sessionId,
    List<CanvasStrokeInput> strokes,
  ) async {
    final result = await service.appendStrokes(
      ownerAccountId: owner.value,
      sessionId: sessionId,
      strokes: strokes,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('canvas-service-');
    databasePath = '${directory.path}/canvas.sqlite';
    db = await SqliteDatabase.open(databasePath, migrations: _migrations);
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 1, 2, 3));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    ownerAi = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    final otherToken = (await accounts.login(
      other,
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: other,
      displayName: '别的AI',
    )).value;
    nextId = 0;
    await addDirect('conversation-canvas-1', owner, ownerAi);
    await addDirect('conversation-other', other, otherAi);
    service = CanvasService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'canvas-${++nextId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner session allocates seq, serves polling deltas and exports co-created manifest',
    () async {
      final session = await createSession();
      final sessionId = session['id']! as String;
      expect(session, {
        'id': sessionId,
        'aiAccountId': ownerAi.value,
        'conversationId': 'conversation-canvas-1',
        'participation': 'off',
        'lastSeq': 0,
        'createdAt': '2026-12-02T01:02:03.000Z',
        'updatedAt': '2026-12-02T01:02:03.000Z',
      });
      expect(service.aiParticipant, isNull);

      final first = await append(sessionId, <CanvasStrokeInput>[
        stroke('client-1'),
      ]);
      final second = await append(sessionId, <CanvasStrokeInput>[
        stroke('client-2'),
      ]);
      final firstStroke = (first['strokes']! as List).single as Map;
      final secondStroke = (second['strokes']! as List).single as Map;
      expect(firstStroke['seq'], 1);
      expect(firstStroke['actorAccountId'], owner.value);
      expect(firstStroke['color'], '#336699');
      expect(firstStroke['tool'], 'pen');
      expect(firstStroke['points'], <Object?>[
        <String, Object?>{'x': 12.5, 'y': -7.25},
        <String, Object?>{'x': 13, 'y': 8},
      ]);
      expect(secondStroke['seq'], 2);
      expect(second['lastSeq'], 2);

      final delta = await service.strokesSince(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        afterSeq: 1,
        limit: 10,
      );
      expect(delta.isOk, isTrue, reason: '${delta.failureOrNull}');
      expect((delta.value['strokes']! as List).single, secondStroke);
      expect(delta.value['lastSeq'], 2);

      // 第二“端”从 0 轮询到同一权威序列；宿主不推送也不负责渲染。
      final endpointA = await service.strokesSince(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      final endpointB = await service.strokesSince(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      expect(endpointB.value, endpointA.value);
      expect(endpointB.value['strokes'], <Object?>[firstStroke, secondStroke]);

      final participation = await service.setParticipation(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        participation: 'perStroke',
      );
      expect(participation.value['participation'], 'perStroke');
      final exported = await service.createExport(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      expect(exported.isOk, isTrue, reason: '${exported.failureOrNull}');
      expect(exported.value, <String, Object?>{
        'id': 'canvas-4',
        'sessionId': sessionId,
        'coCreated': true,
        'watermarkText': '共创',
        'strokeCount': 2,
        'exportedAt': '2026-12-02T01:02:03.000Z',
        'manifestKind': 'canvas-stroke-manifest-v1',
      });
      expect(exported.value.containsKey('imageBytes'), isFalse);
    },
  );

  test(
    'clientStrokeId replay returns the first stroke without consuming seq',
    () async {
      final sessionId = (await createSession())['id']! as String;
      final first = await append(sessionId, <CanvasStrokeInput>[
        stroke('same-client'),
      ]);
      final replay = await append(sessionId, <CanvasStrokeInput>[
        stroke('same-client', color: '#FFFFFF', tool: 'fill'),
      ]);
      expect(replay['strokes'], first['strokes']);
      expect(replay['duplicateClientStrokeIds'], <String>['same-client']);
      expect(replay['lastSeq'], 1);
      expect(await db.query('SELECT * FROM canvas_strokes'), hasLength(1));
      expect(
        (await db.query(
          'SELECT next_seq FROM canvas_sessions',
        )).single['next_seq'],
        2,
      );

      final following = await append(sessionId, <CanvasStrokeInput>[
        stroke('new-client'),
      ]);
      expect(((following['strokes']! as List).single as Map)['seq'], 2);
      expect(await db.query('SELECT * FROM canvas_strokes'), hasLength(2));
    },
  );

  test(
    'recordAiStroke is blocked while off and writes owned AI strokes only when enabled',
    () async {
      final sessionId = (await createSession())['id']! as String;
      final blocked = await service.recordAiStroke(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        strokes: <CanvasStrokeInput>[stroke('ai-off')],
      );
      expect(blocked.failureOrNull!.code, FailureCode.forbidden);
      expect(await db.query('SELECT * FROM canvas_strokes'), isEmpty);

      await service.setParticipation(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        participation: 'turn',
      );
      final enabled = await service.recordAiStroke(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        strokes: <CanvasStrokeInput>[stroke('ai-on', tool: 'brush')],
      );
      expect(enabled.isOk, isTrue, reason: '${enabled.failureOrNull}');
      final aiStroke = (enabled.value['strokes']! as List).single as Map;
      expect(aiStroke['seq'], 1);
      expect(aiStroke['actorAccountId'], ownerAi.value);
      expect(aiStroke['clientStrokeId'], 'ai-on');

      await service.setParticipation(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        participation: 'off',
      );
      final blockedAgain = await service.recordAiStroke(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        strokes: <CanvasStrokeInput>[stroke('ai-after-off')],
      );
      expect(blockedAgain.failureOrNull!.code, FailureCode.forbidden);
      expect(await db.query('SELECT * FROM canvas_strokes'), hasLength(1));
    },
  );

  test(
    'unavailable AI participant fails honestly without fabricated strokes',
    () async {
      final result = await const UnavailableCanvasAiParticipant().participate(
        CanvasAiParticipationRequest(
          ownerAccountId: owner.value,
          aiAccountId: ownerAi.value,
          sessionId: 'canvas-not-created',
          participation: 'perStroke',
          recentStrokes: const <Map<String, Object?>>[],
        ),
      );
      expect(result.failureOrNull!.code, FailureCode.unavailable);
      expect(await db.query('SELECT * FROM canvas_strokes'), isEmpty);
    },
  );

  test(
    'stroke limits, finite coordinates, colors, tools and ids are validated',
    () async {
      final sessionId = (await createSession())['id']! as String;
      final cases = <List<CanvasStrokeInput>>[
        <CanvasStrokeInput>[],
        List<CanvasStrokeInput>.generate(51, (i) => stroke('client-$i')),
        <CanvasStrokeInput>[stroke('bad-id!')],
        <CanvasStrokeInput>[stroke('bad-color', color: 'red')],
        <CanvasStrokeInput>[stroke('bad-tool', tool: 'unknown')],
        <CanvasStrokeInput>[stroke('no-points', points: const <CanvasPoint>[])],
        <CanvasStrokeInput>[
          stroke(
            'too-many-points',
            points: List<CanvasPoint>.generate(
              2049,
              (i) => CanvasPoint(x: i, y: i),
            ),
          ),
        ],
        <CanvasStrokeInput>[
          stroke(
            'nan',
            points: const <CanvasPoint>[CanvasPoint(x: double.nan, y: 0)],
          ),
        ],
        <CanvasStrokeInput>[
          stroke(
            'infinity',
            points: const <CanvasPoint>[CanvasPoint(x: 0, y: double.infinity)],
          ),
        ],
      ];
      for (final strokes in cases) {
        final result = await service.appendStrokes(
          ownerAccountId: owner.value,
          sessionId: sessionId,
          strokes: strokes,
        );
        expect(
          result.isErr,
          isTrue,
          reason: '${strokes.firstOrNull?.clientStrokeId}',
        );
        expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      }
      expect(await db.query('SELECT * FROM canvas_strokes'), isEmpty);

      for (final participation in <String>['', 'each', 'OFF']) {
        final result = await service.setParticipation(
          ownerAccountId: owner.value,
          sessionId: sessionId,
          participation: participation,
        );
        expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      }
    },
  );

  test('create accepts only an active AI owned by the current human', () async {
    for (final ai in <AccountId>[other, otherAi, AccountId.parse('missing')]) {
      final result = await service.create(
        ownerAccountId: owner.value,
        aiAccountId: ai.value,
      );
      expect(result.failureOrNull!.code, FailureCode.notFound);
    }
    for (final conversationId in <String>['', 'bad/id']) {
      final result = await service.create(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        conversationId: conversationId,
      );
      expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    }
    final token = (await accounts.login(
      owner,
      password,
      deviceName: 'owner-device-disable-canvas-ai',
    )).value.accessToken;
    final session = (await accounts.scope(token)).value;
    expect((await session.accounts.disable(ownerAi)).isOk, isTrue);
    final disabled = await service.create(
      ownerAccountId: owner.value,
      aiAccountId: ownerAi.value,
    );
    expect(disabled.failureOrNull!.code, FailureCode.notFound);
    expect(await db.query('SELECT * FROM canvas_sessions'), isEmpty);
  });

  test(
    'canvas conversation must be the canonical owner-AI direct chat',
    () async {
      final unknown = await service.create(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        conversationId: 'conversation-unknown',
      );
      expect(unknown.failureOrNull!.code, FailureCode.invalidArgument);
      final foreign = await service.create(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        conversationId: 'conversation-other',
      );
      expect(foreign.failureOrNull!.code, FailureCode.invalidArgument);
      expect(await db.query('SELECT * FROM canvas_sessions'), isEmpty);
      final direct = await createSession();
      expect(direct['conversationId'], 'conversation-canvas-1');
    },
  );

  test(
    'ciphertext binds owner session and stroke and audits contain no content',
    () async {
      final sessionId = (await createSession())['id']! as String;
      final appended = await append(sessionId, <CanvasStrokeInput>[
        stroke('private-stroke'),
      ]);
      final strokeId =
          ((appended['strokes']! as List).single as Map)['id']! as String;
      final raw = (await db.query('SELECT * FROM canvas_strokes')).single;
      final content = raw['content']! as String;
      expect(content, startsWith('v1:'));
      expect(content, isNot(contains('#336699')));
      expect(content, isNot(contains('12.5')));
      expect(content, isNot(contains('-7.25')));
      final aad = 'canvas_strokes:content:${owner.value}:$sessionId:$strokeId';
      expect(cipher.decrypt(content, aad: aad).value, contains('#336699'));
      expect(
        cipher
            .decrypt(
              content,
              aad:
                  'canvas_strokes:content:${owner.value}:$sessionId:other-stroke',
            )
            .isErr,
        isTrue,
      );
      final audit = jsonEncode(await db.query('SELECT * FROM audit_log'));
      expect(audit, isNot(contains('#336699')));
      expect(audit, isNot(contains('12.5')));
      expect(audit, isNot(contains('private-stroke')));
    },
  );

  test('cross-owner reads and writes are uniformly not found', () async {
    final sessionId = (await createSession())['id']! as String;
    await append(sessionId, <CanvasStrokeInput>[stroke('owner-only')]);
    final results = <Result<Object?>>[
      await service.get(ownerAccountId: other.value, sessionId: sessionId),
      await service.strokesSince(
        ownerAccountId: other.value,
        sessionId: sessionId,
      ),
      await service.appendStrokes(
        ownerAccountId: other.value,
        sessionId: sessionId,
        strokes: <CanvasStrokeInput>[stroke('foreign')],
      ),
      await service.setParticipation(
        ownerAccountId: other.value,
        sessionId: sessionId,
        participation: 'turn',
      ),
      await service.recordAiStroke(
        ownerAccountId: other.value,
        sessionId: sessionId,
        strokes: <CanvasStrokeInput>[stroke('foreign-ai')],
      ),
      await service.createExport(
        ownerAccountId: other.value,
        sessionId: sessionId,
      ),
    ];
    for (final result in results) {
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.notFound);
    }
    expect((await service.list(ownerAccountId: other.value)).value, isEmpty);
    expect(await db.query('SELECT * FROM canvas_strokes'), hasLength(1));
    expect(await db.query('SELECT * FROM canvas_exports'), isEmpty);
  });

  test(
    'new service instance reads the same database file after restart',
    () async {
      final sessionId = (await createSession())['id']! as String;
      await append(sessionId, <CanvasStrokeInput>[stroke('persisted')]);
      await service.setParticipation(
        ownerAccountId: owner.value,
        sessionId: sessionId,
        participation: 'perStroke',
      );
      await service.createExport(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );

      await db.close();
      db = await SqliteDatabase.open(databasePath, migrations: _migrations);
      service = CanvasService(
        database: db,
        cipher: cipher,
        clock: clock,
        newId: () => 'restarted-${++nextId}',
        writeAudit: SqliteAuditLog.recordInTransaction,
      );
      final restored = await service.get(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      expect(restored.isOk, isTrue, reason: '${restored.failureOrNull}');
      expect(restored.value['participation'], 'perStroke');
      expect(restored.value['lastSeq'], 1);
      final strokes = await service.strokesSince(
        ownerAccountId: owner.value,
        sessionId: sessionId,
      );
      expect(
        ((strokes.value['strokes']! as List).single as Map)['clientStrokeId'],
        'persisted',
      );
      final exports = await db.query('SELECT * FROM canvas_exports');
      expect(exports, hasLength(1));
      expect(exports.single['co_created'], 1);
      expect(exports.single['watermark_text'], '共创');
      expect(exports.single['stroke_count'], 1);
    },
  );

  test('corrupted encrypted stroke fails closed', () async {
    final sessionId = (await createSession())['id']! as String;
    await append(sessionId, <CanvasStrokeInput>[stroke('will-corrupt')]);
    await db.execute('UPDATE canvas_strokes SET content=?', <Object?>[
      'v1:AAAA',
    ]);
    final result = await service.strokesSince(
      ownerAccountId: owner.value,
      sessionId: sessionId,
    );
    expect(result.failureOrNull!.code, FailureCode.internal);
  });
}
