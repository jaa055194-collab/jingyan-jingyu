/// CR-10 记忆博物馆认证路由测试：真实认证、Router/Pipeline 与 SQLite。
/// 默认宿主装配由 Lead 统一负责，这里显式挂载本模块，不修改共享文件。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/museum/museum_migrations.dart';
import 'package:jingyu_host/src/creative/museum/museum_module.dart';
import 'package:jingyu_host/src/creative/museum/museum_service.dart';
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

void main() {
  const secret = 'museum-routes-test-secret';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late MuseumService service;
  late Router router;
  late Pipeline pipeline;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  late String ownerToken;
  late String otherToken;
  var nextId = 0;

  Future<HostResponse> call(
    String method,
    String route, {
    String? token,
    Object? body,
    Map<String, String> query = const {},
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: route,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query,
    ),
  );

  String aiPath(String pattern, String aiId) =>
      pattern.replaceFirst('{aiId}', Uri.encodeComponent(aiId));
  String exhibitPath(String pattern, String id) =>
      pattern.replaceFirst('{exhibitId}', Uri.encodeComponent(id));
  String exhibits({String? aiId}) =>
      aiPath(Routes.museumExhibits, aiId ?? ownerAiId);
  String wall({String? aiId}) => aiPath(Routes.museumWall, aiId ?? ownerAiId);

  Map<String, Object?> validBody() => {
    'sourceKind': 'memory',
    'sourceId': 'memory-1',
    'sourceConfirmed': true,
    'caption': '路由配文：一起看过海',
    'privacy': 'both',
  };

  Future<String> ownerPropose({Map<String, Object?>? body}) async {
    final response = await call(
      'POST',
      exhibits(),
      token: ownerToken,
      body: body ?? validBody(),
    );
    expect(response.status, 200, reason: response.encodeBody());
    return ((response.json! as Map)['exhibit']! as Map)['id']! as String;
  }

  Future<String> aiPropose({String privacy = 'both'}) async {
    final result = await service.proposeByAi(
      ownerAccountId: ownerId,
      aiAccountId: ownerAiId,
      sourceKind: 'memory',
      sourceId: 'memory-ai-1',
      sourceConfirmed: true,
      caption: '她提议记住这片海',
      privacy: privacy,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value['id']! as String;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('museum-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [...allMigrations, ...accountsMigrations, museumMigration],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 4));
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
      displayName: '别的AI',
    )).value.value;

    nextId = 0;
    service = MuseumService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'museum-route-${++nextId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    final authenticator = DbAuthenticator(accounts);
    final module = MuseumModule(
      service: service,
      authenticate: authenticator.call,
    );
    final services = HostServices();
    await module.configure(services);
    expect(services.get<MuseumService>(), same(service));
    router = Router();
    module.mount(router);
    pipeline = Pipeline(router: router, authenticate: authenticator.call);
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner HTTP proposal is directly on wall with encrypted caption',
    () async {
      final id = await ownerPropose();
      final listed = await call('GET', exhibits(), token: ownerToken);
      expect(listed.status, 200);
      final item = (((listed.json! as Map)['items']! as List).single as Map);
      expect(item['id'], id);
      expect(item['proposedBy'], 'owner');
      expect(item['status'], 'onWall');
      expect(item['approvedAt'], isNotNull);
      expect(item['sourceAuthorizationVerified'], isFalse);
      final wallResponse = await call('GET', wall(), token: ownerToken);
      expect(wallResponse.status, 200);
      expect(
        (((wallResponse.json! as Map)['items']! as List).single
            as Map)['caption'],
        '路由配文：一起看过海',
      );
      final raw = (await db.query(
        'SELECT caption FROM museum_exhibits WHERE id=?',
        [id],
      )).single;
      expect(raw['caption'] as String, startsWith('v1:'));
      expect(raw['caption'] as String, isNot(contains('一起看过海')));
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=809',
        ),
        hasLength(1),
      );
    },
  );

  test(
    'AI service proposal needs owner HTTP approval and can be removed',
    () async {
      final id = await aiPropose();
      final before = await call('GET', wall(), token: ownerToken);
      expect((before.json! as Map)['items'], isEmpty);
      final managed = await call('GET', exhibits(), token: ownerToken);
      expect(
        (((managed.json! as Map)['items']! as List).single as Map)['status'],
        'proposed',
      );

      final approved = await call(
        'POST',
        exhibitPath(Routes.museumExhibitApprove, id),
        token: ownerToken,
      );
      expect(approved.status, 200, reason: approved.encodeBody());
      expect(((approved.json! as Map)['exhibit']! as Map)['status'], 'onWall');
      expect(
        ((approved.json! as Map)['exhibit']! as Map)['approvedAt'],
        isNotNull,
      );
      final after = await call('GET', wall(), token: ownerToken);
      expect(
        (((after.json! as Map)['items']! as List).single as Map)['id'],
        id,
      );
      expect(
        (await call(
          'POST',
          exhibitPath(Routes.museumExhibitApprove, id),
          token: ownerToken,
        )).status,
        409,
      );

      final removed = await call(
        'POST',
        exhibitPath(Routes.museumExhibitRemove, id),
        token: ownerToken,
      );
      expect(removed.status, 200, reason: removed.encodeBody());
      expect(((removed.json! as Map)['exhibit']! as Map)['status'], 'removed');
      expect(
        ((removed.json! as Map)['exhibit']! as Map)['removedAt'],
        isNotNull,
      );
      final removedWall = await call('GET', wall(), token: ownerToken);
      expect((removedWall.json! as Map)['items'], isEmpty);
    },
  );

  test(
    'owner HTTP wall and trusted AI viewer apply ownerOnly privacy',
    () async {
      final id = await aiPropose(privacy: 'ownerOnly');
      await call(
        'POST',
        exhibitPath(Routes.museumExhibitApprove, id),
        token: ownerToken,
      );
      final ownerWall = await call('GET', wall(), token: ownerToken);
      expect(
        (((ownerWall.json! as Map)['items']! as List).single as Map)['id'],
        id,
      );
      final aiWall = await service.listWallFor(
        ownerAccountId: ownerId,
        aiAccountId: ownerAiId,
        viewer: MuseumViewer.ai,
      );
      expect(aiWall.value, isEmpty);
    },
  );

  test(
    'anonymous and forged pipeline principals get 401 on museum routes',
    () async {
      final id = await aiPropose();
      for (final (method, route, body) in <(String, String, Object?)>[
        ('GET', exhibits(), null),
        ('POST', exhibits(), validBody()),
        ('GET', wall(), null),
        ('POST', exhibitPath(Routes.museumExhibitApprove, id), null),
        ('POST', exhibitPath(Routes.museumExhibitRemove, id), null),
      ]) {
        expect(
          (await call(method, route, body: body)).status,
          401,
          reason: route,
        );
      }
      final ownerPrincipal = await DbAuthenticator(accounts).call(
        HostRequest(
          method: 'GET',
          path: wall(),
          headers: {'authorization': 'Bearer $ownerToken'},
        ),
      );
      final forged = Pipeline(
        router: router,
        authenticate: (_) async => ownerPrincipal,
      );
      expect(
        (await call('GET', wall(), token: otherToken, through: forged)).status,
        401,
      );
      expect((await call('GET', wall(), through: forged)).status, 401);
    },
  );

  test('strict validation is 400 and every cross-owner route is 404', () async {
    final valid = validBody();
    final badBodies = <Object?>[
      null,
      [],
      {},
      {...valid, 'unknown': 1},
      {...valid, 'proposedBy': 'ai'},
      {...valid, 'ownerAccountId': otherId},
      {...valid, 'sourceKind': 'chat'},
      {...valid, 'sourceId': 'bad/id'},
      {...valid, 'sourceConfirmed': false},
      {...valid, 'sourceConfirmed': 'true'},
      {...valid, 'caption': ''},
      {...valid, 'caption': '文' * 1001},
      {...valid, 'caption': 7},
      {...valid, 'privacy': 'friends'},
    ];
    for (final body in badBodies) {
      final response = await call(
        'POST',
        exhibits(),
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(
      (await call(
        'GET',
        wall(),
        token: ownerToken,
        query: const {'viewer': 'ai'},
      )).status,
      400,
    );
    expect(
      (await call('GET', wall(), token: ownerToken, body: {})).status,
      400,
    );
    expect(
      (await call('GET', exhibits(aiId: 'bad%2Fid'), token: ownerToken)).status,
      400,
    );
    for (final target in [otherAiId, otherId, 'missing']) {
      expect(
        (await call('GET', wall(aiId: target), token: ownerToken)).status,
        404,
      );
    }
    expect(await db.query('SELECT id FROM museum_exhibits'), isEmpty);

    final id = await aiPropose();
    for (final response in [
      await call('GET', exhibits(), token: otherToken),
      await call('GET', wall(), token: otherToken),
      await call('POST', exhibits(), token: otherToken, body: validBody()),
      await call(
        'POST',
        exhibitPath(Routes.museumExhibitApprove, id),
        token: otherToken,
      ),
      await call(
        'POST',
        exhibitPath(Routes.museumExhibitRemove, id),
        token: otherToken,
      ),
    ]) {
      expect(response.status, 404, reason: response.encodeBody());
    }
    for (final response in [
      await call(
        'POST',
        exhibitPath(Routes.museumExhibitApprove, id),
        token: ownerToken,
        body: const {'approve': true},
      ),
      await call(
        'POST',
        exhibitPath(Routes.museumExhibitRemove, id),
        token: ownerToken,
        query: const {'force': '1'},
      ),
    ]) {
      expect(response.status, 400);
    }
  });
}
