import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/model_access_routes.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

// Deliberately literal paths: the production route constants are owned by the
// shared protocol file outside this task's write scope. If the route is not
// mounted, these tests fail with 404 before any implementation can pass.
const _defaults = '/api/v1/accounts/me/model-defaults';
String _default(String capability) => '$_defaults/$capability';
String _fallbacks(String ai) =>
    '/api/v1/ai-profiles/$ai/bindings/chat/fallbacks';
String _catalog(String provider) => '/api/v1/model-providers/$provider/catalog';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'fixture:$value';
  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'fixture:$value';
}

class _RouteAccounts implements ModelAccessAccounts {
  const _RouteAccounts(this._accounts);
  final AccountsDomain _accounts;

  @override
  Future<Result<void>> scope(String bearer) async =>
      (await _accounts.scope(bearer)).map((_) {});

  @override
  Future<Principal?> authenticate(String bearer) => _accounts.authenticate(bearer);
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late InMemoryAuditLog audit;
  late Pipeline pipeline;
  late AccountId owner;
  late AccountId other;
  late String token;
  late String otherToken;
  late AiId ai;
  late AiId otherAi;
  late String chatProvider;
  late String fallbackProvider;
  late String audioProvider;
  const password = 'test-long-passphrase';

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
      headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
    ),
  );

  Future<String> provider(
    String name, {
    required Iterable<ProviderCapability> capabilities,
    bool enabled = true,
    String? asOwner,
  }) async =>
      (await ProviderRegistry.forOwner(
            ownerId: asOwner ?? owner.value,
            db: db,
            cipher: cipher,
            urlGuard: UrlGuard(
              resolver: (_) async => [InternetAddress('8.8.8.8')],
            ),
            clock: const SystemClock(),
          ).create(
            name: name,
            baseUrl: 'https://$name.example/v1',
            apiKey: '{{SECRET_testkey}}',
            capabilities: capabilities.toSet(),
            enabled: enabled,
          ))
          .value
          .id;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('model-access-routes-');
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
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: const SystemClock(),
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    token = (await accounts.login(
      owner,
      password,
      deviceName: 'owner',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(token)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    otherToken = (await accounts.login(
      other,
      password,
      deviceName: 'other',
    )).value.accessToken;
    final aiAccount = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: 'AI',
    )).value;
    ai = (await AiIdentityResolver.forOwner(
      ownerId: owner.value,
      db: db,
    ).register(aiAccount)).value.profileId;
    final otherSession = (await accounts.scope(otherToken)).value;
    final foreignAccount = (await otherSession.accounts.createAi(
      operator: other,
      displayName: 'Other AI',
    )).value;
    otherAi = (await AiIdentityResolver.forOwner(
      ownerId: other.value,
      db: db,
    ).register(foreignAccount)).value.profileId;
    chatProvider = await provider(
      'chat',
      capabilities: const [
        ProviderCapability.chat,
        ProviderCapability.chatFast,
      ],
    );
    fallbackProvider = await provider(
      'fallback',
      capabilities: const [ProviderCapability.chat],
    );
    audioProvider = await provider(
      'audio',
      capabilities: const [ProviderCapability.tts],
    );
    audit = InMemoryAuditLog();
    final router = Router();
    // The feature's mount function is added by the implementation; this test
    // only needs the real host pipeline and the real persistence.
    mountModelAccessRoutes(
      router,
      db: db,
      clock: const SystemClock(),
      accounts: _RouteAccounts(accounts),
      audit: audit,
    );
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

  test('account defaults require a live owner session', () async {
    expect((await call('GET', _defaults)).status, 401);
    expect(
      (await call(
        'PUT',
        _default('chat'),
        body: {'providerId': chatProvider, 'model': 'm'},
      )).status,
      401,
    );
    expect((await call('GET', _defaults, bearer: otherToken)).json, {
      'defaults': <Object?>[],
    });
  });

  test(
    'account default binding persists safely and replaces one capability',
    () async {
      final first = await call(
        'PUT',
        _default('chat'),
        bearer: token,
        body: {'providerId': chatProvider, 'model': 'main-model'},
      );
      expect(first.status, 200);
      expect(first.json, {
        'capability': 'chat',
        'provider_id': chatProvider,
        'model': 'main-model',
      });
      expect(
        (await call(
          'PUT',
          _default('imageGen'),
          bearer: token,
          body: {'providerId': chatProvider, 'model': 'image-model'},
        )).status,
        503,
        reason: 'provider must advertise the capability',
      );
      expect(
        (await call(
          'PUT',
          _default('tts'),
          bearer: token,
          body: {'providerId': audioProvider, 'model': 'speech-model'},
        )).status,
        200,
      );
      final listed = await call('GET', _defaults, bearer: token);
      expect(listed.status, 200);
      expect((listed.json as Map)['defaults'], [
        {
          'capability': 'chat',
          'provider_id': chatProvider,
          'model': 'main-model',
        },
        {
          'capability': 'tts',
          'provider_id': audioProvider,
          'model': 'speech-model',
        },
      ]);
      expect(jsonEncode(listed.json), isNot(contains('testkey')));
      expect(
        (await call('DELETE', _default('chat'), bearer: token)).status,
        200,
      );
      expect(
        ((await call('GET', _defaults, bearer: token)).json as Map)['defaults'],
        hasLength(1),
      );
      final actions = audit.entries.map((entry) => entry.action).toList();
      expect(actions, ['default.set', 'default.set', 'default.clear']);
      for (final entry in audit.entries) {
        expect(entry.actorId, owner.value);
        expect(entry.targetKind, 'model_default');
        expect(entry.meta, isEmpty);
      }
    },
  );

  test(
    'account default rejects unknown fields, bad ids and foreign providers',
    () async {
      for (final body in <Object?>[
        null,
        [],
        {},
        {'providerId': chatProvider},
        {'providerId': chatProvider, 'model': ''},
        {'providerId': chatProvider, 'model': ' bad'},
        {'providerId': 'bad/id', 'model': 'm'},
        {'providerId': chatProvider, 'model': 'm', 'ownerId': other.value},
        {'providerId': chatProvider, 'model': 'm', 'apiKey': 'leak'},
      ]) {
        expect(
          (await call(
            'PUT',
            _default('chat'),
            bearer: token,
            body: body,
          )).status,
          400,
          reason: '$body',
        );
      }
      expect(
        (await call(
          'PUT',
          _default('chat'),
          bearer: token,
          body: {
            'providerId': await provider(
              'foreign',
              asOwner: other.value,
              capabilities: const [ProviderCapability.chat],
            ),
            'model': 'm',
          },
        )).status,
        404,
      );
    },
  );

  test('chat fallback chain is ordered, complete and owner scoped', () async {
    expect((await call('GET', _fallbacks(ai.value), bearer: token)).json, {
      'fallbacks': <Object?>[],
    });
    final set = await call(
      'PUT',
      _fallbacks(ai.value),
      bearer: token,
      body: {
        'fallbacks': [
          {'providerId': chatProvider, 'model': 'backup-a'},
          {'providerId': fallbackProvider, 'model': 'backup-b'},
        ],
      },
    );
    expect(set.status, 200);
    expect(set.json, {
      'fallbacks': [
        {'position': 0, 'provider_id': chatProvider, 'model': 'backup-a'},
        {'position': 1, 'provider_id': fallbackProvider, 'model': 'backup-b'},
      ],
    });
    final read = await call('GET', _fallbacks(ai.value), bearer: token);
    expect(read.json, set.json);
    expect(jsonEncode(read.json), isNot(contains('testkey')));

    final replaced = await call(
      'PUT',
      _fallbacks(ai.value),
      bearer: token,
      body: {
        'fallbacks': [
          {'providerId': fallbackProvider, 'model': 'only'},
        ],
      },
    );
    expect(replaced.status, 200);
    expect(
      ((await call('GET', _fallbacks(ai.value), bearer: token)).json
          as Map)['fallbacks'],
      hasLength(1),
    );
    expect(
      (await call('GET', _fallbacks(ai.value), bearer: otherToken)).status,
      404,
    );
    expect(
      (await call('GET', _fallbacks(otherAi.value), bearer: token)).status,
      404,
    );
    expect(
      (await call(
        'PUT',
        _fallbacks(ai.value),
        bearer: otherToken,
        body: {'fallbacks': <Object?>[]},
      )).status,
      404,
    );
    expect(
      (await call(
        'PUT',
        _fallbacks(ai.value),
        bearer: token,
        body: {
          'fallbacks': [
            {'providerId': audioProvider, 'model': 'voice'},
          ],
        },
      )).status,
      503,
      reason: 'voice never joins the text fallback chain',
    );
    expect(
      (await call(
        'PUT',
        _fallbacks(ai.value),
        bearer: token,
        body: {
          'fallbacks': [
            {'providerId': chatProvider, 'model': 'a'},
            {'providerId': chatProvider, 'model': 'a'},
          ],
        },
      )).status,
      400,
    );
    expect(audit.entries.map((entry) => entry.action), [
      'fallback.set',
      'fallback.set',
    ]);
    for (final entry in audit.entries) {
      expect(entry.targetKind, 'model_fallback');
      expect(entry.meta, isEmpty);
    }
  });

  test(
    'provider catalog persists discovered/manual ids and declared badges',
    () async {
      final empty = await call('GET', _catalog(chatProvider), bearer: token);
      expect(empty.status, 200);
      expect(empty.json, {'models': <Object?>[], 'features': <Object?>[]});
      final put = await call(
        'PUT',
        _catalog(chatProvider),
        bearer: token,
        body: {
          'models': ['gpt-a', 'gpt-b'],
          'features': ['stream', 'tool_calls', 'image_size'],
        },
      );
      expect(put.status, 200);
      expect(put.json, {
        'models': ['gpt-a', 'gpt-b'],
        'features': ['stream', 'tool_calls', 'image_size'],
      });
      expect(
        (await call('GET', _catalog(chatProvider), bearer: token)).json,
        put.json,
      );
      expect(
        (await call('GET', _catalog(chatProvider), bearer: otherToken)).status,
        404,
      );
      for (final body in <Object?>[
        null,
        {},
        {
          'models': ['m'],
        },
        {'models': 'm', 'features': <Object?>[]},
        {
          'models': [' m'],
          'features': <Object?>[],
        },
        {
          'models': ['m'],
          'features': ['made_up'],
        },
        {
          'models': ['m'],
          'features': <Object?>[],
          'ownerId': other.value,
        },
      ]) {
        expect(
          (await call(
            'PUT',
            _catalog(chatProvider),
            bearer: token,
            body: body,
          )).status,
          400,
          reason: '$body',
        );
      }
      final actions = audit.entries.map((entry) => entry.action).toList();
      expect(actions, ['catalog.set']);
      expect(audit.entries.single.meta, isEmpty);
    },
  );
}
