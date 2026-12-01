/// CR-04 情绪天气认证路由测试：真实 AccountsDomain + DbAuthenticator +
/// Router/Pipeline + SQLite，覆盖主路径、严格参数、401/404 与关闭即时生效。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/mood/mood_migrations.dart';
import 'package:jingyu_host/src/creative/mood/mood_module.dart';
import 'package:jingyu_host/src/creative/mood/mood_service.dart';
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
  const secret = 'mood-routes-test-secret';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late MoodService service;
  late Pipeline pipeline;
  late Router router;
  late String ownerToken;
  late String otherToken;
  late String ownerId;
  late String ownerAiId;
  late String otherAiId;

  String path(String route, String aiId) =>
      route.replaceFirst('{aiId}', Uri.encodeComponent(aiId));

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
    directory = await Directory.systemTemp.createTemp('mood-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/mood.sqlite',
      migrations: [...allMigrations, ...accountsMigrations, moodMigration],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => 31 - i));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    final owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    ownerId = owner.value;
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
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      other,
      secret,
      deviceName: 'other device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: other,
      displayName: '别的 AI',
    )).value.value;
    service = MoodService(database: db, cipher: cipher, clock: clock);
    router = Router();
    final module = MoodModule(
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
    'PUT owner weather then GET returns both owner and trusted AI weather',
    () async {
      final todayPath = path(Routes.moodToday, ownerAiId);
      final empty = await call(
        'GET',
        todayPath,
        token: ownerToken,
        query: const {'utcOffsetMinutes': '480'},
      );
      expect(empty.status, 200, reason: empty.encodeBody());
      expect(empty.json, {
        'enabled': true,
        'dayKey': '2026-11-29',
        'owner': null,
        'ai': null,
      });
      final written = await call(
        'PUT',
        todayPath,
        token: ownerToken,
        body: const {'weather': 'sunny', 'utcOffsetMinutes': 480},
      );
      expect(written.status, 200, reason: written.encodeBody());
      expect((written.json! as Map)['source'], 'manual');
      await service.recordAiMood(
        ownerAccountId: ownerId,
        aiAccountId: ownerAiId,
        weather: 'cloudy',
        utcOffsetMinutes: 480,
      );
      final both = await call(
        'GET',
        todayPath,
        token: ownerToken,
        query: const {'utcOffsetMinutes': '480'},
      );
      expect(((both.json! as Map)['owner']! as Map)['weather'], 'sunny');
      expect(((both.json! as Map)['ai']! as Map)['weather'], 'cloudy');

      final settingsPath = path(Routes.moodSettings, ownerAiId);
      final settings = await call(
        'PUT',
        settingsPath,
        token: ownerToken,
        body: const {'allowInferred': true, 'allowCare': true},
      );
      expect(settings.status, 200, reason: settings.encodeBody());
      expect(settings.json, {
        'enabled': true,
        'allowInferred': true,
        'allowCare': true,
      });
    },
  );

  test(
    'anonymous and principal/bearer mismatches are 401 on every route',
    () async {
      final todayPath = path(Routes.moodToday, ownerAiId);
      final settingsPath = path(Routes.moodSettings, ownerAiId);
      for (final (method, route, body) in <(String, String, Object?)>[
        ('GET', todayPath, null),
        ('PUT', todayPath, {'weather': 'sunny', 'utcOffsetMinutes': 480}),
        ('GET', settingsPath, null),
        ('PUT', settingsPath, {'enabled': false}),
      ]) {
        final response = await call(
          method,
          route,
          body: body,
          query: method == 'GET' && route == todayPath
              ? const {'utcOffsetMinutes': '480'}
              : const {},
        );
        expect(response.status, 401, reason: '$method $route');
      }
      final ownerPrincipal = (await accounts.authenticate(ownerToken))!;
      final forged = Pipeline(
        router: router,
        authenticate: (_) async => ownerPrincipal,
      );
      expect(
        (await call(
          'GET',
          settingsPath,
          token: otherToken,
          through: forged,
        )).status,
        401,
      );
    },
  );

  test(
    'strict validation is 400 and another owner\'s AI is invisible',
    () async {
      final todayPath = path(Routes.moodToday, ownerAiId);
      final settingsPath = path(Routes.moodSettings, ownerAiId);
      for (final response in [
        await call('GET', todayPath, token: ownerToken),
        await call(
          'GET',
          todayPath,
          token: ownerToken,
          query: const {'utcOffsetMinutes': '480', 'day': '2020-01-01'},
        ),
        await call(
          'GET',
          todayPath,
          token: ownerToken,
          query: const {'utcOffsetMinutes': 'bad'},
        ),
        await call(
          'GET',
          todayPath,
          token: ownerToken,
          query: const {'utcOffsetMinutes': '480'},
          body: const {},
        ),
        await call('PUT', todayPath, token: ownerToken),
        await call(
          'PUT',
          todayPath,
          token: ownerToken,
          body: const {
            'weather': 'sunny',
            'utcOffsetMinutes': 480,
            'source': 'inferred',
          },
        ),
        await call(
          'PUT',
          todayPath,
          token: ownerToken,
          body: const {'weather': 'bad', 'utcOffsetMinutes': 480},
        ),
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
          body: const {'ownerAccountId': 'someone'},
        ),
        await call(
          'GET',
          settingsPath,
          token: ownerToken,
          query: const {'unexpected': '1'},
        ),
      ]) {
        expect(response.status, 400, reason: response.encodeBody());
      }
      expect(
        (await call(
          'GET',
          path(Routes.moodToday, 'bad!id'),
          token: ownerToken,
          query: const {'utcOffsetMinutes': '480'},
        )).status,
        400,
      );
      for (final route in [
        path(Routes.moodToday, otherAiId),
        path(Routes.moodSettings, otherAiId),
      ]) {
        final response = await call(
          'GET',
          route,
          token: ownerToken,
          query: route == path(Routes.moodToday, otherAiId)
              ? const {'utcOffsetMinutes': '480'}
              : const {},
        );
        expect(response.status, 404);
      }
    },
  );

  test(
    'disabled GET has no weather and re-enabling reveals persisted entries',
    () async {
      final todayPath = path(Routes.moodToday, ownerAiId);
      final settingsPath = path(Routes.moodSettings, ownerAiId);
      expect(
        (await call(
          'PUT',
          todayPath,
          token: ownerToken,
          body: const {'weather': 'stormy', 'utcOffsetMinutes': 480},
        )).status,
        200,
      );
      expect(
        (await call(
          'PUT',
          settingsPath,
          token: ownerToken,
          body: const {'enabled': false},
        )).status,
        200,
      );
      final closed = await call(
        'GET',
        todayPath,
        token: ownerToken,
        query: const {'utcOffsetMinutes': '480'},
      );
      expect(closed.json, {
        'enabled': false,
        'dayKey': '2026-11-29',
        'owner': null,
        'ai': null,
      });
      expect(
        (await call(
          'PUT',
          todayPath,
          token: ownerToken,
          body: const {'weather': 'sunny', 'utcOffsetMinutes': 480},
        )).status,
        409,
      );
      expect(
        (await call(
          'PUT',
          settingsPath,
          token: ownerToken,
          body: const {'enabled': true},
        )).status,
        200,
      );
      final reopened = await call(
        'GET',
        todayPath,
        token: ownerToken,
        query: const {'utcOffsetMinutes': '480'},
      );
      expect(((reopened.json! as Map)['owner']! as Map)['weather'], 'stormy');
    },
  );
}
