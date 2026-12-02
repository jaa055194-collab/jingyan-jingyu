import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/local_model_routes.dart';
import 'package:jingyu_host/src/models/local_model_service.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'fixture:$value';
  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'fixture:$value';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late String token;
  late AccountId owner;
  late AiId ai;
  late ProviderRegistry registry;
  late BindingMatrix bindings;
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jingyu-local-model-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: 'test-long-passphrase',
    )).value;
    token = (await accounts.login(
      owner,
      'test-long-passphrase',
      deviceName: 'owner',
    )).value.accessToken;
    final session = (await accounts.scope(token)).value;
    final aiAccount = (await session.accounts.createAi(
      operator: owner,
      displayName: 'AI',
    )).value;
    ai = (await AiIdentityResolver.forOwner(
      ownerId: owner.value,
      db: db,
    ).register(aiAccount)).value.profileId;
    registry = ProviderRegistry.forOwner(
      ownerId: owner.value,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    bindings = BindingMatrix.forOwner(owner.value, db);
  });
  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  LocalModelService service([String? ownerId]) => LocalModelService.forOwner(
    ownerId: ownerId ?? owner.value,
    db: db,
    cipher: cipher,
    clock: clock,
  );

  Future<String> cloudProvider() async => (await registry.create(
    name: 'Cloud',
    baseUrl: 'https://models.example/v1',
    apiKey: 'sk-cloud-secret',
    capabilities: {ProviderCapability.chat, ProviderCapability.chatFast},
  )).value.id;

  Future<AiId> seedOtherOwner() async {
    final session = (await accounts.scope(token)).value;
    final other = (await session.accounts.createHuman(
      displayName: 'Other',
      password: 'test-long-passphrase',
    )).value;
    final otherSession = (await accounts.scope(
      (await accounts.login(
        other,
        'test-long-passphrase',
        deviceName: 'other',
      )).value.accessToken,
    )).value;
    final aiAccount = (await otherSession.accounts.createAi(
      operator: other,
      displayName: 'Other AI',
    )).value;
    return (await AiIdentityResolver.forOwner(
      ownerId: other.value,
      db: db,
    ).register(aiAccount)).value.profileId;
  }

  test('status starts clear and setup registers a local provider and binding',
      () async {
    final before = (await service().status()).value;
    expect(before.backend, 'flash');
    expect(before.configured, false);
    expect(before.installed, false);

    final fallback = await cloudProvider();
    await bindings.set(
      ai,
      ProviderCapability.chatFast,
      providerId: fallback,
      model: 'deepseek-flash',
    );

    final result = await service().setup(
      endpointPort: 11434,
      model: 'qwen3:0.6b',
      displayName: '本机 Qwen',
    );
    expect(result.isOk, true);
    final status = result.value;
    expect(status.backend, 'local');
    expect(status.configured, true);
    expect(status.installed, true);
    expect(status.model, 'qwen3:0.6b');
    expect(status.displayName, '本机 Qwen');
    expect(status.endpointMasked, '127.0.0.1:11434');
    final json = status.toJson();
    expect(json.containsKey('apiKey'), false);
    expect(json.toString(), isNot(contains('sk-cloud-secret')));

    final localProvider = (await db.query(
      "SELECT * FROM providers WHERE owner_id = ? AND kind = 'local'",
      [owner.value],
    )).single;
    expect(localProvider['base_url'], 'http://127.0.0.1:11434/v1');
    expect(localProvider['key_mask'], '****');
    expect(localProvider['encrypted_key'], isNot(contains('local')));
    final config = (await db.query(
      'SELECT * FROM local_model_configs WHERE owner_id = ?',
      [owner.value],
    )).single;
    expect(config['fallback_provider_id'], fallback);
    expect(config['fallback_model'], 'deepseek-flash');
    final binding = (await db.query(
      "SELECT * FROM model_bindings WHERE owner_id = ? AND capability = 'chatFast'",
      [owner.value],
    )).single;
    expect(binding['provider_id'], localProvider['id']);
    expect(binding['model'], 'qwen3:0.6b');
    final params = (await db.query(
      "SELECT * FROM model_binding_params WHERE owner_id = ? AND capability = 'chatFast'",
      [owner.value],
    )).single;
    expect(params['thinking'], 0);
    expect(params['json_mode'], 1);
    expect(params['max_tokens'], 150);
    expect(params['timeout_ms'], 1500);
  });

  test('switch flips only the binding and uninstall restores fallback', () async {
    final fallback = await cloudProvider();
    await bindings.set(
      ai,
      ProviderCapability.chatFast,
      providerId: fallback,
      model: 'deepseek-flash',
    );
    await service().setup(
      endpointPort: 11434,
      model: 'qwen3:0.6b',
      displayName: '本机 Qwen',
    );
    expect((await service().status()).value.backend, 'local');

    final flash = await service().switchBackend('flash');
    expect(flash.isOk, true);
    expect(flash.value.backend, 'flash');
    final restored = (await db.query(
      "SELECT * FROM model_bindings WHERE owner_id = ? AND capability = 'chatFast'",
      [owner.value],
    )).single;
    expect(restored['provider_id'], fallback);
    expect(restored['model'], 'deepseek-flash');

    final local = await service().switchBackend('local');
    expect(local.isOk, true);
    expect(local.value.backend, 'local');

    final uninstalled = await service().uninstall();
    expect(uninstalled.isOk, true);
    expect(uninstalled.value.configured, false);
    expect(uninstalled.value.installed, false);
    expect(uninstalled.value.backend, 'flash');
    expect(uninstalled.value.cleared, false);
    expect(
      await db.query(
        "SELECT * FROM providers WHERE owner_id = ? AND kind = 'local'",
        [owner.value],
      ),
      isEmpty,
    );
    expect(
      await db.query(
        'SELECT * FROM local_model_configs WHERE owner_id = ?',
        [owner.value],
      ),
      isEmpty,
    );
    final after = (await db.query(
      "SELECT * FROM model_bindings WHERE owner_id = ? AND capability = 'chatFast'",
      [owner.value],
    )).single;
    expect(after['provider_id'], fallback);
  });

  test('uninstall without fallback returns an explicit clear state', () async {
    final result = await service().setup(
      endpointPort: 11435,
      model: 'qwen3:0.6b',
      displayName: '本机 Qwen',
    );
    expect(result.value.backend, 'local');
    final uninstalled = await service().uninstall();
    expect(uninstalled.isOk, true);
    expect(uninstalled.value.cleared, true);
    expect(uninstalled.value.backend, 'flash');
    expect(
      await db.query(
        "SELECT * FROM model_bindings WHERE owner_id = ? AND capability = 'chatFast'",
        [owner.value],
      ),
      isEmpty,
    );
    expect(
      await db.query(
        "SELECT * FROM model_binding_params WHERE owner_id = ? AND capability = 'chatFast'",
        [owner.value],
      ),
      isEmpty,
    );
  });

  test('switch to local without registration is a conflict', () async {
    final otherAi = await seedOtherOwner();
    expect(otherAi.value, isNotEmpty);
    final other = (await db.query(
      "SELECT operator_id FROM ai_operator WHERE ai_id = (SELECT account_id FROM ai_profile WHERE id = ?)",
      [otherAi.value],
    )).single['operator_id'] as String;
    final result = await service(other).switchBackend('local');
    expect(result.failureOrNull?.code, FailureCode.conflict);
  });

  test('owner isolation: other owners see and change nothing', () async {
    await service().setup(
      endpointPort: 11434,
      model: 'qwen3:0.6b',
      displayName: '本机 Qwen',
    );
    final otherAi = await seedOtherOwner();
    final otherOwner = (await db.query(
      "SELECT operator_id FROM ai_operator WHERE ai_id = (SELECT account_id FROM ai_profile WHERE id = ?)",
      [otherAi.value],
    )).single['operator_id'] as String;
    final otherStatus = (await service(otherOwner).status()).value;
    expect(otherStatus.configured, false);
    expect(otherStatus.backend, 'flash');
    await service(otherOwner).uninstall();
    expect(
      (await db.query(
        'SELECT * FROM local_model_configs WHERE owner_id = ?',
        [owner.value],
      )).length,
      1,
    );
    expect(
      (await db.query(
        "SELECT * FROM providers WHERE owner_id = ? AND kind = 'local'",
        [owner.value],
      )).length,
      1,
    );
  });

  test('local delete route is matched before the generic provider route',
      () async {
    final router = Router()
      ..delete(
        Routes.modelProviderLocal,
        (_) async => HostResponse.ok({'handler': 'local'}),
      )
      ..delete(
        Routes.modelProvider,
        (_) async => HostResponse.ok({'handler': 'generic'}),
      );
    final local = router.match('DELETE', '/api/v1/model-providers/local')!;
    final generic = router.match('DELETE', '/api/v1/model-providers/p_fixture')!;
    expect(
      (await local.handler(
        HostRequest(method: 'DELETE', path: '/api/v1/model-providers/local'),
      )).json,
      {'handler': 'local'},
    );
    expect(
      (await generic.handler(
        HostRequest(method: 'DELETE', path: '/api/v1/model-providers/p_fixture'),
      )).json,
      {'handler': 'generic'},
    );
  });

  test('routes enforce auth and expose setup/status/switch/uninstall', () async {
    final audit = InMemoryAuditLog();
    final router = Router();
    mountLocalModelRoutes(
      router,
      db: db,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    final pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
    Future<HostResponse> call(
      String method,
      String path, {
      Object? body,
      String? bearer,
    }) => pipeline.handle(
      HostRequest(
        method: method,
        path: path,
        body: body,
        headers: {'authorization': 'Bearer ${bearer ?? token}'},
      ),
    );

    expect(
      (await pipeline.handle(
        HostRequest(method: 'GET', path: Routes.modelProviderLocalStatus),
      )).status,
      401,
    );
    final setup = await call(
      'PUT',
      Routes.modelProviderLocalSetup,
      body: {
        'endpointPort': 11434,
        'model': 'qwen3:0.6b',
        'displayName': '本机 Qwen',
      },
    );
    expect(setup.status, 200);
    expect((setup.json as Map)['backend'], 'local');
    expect((setup.json as Map).containsKey('cleared'), false);
    final status = await call('GET', Routes.modelProviderLocalStatus);
    expect(status.status, 200);
    expect((status.json as Map)['configured'], true);
    final switched = await call(
      'POST',
      Routes.modelProviderLocalSwitch,
      body: {'backend': 'local'},
    );
    expect(switched.status, 200);
    final removed = await call('DELETE', Routes.modelProviderLocal);
    expect(removed.status, 200);
    final removedJson = removed.json as Map;
    expect(removedJson.length, 8);
    expect(removedJson['backend'], 'flash');
    expect(removedJson['configured'], false);
    expect(removedJson['installed'], false);
    expect(removedJson['model'], isNull);
    expect(removedJson['displayName'], isNull);
    expect(removedJson['endpointMasked'], isNull);
    expect(audit.entries.map((entry) => entry.action).toList(), [
      'local_model.setup',
      'local_model.switch',
      'local_model.uninstall',
    ]);
    for (final entry in audit.entries) {
      expect(entry.targetKind, 'local_model');
      expect(entry.meta, isEmpty);
    }
  });
}
