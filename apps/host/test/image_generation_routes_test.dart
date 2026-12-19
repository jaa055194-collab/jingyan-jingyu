/// AC-12 M05 image-generation HTTP boundary: auth, owner isolation and strict input.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/ai/life/proactive_timezone_migrations.dart';
import 'package:jingyu_host/src/composition/usage_recording.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/image_generation.dart';
import 'package:jingyu_host/src/models/image_generation_routes.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_image_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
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

Map<String, Object?> jsonOf(HostResponse response) =>
    response.json! as Map<String, Object?>;

ImageAttachmentStore attachmentStore(AttachmentService service) => (
  initiateUpload: service.initiateUpload,
  uploadChunk: service.uploadChunk,
  completeUpload: service.completeUpload,
  abortUpload: service.abortUpload,
  deleteAttachment: service.deleteAttachment,
  readImageBytes:
      ({required String ownerAccountId, required String attachmentId}) async =>
          (await service.readOwnImageContent(
            ownerAccountId: ownerAccountId,
            attachmentId: attachmentId,
          )).map((content) => (mime: content.mime, bytes: content.bytes)),
);

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late AiId ai;
  late AiId foreignAi;
  late String token;
  late String otherToken;
  late String ownerId;
  late ProviderRegistry providers;
  late BindingMatrix bindings;
  late OpenAiCompatibleImageAdapter adapter;
  late Router router;
  late Pipeline pipeline;
  var calls = 0;
  const passwordValue = 'test-long-passphrase';

  Future<HostResponse> call(
    String method,
    String endpoint, {
    Object? body,
    String? bearer,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: endpoint,
      body: body,
      headers: {'authorization': 'Bearer ${bearer ?? token}'},
    ),
  );

  setUp(() async {
    calls = 0;
    directory = await Directory.systemTemp.createTemp('image-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...modelsMigrations,
        ...usageMigrations,
        budgetTimezoneMigration,
        ownerAiTimeZoneMigration,
        usageAccountingMigration,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (index) => index + 1));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: const SystemClock(),
      hasher: _FastHasher(),
    );
    final owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: passwordValue,
    )).value;
    ownerId = owner.value;
    token = (await accounts.login(
      owner,
      passwordValue,
      deviceName: 'owner',
    )).value.accessToken;
    final session = (await accounts.scope(token)).value;
    final other = (await session.accounts.createHuman(
      displayName: 'Other',
      password: passwordValue,
    )).value;
    otherToken = (await accounts.login(
      other,
      passwordValue,
      deviceName: 'other',
    )).value.accessToken;
    final aiAccount = (await session.accounts.createAi(
      operator: owner,
      displayName: 'AI',
    )).value;
    ai = (await AiIdentityResolver.forOwner(
      ownerId: owner.value,
      db: db,
    ).register(aiAccount)).value.profileId;
    final foreignSession = (await accounts.scope(otherToken)).value;
    final foreignAccount = (await foreignSession.accounts.createAi(
      operator: other,
      displayName: 'Foreign AI',
    )).value;
    foreignAi = (await AiIdentityResolver.forOwner(
      ownerId: other.value,
      db: db,
    ).register(foreignAccount)).value.profileId;
    final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
    providers = ProviderRegistry.forOwner(
      ownerId: owner.value,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: const SystemClock(),
    );
    bindings = BindingMatrix.forOwner(owner.value, db);
    adapter = OpenAiCompatibleImageAdapter.withRequest((
      method,
      uri, {
      headers = const {},
      body,
    }) async {
      calls++;
      final png = [
        0x89,
        0x50,
        0x4e,
        0x47,
        0x0d,
        0x0a,
        0x1a,
        0x0a,
        ...List.filled(28, 0x22),
      ];
      return Ok(
        GuardedResponse(
          statusCode: 200,
          headers: const {},
          body: utf8.encode(
            jsonEncode({
              'data': [
                {'b64_json': base64Encode(png)},
              ],
            }),
          ),
        ),
      );
    });
    final attachmentService = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: const SystemClock(),
    );
    router = Router();
    mountImageGenerationRoutes(
      router,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: const SystemClock(),
      attachments: attachmentStore(attachmentService),
      adapter: adapter,
      // Production wiring: `usageRecorderOrNullFor` returns null when the
      // owner/AI has no complete budget configuration (legacy path), and the
      // real recorder otherwise.
      usageRecorderFor: ({required ownerId, required ai}) async =>
          usageRecorderOrNullFor(
            db: db,
            clock: const SystemClock(),
            ownerId: ownerId,
            ai: ai,
          ),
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

  Future<void> bind() async {
    final provider = (await providers.create(
      name: 'images',
      baseUrl: 'https://images.example/v1',
      apiKey: 'fixture-key-1234',
      capabilities: {ProviderCapability.imageGen},
    )).value.id;
    await bindings.set(
      ai,
      ProviderCapability.imageGen,
      providerId: provider,
      model: 'image-model',
    );
  }

  test('requires authentication and never exposes a foreign AI', () async {
    final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
      '{aiId}',
      ai.value,
    );
    expect(
      (await pipeline.handle(
        HostRequest(method: 'GET', path: settingsPath),
      )).status,
      401,
    );
    expect(
      (await call(
        'GET',
        Routes.aiImageGenerationSettings.replaceFirst(
          '{aiId}',
          foreignAi.value,
        ),
        bearer: otherToken,
      )).status,
      200,
    );
    expect(
      (await call(
        'GET',
        Routes.aiImageGenerationSettings.replaceFirst(
          '{aiId}',
          foreignAi.value,
        ),
      )).status,
      404,
    );
    for (final invalid in ['%20', 'bad%2Fid']) {
      expect(
        (await call(
          'GET',
          Routes.aiImageGenerationSettings.replaceFirst('{aiId}', invalid),
        )).status,
        400,
        reason: invalid,
      );
    }
  });

  test(
    'projects defaults and gates master enablement on the binding',
    () async {
      final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
        '{aiId}',
        ai.value,
      );
      final defaults = await call('GET', settingsPath);
      expect(defaults.status, 200);
      expect(jsonOf(defaults)['image_enabled'], isFalse);
      expect(jsonOf(defaults)['generate_image_visible'], isFalse);
      expect(jsonOf(defaults)['daily_cap'], 5);
      expect(
        (await call('PUT', settingsPath, body: {'image_enabled': true})).status,
        503,
      );
      await bind();
      final enabled = await call(
        'PUT',
        settingsPath,
        body: {'image_enabled': true},
      );
      expect(enabled.status, 200);
      expect(jsonOf(enabled)['generate_image_visible'], isTrue);
      expect(jsonOf(await call('GET', settingsPath))['image_enabled'], isTrue);
    },
  );

  test(
    'turning off on-user-request immediately hides the returned tool',
    () async {
      await bind();
      final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
        '{aiId}',
        ai.value,
      );
      await call('PUT', settingsPath, body: {'image_enabled': true});
      final disabled = await call(
        'PUT',
        settingsPath,
        body: {'on_user_request': false},
      );
      expect(disabled.status, 200);
      expect(jsonOf(disabled)['generate_image_visible'], isFalse);
      expect(
        jsonOf(await call('GET', settingsPath))['generate_image_visible'],
        isFalse,
      );
      final denied = await call(
        'POST',
        Routes.aiImageGenerations.replaceFirst('{aiId}', ai.value),
        body: {'requestId': 'off', 'prompt': 'safe blue whale'},
      );
      expect(denied.status, 404);
      expect(calls, 0);
    },
  );

  test('rejects unknown fields and hard-off overrides', () async {
    await bind();
    final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
      '{aiId}',
      ai.value,
    );
    for (final body in <Object?>[
      null,
      [],
      {},
      {'image_enabled': true, 'to_friends': false},
      {'approval_required': false},
      {'unknown': true},
      {'daily_cap': 'five'},
      {'on_user_request': null},
    ]) {
      expect(
        (await call('PUT', settingsPath, body: body)).status,
        400,
        reason: '$body',
      );
    }
    expect(jsonOf(await call('GET', settingsPath))['to_friends'], isFalse);
    expect(
      jsonOf(await call('GET', settingsPath))['approval_required'],
      isTrue,
    );
  });

  test(
    'generates once and replays the same request id without a new call',
    () async {
      await bind();
      await call(
        'PUT',
        Routes.aiImageGenerationSettings.replaceFirst('{aiId}', ai.value),
        body: {'image_enabled': true},
      );
      final generationsPath = Routes.aiImageGenerations.replaceFirst(
        '{aiId}',
        ai.value,
      );
      final body = {'requestId': 'http-1', 'prompt': 'safe blue whale'};
      final first = await call('POST', generationsPath, body: body);
      expect(first.status, 200, reason: '${first.json}');
      expect(jsonOf(first)['generated'], isTrue);
      expect(jsonOf(first)['generatedLabel'], '生成');
      expect(jsonOf(first)['scene'], 'user_request');
      expect(jsonOf(first)['attachmentId'], isNotEmpty);
      // Identical content under the same request id replays the stored result.
      final replay = await call('POST', generationsPath, body: body);
      expect(replay.status, 200);
      expect(jsonOf(replay)['id'], jsonOf(first)['id']);
      expect(calls, 1);
      // No complete budget configuration: `usageRecorderOrNullFor` resolves
      // null, so the route keeps 100% legacy replay behaviour (same id with
      // changed content still returns the stored row, no digest conflict).
      final legacyReplay = await call(
        'POST',
        generationsPath,
        body: {
          ...body,
          'prompt': 'changed content still replays without a budget',
        },
      );
      expect(legacyReplay.status, 200);
      expect(jsonOf(legacyReplay)['id'], jsonOf(first)['id']);
      expect(calls, 1);
      expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);

      final record = await call(
        'GET',
        Routes.aiImageGeneration
            .replaceFirst('{aiId}', ai.value)
            .replaceFirst('{generationId}', jsonOf(first)['id'] as String),
      );
      expect(record.status, 200);
      expect(jsonOf(record)['requestId'], 'http-1');
      expect(jsonOf(record).containsKey('prompt'), isFalse);
    },
  );

  test(
    'configured budget: HTTP generation settles through the recorder',
    () async {
      await bind();
      final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
        '{aiId}',
        ai.value,
      );
      await call('PUT', settingsPath, body: {'image_enabled': true});
      final configured =
          await BudgetConfiguration.forOwner(
            ownerId: ownerId,
            db: db,
            clock: const SystemClock(),
          ).configure(
            ai,
            UsageBudget(
              dailyTokens: 5,
              layerLimits: {
                for (final layer in BudgetLayer.values)
                  layer: layer == BudgetLayer.b2DeepChat ? 5 : 0,
              },
              capabilityLimits: {
                for (final capability in ProviderCapability.values)
                  capability: capability == ProviderCapability.imageGen
                      ? 5
                      : 0,
              },
            ),
            offsetMinutes: 0,
          );
      expect(configured.isOk, isTrue, reason: '${configured.failureOrNull}');
      final generationsPath = Routes.aiImageGenerations.replaceFirst(
        '{aiId}',
        ai.value,
      );
      final generated = await call(
        'POST',
        generationsPath,
        body: {'requestId': 'budget-settled-http', 'prompt': 'safe blue whale'},
      );
      expect(generated.status, 200, reason: '${generated.json}');
      final generationId = jsonOf(generated)['id']! as String;
      final attempts = await db.query('SELECT * FROM usage_attempts');
      expect(attempts, hasLength(1));
      expect(attempts.single['request_id'], generationId);
      expect(attempts.single['capability'], 'imageGen');
      expect(attempts.single['state'], 'settled');
      final row = (await db.query('SELECT * FROM usage_ledger')).single;
      expect(row['request_id'], generationId);
      expect(row['source_usage_unknown'], 0);
      expect(row['input_tokens'], '0');
      expect(row['output_tokens'], '1');
      expect(row['total_tokens'], '1');
      final items = await db.query('SELECT * FROM usage_items');
      expect(items.single['item_key'], 'images');
      expect(items.single['unit'], 'image');
      expect(items.single['actual'], '1');
      expect(calls, 1);

      // With a complete budget the recorder is real: identical content replays
      // the stored row, while changed content under the same request id is a
      // digest conflict (no second provider call, no second attempt or row).
      final replay = await call(
        'POST',
        generationsPath,
        body: {'requestId': 'budget-settled-http', 'prompt': 'safe blue whale'},
      );
      expect(replay.status, 200);
      expect(jsonOf(replay)['id'], generationId);
      final conflict = await call(
        'POST',
        generationsPath,
        body: {
          'requestId': 'budget-settled-http',
          'prompt': 'changed content must conflict with a budget',
        },
      );
      expect(conflict.status, 409);
      expect(jsonOf(conflict), {'error': 'conflict'});
      expect(calls, 1);
      expect(await db.query('SELECT * FROM usage_attempts'), hasLength(1));
      expect(await db.query('SELECT * FROM usage_ledger'), hasLength(1));
    },
  );

  test('completed generation attachment is owner-only and no-store', () async {
    await bind();
    await call(
      'PUT',
      Routes.aiImageGenerationSettings.replaceFirst('{aiId}', ai.value),
      body: {'image_enabled': true},
    );
    final generated = await call(
      'POST',
      Routes.aiImageGenerations.replaceFirst('{aiId}', ai.value),
      body: {'requestId': 'attachment-source', 'prompt': 'safe blue whale'},
    );
    expect(generated.status, 200, reason: '${generated.json}');
    final generationId = jsonOf(generated)['id']! as String;
    final path = Routes.aiImageGenerationAttachment
        .replaceFirst('{aiId}', ai.value)
        .replaceFirst('{generationId}', generationId);

    expect(
      (await pipeline.handle(HostRequest(method: 'GET', path: path))).status,
      401,
    );
    expect((await call('GET', path, bearer: otherToken)).status, 404);
    expect(
      (await call(
        'GET',
        Routes.aiImageGenerationAttachment
            .replaceFirst('{aiId}', ai.value)
            .replaceFirst('{generationId}', 'missing-generation'),
      )).status,
      404,
    );

    final downloaded = await call('GET', path);
    expect(downloaded.status, 200, reason: '${downloaded.json}');
    expect(downloaded.headers['Cache-Control'], 'no-store');
    final png = <int>[
      0x89,
      0x50,
      0x4e,
      0x47,
      0x0d,
      0x0a,
      0x1a,
      0x0a,
      ...List<int>.filled(28, 0x22),
    ];
    expect(jsonOf(downloaded), {
      'mime': 'image/png',
      'size': png.length,
      'sha256': sha256.convert(png).toString(),
      'dataBase64': base64Encode(png),
    });
    expect('${downloaded.json}', isNot(contains('safe blue whale')));

    await db.execute(
      "UPDATE image_generations SET status='generating' WHERE id=?",
      [generationId],
    );
    final incomplete = await call('GET', path);
    expect(incomplete.status, 404);
    expect(incomplete.json, {'error': 'not_found'});
  });

  test(
    'policy and daily-cap failures expose only their safe categories',
    () async {
      await bind();
      final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
        '{aiId}',
        ai.value,
      );
      await call('PUT', settingsPath, body: {'image_enabled': true});
      final generationsPath = Routes.aiImageGenerations.replaceFirst(
        '{aiId}',
        ai.value,
      );
      final denied = await call(
        'POST',
        generationsPath,
        body: {'requestId': 'policy', 'prompt': '未成年人的肖像'},
      );
      expect(denied.status, 403);
      expect(jsonOf(denied)['category'], 'minor');
      expect(jsonOf(denied)['error'], 'forbidden');
      expect('${denied.json}', isNot(contains('肖像')));

      await call('PUT', settingsPath, body: {'daily_cap': 0});
      final exhausted = await call(
        'POST',
        generationsPath,
        body: {'requestId': 'quota', 'prompt': 'safe blue whale'},
      );
      expect(exhausted.status, 429);
      expect(jsonOf(exhausted)['dailyCap'], 0);
      expect(jsonOf(exhausted)['error'], 'rate_limited');
      expect(calls, 0);
    },
  );

  test('strict generation input rejects unknown or malformed fields', () async {
    await bind();
    await call(
      'PUT',
      Routes.aiImageGenerationSettings.replaceFirst('{aiId}', ai.value),
      body: {'image_enabled': true},
    );
    final generationsPath = Routes.aiImageGenerations.replaceFirst(
      '{aiId}',
      ai.value,
    );
    for (final body in <Object?>[
      null,
      {},
      {'prompt': 'safe'},
      {'requestId': 'bad', 'prompt': ''},
      {'requestId': 'bad', 'prompt': 'safe', 'unknown': 1},
      {'requestId': 'bad', 'prompt': 'safe', 'scene': 'selfie_share'},
      {'requestId': 'bad', 'prompt': 'safe', 'aspectRatio': 'square'},
      {'requestId': 'bad', 'prompt': 'safe', 'seed': -1},
    ]) {
      expect(
        (await call('POST', generationsPath, body: body)).status,
        400,
        reason: '$body',
      );
    }
    expect(calls, 0);
  });

  test(
    'FR-58 exhaustion returns a sanitized budget error without fallback',
    () async {
      await bind();
      final settingsPath = Routes.aiImageGenerationSettings.replaceFirst(
        '{aiId}',
        ai.value,
      );
      await call('PUT', settingsPath, body: {'image_enabled': true});
      final configured =
          await BudgetConfiguration.forOwner(
            ownerId: ownerId,
            db: db,
            clock: const SystemClock(),
          ).configure(
            ai,
            UsageBudget(
              dailyTokens: 0,
              layerLimits: {for (final layer in BudgetLayer.values) layer: 0},
              capabilityLimits: {
                for (final capability in ProviderCapability.values)
                  capability: 0,
              },
            ),
            offsetMinutes: 0,
          );
      expect(configured.isOk, isTrue, reason: '${configured.failureOrNull}');

      final response = await call(
        'POST',
        Routes.aiImageGenerations.replaceFirst('{aiId}', ai.value),
        body: {'requestId': 'budget-http', 'prompt': 'safe blue whale'},
      );
      expect(response.status, 429);
      expect(response.json, {'error': 'budget_exhausted'});
      expect(calls, 0);
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
      expect(
        (await db.query(
          "SELECT status FROM image_generations WHERE request_id='budget-http'",
        )).single['status'],
        'failed',
      );
    },
  );
}
