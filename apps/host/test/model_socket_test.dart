import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/binding_params.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late ProviderRegistry registry;
  late BindingMatrix bindings;
  final clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jingyu-model-socket-');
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
    for (final owner in ['alice', 'bob']) {
      await db.execute(
        "INSERT INTO account VALUES (?, ?, 'human', 0, 0, 'hash', 0, 0)",
        [owner, owner],
      );
    }
    await db.execute(
      "INSERT INTO account VALUES ('principal', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('principal', 'alice')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile', 'principal')");
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    registry = ProviderRegistry.forOwner(
      ownerId: 'alice',
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    bindings = BindingMatrix.forOwner('alice', db);
  });
  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  Future<void> registerLocal({
    String owner = 'alice',
    String profile = 'profile',
    int port = 11434,
  }) => db.execute(
    "INSERT INTO local_model_configs (owner_id, ai_profile_id, enabled, endpoint_port, model, display_name, installed_at, updated_at) VALUES (?, ?, 1, ?, 'qwen3:0.6b', '本机小模型', '2026-11-30T00:00:00.000Z', '2026-11-30T00:00:00.000Z')",
    [owner, profile, port],
  );

  test('migrations 615/616 create provider kind and both parameter tables',
      () async {
    expect(await db.schemaVersion(), 616);
    final providerColumns = (await db.query('PRAGMA table_info(providers)'))
        .map((row) => row['name'])
        .toList();
    expect(providerColumns, contains('kind'));
    final bindingParamsColumns =
        (await db.query('PRAGMA table_info(model_binding_params)'))
            .map((row) => row['name'])
            .toList();
    expect(bindingParamsColumns, [
      'owner_id',
      'ai_profile_id',
      'capability',
      'temperature',
      'top_p',
      'thinking',
      'json_mode',
      'max_tokens',
      'timeout_ms',
    ]);
    final localColumns = (await db.query('PRAGMA table_info(local_model_configs)'))
        .map((row) => row['name'])
        .toList();
    expect(localColumns, [
      'owner_id',
      'ai_profile_id',
      'enabled',
      'endpoint_port',
      'model',
      'display_name',
      'installed_at',
      'fallback_provider_id',
      'fallback_model',
      'updated_at',
    ]);
    // Legacy inserts keep working and default to cloud.
    await db.execute(
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) VALUES ('alice','p_legacy','legacy','https://models.example/v1','cipher','****',1,'[\"chat\"]')",
    );
    expect(
      (await db.query(
        "SELECT kind FROM providers WHERE id = 'p_legacy'",
      )).single['kind'],
      'cloud',
    );
  });

  test('provider registry supports cloud and registered local kinds', () async {
    final cloud = await registry.create(
      name: 'Cloud',
      baseUrl: 'https://models.example/v1',
      apiKey: 'sk-cloud-secret',
      capabilities: {ProviderCapability.chat},
    );
    expect(cloud.value.kind, ProviderKind.cloud);
    expect(cloud.value.toJson()['kind'], 'cloud');

    // Unregistered loopback port must never become a provider.
    final unregistered = await registry.create(
      name: 'Local',
      baseUrl: 'http://127.0.0.1:11435/v1',
      apiKey: '',
      capabilities: {ProviderCapability.chatFast},
      kind: ProviderKind.local,
    );
    expect(unregistered.failureOrNull?.code, FailureCode.invalidArgument);

    await registerLocal();
    final local = await registry.create(
      name: 'Local',
      baseUrl: 'http://127.0.0.1:11434/v1',
      apiKey: '',
      capabilities: {ProviderCapability.chat, ProviderCapability.chatFast},
      kind: ProviderKind.local,
    );
    expect(local.isOk, true);
    expect(local.value.kind, ProviderKind.local);
    expect(local.value.baseUrl, 'http://127.0.0.1:11434/v1');
    expect(local.value.keyMask, '****');
    final credential = (await registry.credentialForGateway(local.value.id)).value;
    expect(credential.kind, ProviderKind.local);
    expect(credential.localPort, 11434);
    expect(credential.apiKey, 'local');
    expect('$credential', isNot(contains('local')));

    // Any other loopback URL / scheme / component stays rejected.
    for (final raw in [
      'http://localhost:11434/v1',
      'http://127.0.0.2:11434/v1',
      'https://127.0.0.1:11434/v1',
      'http://127.0.0.1:11434/v1?x=1',
      'http://127.0.0.1:11434/v1#frag',
      'http://user:pass@127.0.0.1:11434/v1',
      'http://127.0.0.1:11434/v2',
    ]) {
      final result = await registry.create(
        name: 'Bad local',
        baseUrl: raw,
        apiKey: '',
        capabilities: {ProviderCapability.chatFast},
        kind: ProviderKind.local,
      );
      expect(result.isErr, true, reason: raw);
    }
    // Cloud kind can never point at loopback.
    expect(
      (await registry.create(
        name: 'Bad cloud',
        baseUrl: 'http://127.0.0.1:11434/v1',
        apiKey: 'sk-cloud-secret',
        capabilities: {ProviderCapability.chat},
      )).failureOrNull?.code,
      FailureCode.forbidden,
    );
  });

  test('binding parameters round-trip and capability defaults', () async {
    final provider = (await registry.create(
      name: 'Cloud',
      baseUrl: 'https://models.example/v1',
      apiKey: 'sk-cloud-secret',
      capabilities: {
        ProviderCapability.chat,
        ProviderCapability.chatFast,
      },
    )).value;
    final ai = AiId.parse('profile');
    final saved = await bindings.set(
      ai,
      ProviderCapability.chat,
      providerId: provider.id,
      model: 'deepseek-chat',
      params: const BindingParams(
        temperature: 0.5,
        topP: 0.8,
        thinking: false,
        jsonMode: true,
        maxTokens: 200,
        timeoutMs: 2000,
      ),
    );
    expect(saved.value.params.temperature, 0.5);
    expect(saved.value.params.topP, 0.8);
    expect(saved.value.params.thinking, false);
    expect(saved.value.params.jsonMode, true);
    expect(saved.value.params.maxTokens, 200);
    expect(saved.value.params.timeoutMs, 2000);
    final read = (await bindings.get(ai, ProviderCapability.chat)).value;
    expect(read.params.maxTokens, 200);
    final resolved = (await bindings.resolve(ai, ProviderCapability.chat)).value;
    expect(resolved.params.timeoutMs, 2000);

    final fast = await bindings.set(
      ai,
      ProviderCapability.chatFast,
      providerId: provider.id,
      model: 'deepseek-flash',
    );
    expect(fast.value.params.thinking, false);
    expect(fast.value.params.jsonMode, true);
    expect(fast.value.params.maxTokens, 150);
    expect(fast.value.params.timeoutMs, 1500);
    expect(fast.value.params.temperature, isNull);

    final chatDefault = await bindings.set(
      ai,
      ProviderCapability.chat,
      providerId: provider.id,
      model: 'deepseek-chat',
    );
    expect(chatDefault.value.params.temperature, 1.3);
    expect(chatDefault.value.params.thinking, false);
    expect(chatDefault.value.params.jsonMode, isNull);

    final rejected = await bindings.set(
      ai,
      ProviderCapability.chat,
      providerId: provider.id,
      model: 'deepseek-chat',
      params: const BindingParams(temperature: 9),
    );
    expect(rejected.failureOrNull?.code, FailureCode.invalidArgument);

    await bindings.clear(ai, ProviderCapability.chat);
    expect(
      await db.query(
        "SELECT * FROM model_binding_params WHERE capability = 'chat'",
      ),
      isEmpty,
    );
  });
}
