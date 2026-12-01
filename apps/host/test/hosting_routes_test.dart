/// CR-08 AI 群主持人认证路由测试：真实群主/成员/AI、SQLite 与公开
/// GroupAiPolicy，覆盖 A-4、行为记录、401/403/404/400 和关闭即时生效。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/hosting/hosting_migrations.dart';
import 'package:jingyu_host/src/creative/hosting/hosting_module.dart';
import 'package:jingyu_host/src/creative/hosting/hosting_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_policy.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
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
  const secret = 'hosting-routes-test-secret';
  const groupId = 'group-a';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late HostingService service;
  late Pipeline pipeline;
  late Router router;
  late AccountId owner;
  late AccountId ai;
  late String ownerToken;
  late String otherToken;
  late String aiId;

  String path(String route, [String conversation = groupId]) =>
      route.replaceFirst('{conversationId}', Uri.encodeComponent(conversation));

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

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('hosting-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/hosting.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        groupAiMigration,
        hostingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 11));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    ownerToken = (await accounts.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    final other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value;
    ai = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    aiId = ai.value;
    otherToken = (await accounts.login(
      other,
      secret,
      deviceName: 'other device',
    )).value.accessToken;
    await db.execute(
      "INSERT INTO social_conversations VALUES (?, ?, 'Group', 'all', 0)",
      [groupId, owner.value],
    );
    for (final member in [owner, other, ai]) {
      await db.execute('INSERT INTO social_members VALUES (?, ?, 0, 1)', [
        groupId,
        member.value,
      ]);
    }
    service = HostingService(database: db, cipher: cipher, clock: clock);
    router = Router();
    final module = HostingModule(
      service: service,
      authenticate: DbAuthenticator(accounts).call,
    );
    await module.configure(HostServices());
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner enables A-4, records a topic intent and reads bounded records',
    () async {
      final settingsPath = path(Routes.hosting);
      final initial = await call('GET', settingsPath, token: ownerToken);
      expect(initial.status, 200, reason: initial.encodeBody());
      expect(initial.json, {
        'enabled': false,
        'dailyCap': 3,
        'minIntervalSeconds': 30,
        'autonomousInterjection': false,
      });
      final enabled = await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': true, 'dailyCap': 2, 'minIntervalSeconds': 45},
      );
      expect(enabled.status, 200, reason: enabled.encodeBody());
      expect((enabled.json! as Map)['autonomousInterjection'], isTrue);
      final linked = await GroupAiPolicy.configuration(
        actorId: owner,
        database: db,
        clock: clock,
      ).getSettings(ConversationId.parse(groupId));
      expect(linked.value.autonomousInterjection, isTrue);
      expect(linked.value.minInterval, const Duration(seconds: 45));

      final recorded = await service.recordAction(
        conversationId: groupId,
        aiAccountId: aiId,
        actionType: 'daily_topic',
        mentioned: false,
        utcOffsetMinutes: 480,
      );
      expect(recorded.isOk, isTrue, reason: '${recorded.failureOrNull}');
      final records = await call(
        'GET',
        path(Routes.hostingRecords),
        token: ownerToken,
      );
      expect(records.status, 200, reason: records.encodeBody());
      final items = (records.json! as Map)['items']! as List;
      expect(items, hasLength(1));
      expect((items.single as Map)['actionType'], 'daily_topic');
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=807',
        ),
        hasLength(1),
      );
    },
  );

  test('anonymous and principal/bearer mismatches are 401', () async {
    for (final (method, route, body) in <(String, String, Object?)>[
      ('GET', path(Routes.hosting), null),
      ('PUT', path(Routes.hosting), {'enabled': true}),
      ('GET', path(Routes.hostingRecords), null),
    ]) {
      expect((await call(method, route, body: body)).status, 401);
    }
    final ownerPrincipal = (await accounts.authenticate(ownerToken))!;
    final forged = Pipeline(
      router: router,
      authenticate: (_) async => ownerPrincipal,
    );
    expect(
      (await call(
        'GET',
        path(Routes.hosting),
        token: otherToken,
        through: forged,
      )).status,
      401,
    );
  });

  test(
    'non-owner member is 403, missing group 404 and malformed id 400',
    () async {
      for (final route in [path(Routes.hosting), path(Routes.hostingRecords)]) {
        expect((await call('GET', route, token: otherToken)).status, 403);
      }
      expect(
        (await call(
          'PUT',
          path(Routes.hosting),
          token: otherToken,
          body: const {'enabled': true},
        )).status,
        403,
      );
      expect(
        (await call(
          'GET',
          path(Routes.hosting, 'missing'),
          token: ownerToken,
        )).status,
        404,
      );
      expect(
        (await call(
          'GET',
          path(Routes.hosting, 'bad!id'),
          token: ownerToken,
        )).status,
        400,
      );
    },
  );

  test('strict body and query validation returns 400 without writes', () async {
    final settingsPath = path(Routes.hosting);
    for (final response in [
      await call('PUT', settingsPath, token: ownerToken),
      await call('PUT', settingsPath, token: ownerToken, body: const {}),
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': 'yes'},
      ),
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'dailyCap': -1},
      ),
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'minIntervalSeconds': 29},
      ),
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': true, 'actorId': 'forged'},
      ),
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': true},
        query: const {'unexpected': '1'},
      ),
      await call('GET', settingsPath, token: ownerToken, body: const {}),
      await call(
        'GET',
        path(Routes.hostingRecords),
        token: ownerToken,
        query: const {'owner': 'forged'},
      ),
    ]) {
      expect(response.status, 400, reason: response.encodeBody());
    }
    expect(await db.query('SELECT * FROM group_ai_settings'), isEmpty);
  });

  test(
    'PUT disable immediately blocks both evaluateAction and recordAction',
    () async {
      final settingsPath = path(Routes.hosting);
      await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': true, 'dailyCap': 2},
      );
      final disabled = await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'enabled': false},
      );
      expect(disabled.status, 200, reason: disabled.encodeBody());
      expect((disabled.json! as Map)['enabled'], isFalse);
      final decision = await service.evaluateAction(
        conversationId: groupId,
        aiAccountId: aiId,
        actionType: 'daily_topic',
        mentioned: true,
        utcOffsetMinutes: 480,
      );
      expect(decision.value['allowed'], isFalse);
      expect(decision.value['reason'], 'disabled');
      final recorded = await service.recordAction(
        conversationId: groupId,
        aiAccountId: aiId,
        actionType: 'daily_topic',
        mentioned: true,
        utcOffsetMinutes: 480,
      );
      expect(recorded.failureOrNull!.code, FailureCode.conflict);
      expect(await db.query('SELECT * FROM hosting_action_records'), isEmpty);
    },
  );
}
