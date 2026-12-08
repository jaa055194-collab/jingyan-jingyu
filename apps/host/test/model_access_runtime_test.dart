import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/model_runtime.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late ModelRuntime runtime;
  late String primaryId;
  late String fallbackId;
  var calls = <String>[];
  final ai = AiId.parse('profile');
  final clock = FakeClock(DateTime.utc(2026, 11, 13, 20));
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
  final context = TrustedChatContext(
    initiator: AccountId.parse('alice'),
    conversationKind: ChatConversationKind.private,
  );
  const migrations = [
    ...allMigrations,
    ...accountsMigrations,
    ...modelsMigrations,
    aiIdentityMigration,
    bindingMigration,
    ...usageMigrations,
    budgetTimezoneMigration,
  ];
  final adapter = OpenAiCompatibleChatAdapter.withRequest((
    method,
    uri, {
    headers = const {},
    body,
  }) async {
    calls.add(uri.toString());
    final payload = jsonDecode(utf8.decode(body!)) as Map;
    return Ok(
      GuardedResponse(
        statusCode: 200,
        headers: const {},
        body: utf8.encode(
          jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': payload['model']},
              },
            ],
            'usage': {
              'prompt_tokens': 3,
              'completion_tokens': 2,
              'total_tokens': 5,
            },
          }),
        ),
      ),
    );
  });

  Future<Result<ChatCompletion>> chat(String requestId, {String? expected}) =>
      runtime.chat(
        ownerId: 'alice',
        ai: ai,
        turns: const [ChatTurn(role: 'user', content: 'hello')],
        requestId: requestId,
        layer: BudgetLayer.b2DeepChat,
        context: context,
        expectedProviderId: expected,
        expectedModel: expected == null ? null : 'primary-model',
      );

  setUp(() async {
    calls = [];
    dir = await Directory.systemTemp.createTemp('model-access-runtime-');
    db = await SqliteDatabase.open(
      '${dir.path}/db.sqlite',
      migrations: migrations,
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    await db.execute(
      "INSERT INTO account VALUES ('alice', 'alice', 'human', 0, 0, 'hash', 0, 0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('principal', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('principal', 'alice')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile', 'principal')");
    final registry = ProviderRegistry.forOwner(
      ownerId: 'alice',
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    primaryId = (await registry.create(
      name: 'Primary',
      baseUrl: 'https://primary.example/v1',
      apiKey: 'primary-secret',
      capabilities: const {ProviderCapability.chat},
    )).value.id;
    fallbackId = (await registry.create(
      name: 'Fallback',
      baseUrl: 'https://fallback.example/v1',
      apiKey: 'fallback-secret',
      capabilities: const {ProviderCapability.chat},
    )).value.id;
    expect(
      (await BindingMatrix.forOwner('alice', db).set(
        ai,
        ProviderCapability.chat,
        providerId: primaryId,
        model: 'primary-model',
      )).isOk,
      isTrue,
    );
    expect(
      (await BindingMatrix.forOwner('alice', db).setChatFallbacks(ai, [
        ChatFallbackInput(providerId: fallbackId, model: 'fallback-model'),
      ])).isOk,
      isTrue,
    );
    final budget =
        await BudgetConfiguration.forOwner(
          ownerId: 'alice',
          db: db,
          clock: clock,
        ).configure(
          ai,
          UsageBudget(
            dailyTokens: 100,
            layerLimits: {
              for (final layer in BudgetLayer.values)
                layer: layer == BudgetLayer.b2DeepChat ? 100 : 0,
            },
            capabilityLimits: {
              for (final cap in ProviderCapability.values)
                cap: cap == ProviderCapability.chat ? 100 : 0,
            },
          ),
          offsetMinutes: 480,
        );
    expect(budget.isOk, isTrue);
    runtime = ModelRuntime(
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      adapter: adapter,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  test(
    'disabled primary provider uses the saved chat fallback without rebinding',
    () async {
      await db.execute(
        'UPDATE providers SET enabled = 0 WHERE owner_id = ? AND id = ?',
        ['alice', primaryId],
      );
      final result = await chat('fallback-preflight');
      expect(result.isOk, isTrue, reason: result.failureOrNull?.code.name);
      expect(result.value.text, 'fallback-model');
      expect(calls, ['https://fallback.example/v1/chat/completions']);
      final binding = await BindingMatrix.forOwner(
        'alice',
        db,
      ).get(ai, ProviderCapability.chat);
      expect(binding.value.providerId, primaryId);
      expect(binding.value.model, 'primary-model');
      final usage = (await db.query('SELECT * FROM usage_ledger')).single;
      expect(usage['source_usage_unknown'], 0);
      expect(usage['total_tokens'], '5');
    },
  );

  test(
    'no fallback still returns modelUnavailable when primary is disabled',
    () async {
      await BindingMatrix.forOwner('alice', db).setChatFallbacks(ai, const []);
      await db.execute(
        'UPDATE providers SET enabled = 0 WHERE owner_id = ? AND id = ?',
        ['alice', primaryId],
      );
      final result = await chat('no-fallback');
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(calls, isEmpty);
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    },
  );

  test(
    'account default is used only when no explicit binding exists',
    () async {
      await BindingMatrix.forOwner(
        'alice',
        db,
      ).clear(ai, ProviderCapability.chat);
      expect(
        (await BindingMatrix.forOwner('alice', db).setAccountDefault(
          ProviderCapability.chat,
          providerId: fallbackId,
          model: 'default-model',
        )).isOk,
        isTrue,
      );
      final result = await chat('account-default');
      expect(result.isOk, isTrue, reason: result.failureOrNull?.code.name);
      expect(result.value.text, 'default-model');
    },
  );

  test('explicit binding overrides the account default', () async {
    expect(
      (await BindingMatrix.forOwner('alice', db).setAccountDefault(
        ProviderCapability.chat,
        providerId: fallbackId,
        model: 'default-model',
      )).isOk,
      isTrue,
    );
    final result = await chat('explicit-wins');
    expect(result.value.text, 'primary-model');
  });

  test('expected binding disables fallback substitution', () async {
    await db.execute(
      'UPDATE providers SET enabled = 0 WHERE owner_id = ? AND id = ?',
      ['alice', primaryId],
    );
    final result = await chat('strict-expected', expected: primaryId);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(calls, isEmpty);
  });
}
