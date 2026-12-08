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
import 'package:jingyu_host/src/security/process_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// One SSE frame in the OpenAI-compatible streaming shape.
String frame(Map<String, Object?> payload) => 'data: ${jsonEncode(payload)}\n\n';

GuardedStreamResponse sseBody(String payload, {int status = 200}) =>
    GuardedStreamResponse(
      statusCode: status,
      headers: const {},
      body: Stream<List<int>>.value(utf8.encode(payload)),
    );

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late ModelRuntime runtime;
  late String providerId;
  var streamCalls = 0;
  var bufferedCalls = 0;
  late List<String> payloadChunks;
  final ai = AiId.parse('profile');
  final clock = FakeClock(DateTime.utc(2026, 11, 13, 20));
  final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
  final migrations = [
    ...allMigrations,
    ...accountsMigrations,
    ...modelsMigrations,
    aiIdentityMigration,
    bindingMigration,
    ...usageMigrations,
    budgetTimezoneMigration,
  ];
  final context = TrustedChatContext(
    initiator: AccountId.parse('alice'),
    conversationKind: ChatConversationKind.private,
  );

  void compose() => runtime = ModelRuntime(
    db: db,
    cipher: cipher,
    urlGuard: guard,
    clock: clock,
    adapter: OpenAiCompatibleChatAdapter.withRequests(
      request: (method, uri, {headers = const {}, body}) async {
        bufferedCalls++;
        return err(FailureCode.unavailable, 'buffered path must not run');
      },
      streamRequest: (method, uri, {headers = const {}, body}) async {
        streamCalls++;
        expect(method, 'POST');
        expect(uri.toString(), 'https://models.example/v1/chat/completions');
        final payload = jsonDecode(utf8.decode(body!)) as Map;
        expect(payload['model'], 'chat-model');
        expect(payload['stream'], isTrue);
        return Ok(sseBody(payloadChunks.join()));
      },
    ),
  );

  Future<void> configure() async {
    final result = await BudgetConfiguration.forOwner(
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
    expect(result.isOk, isTrue);
  }

  Future<Result<ChatCompletion>> stream(
    String requestId, {
    String owner = 'alice',
    ModelRuntime? service,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
    TrustedChatContext? chatContext,
    required void Function(String delta) onDelta,
  }) => (service ?? runtime).streamChat(
    ownerId: owner,
    ai: ai,
    turns: const [ChatTurn(role: 'user', content: 'hello')],
    requestId: requestId,
    layer: BudgetLayer.b2DeepChat,
    context: chatContext ?? context,
    maxTokens: maxTokens,
    expectedProviderId: expectedProviderId,
    expectedModel: expectedModel,
    onDelta: onDelta,
  );

  setUp(() async {
    streamCalls = 0;
    bufferedCalls = 0;
    payloadChunks = [
      frame({
        'choices': [
          {
            'delta': {'role': 'assistant', 'content': ''},
            'finish_reason': null,
          },
        ],
      }),
      frame({
        'choices': [
          {
            'delta': {'content': 'streamed '},
            'finish_reason': null,
          },
        ],
      }),
      frame({
        'choices': [
          {
            'delta': {'content': 'answer'},
            'finish_reason': 'stop',
          },
        ],
      }),
      frame({
        'choices': [],
        'usage': {
          'prompt_tokens': 3,
          'completion_tokens': 2,
          'total_tokens': 5,
        },
      }),
      'data: [DONE]\n\n',
    ];
    dir = await Directory.systemTemp.createTemp('ai-stream-runtime-');
    db = await SqliteDatabase.open(
      '${dir.path}/db.sqlite',
      migrations: migrations,
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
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
    providerId =
        (await ProviderRegistry.forOwner(
              ownerId: 'alice',
              db: db,
              cipher: cipher,
              urlGuard: guard,
              clock: clock,
            ).create(
              name: 'Chat',
              baseUrl: 'https://models.example/v1',
              apiKey: 'runtime-test-key',
              capabilities: {ProviderCapability.chat},
            ))
            .value
            .id;
    expect(
      (await BindingMatrix.forOwner('alice', db).set(
        ai,
        ProviderCapability.chat,
        providerId: providerId,
        model: 'chat-model',
      )).isOk,
      isTrue,
    );
    compose();
  });
  tearDown(() async {
    await db.close();
    cipher.dispose();
    await dir.delete(recursive: true);
  });

  test('streamChat relays deltas and settles usage once', () async {
    await configure();
    final deltas = <String>[];
    final result = await stream('stream-ok', onDelta: deltas.add);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.text, 'streamed answer');
    expect(result.value.totalTokens, 5);
    expect(deltas, ['streamed ', 'answer']);
    expect(streamCalls, 1);
    expect(bufferedCalls, 0);
    final row = (await db.query('SELECT * FROM usage_ledger')).single;
    expect(row['source_usage_unknown'], 0);
    expect(row['total_tokens'], '5');
  });

  test('a blank streamed reply settles usage but is never published', () async {
    await configure();
    payloadChunks = [
      frame({
        'choices': [
          {
            'delta': {'role': 'assistant', 'content': ''},
            'finish_reason': 'stop',
          },
        ],
      }),
      frame({
        'choices': [],
        'usage': {
          'prompt_tokens': 3,
          'completion_tokens': 2,
          'total_tokens': 5,
        },
      }),
      'data: [DONE]\n\n',
    ];
    final deltas = <String>[];
    final result = await stream('stream-blank', onDelta: deltas.add);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(deltas, isEmpty);
    final row = (await db.query('SELECT * FROM usage_ledger')).single;
    expect(row['source_usage_unknown'], 0);
    expect(row['total_tokens'], '5');
  });

  test('a stream without usage keeps the ledger pending for reconciliation', () async {
    await configure();
    payloadChunks = [
      frame({
        'choices': [
          {
            'delta': {'content': 'partial'},
            'finish_reason': 'stop',
          },
        ],
      }),
      'data: [DONE]\n\n',
    ];
    final deltas = <String>[];
    final result = await stream('stream-no-usage', onDelta: deltas.add);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.failureOrNull!.details['sourceUsageUnknown'], isTrue);
    expect(deltas, ['partial']);
    final row = (await db.query('SELECT * FROM usage_ledger')).single;
    expect(row['source_usage_unknown'], 1);
    // The same request identity must not stream a second provider call.
    expect(
      (await stream('stream-no-usage', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.conflict,
    );
    expect(streamCalls, 1);
  });

  test('budget hard stop and binding mismatch prevent the streaming call', () async {
    // Without an explicit budget configuration the runtime fails closed.
    expect(
      (await stream('no-budget', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.budgetExhausted,
    );
    expect(streamCalls, 0);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    await configure();
    await db.execute("UPDATE usage_budget SET daily_tokens='0'");
    expect(
      (await stream('hard-stop', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.budgetExhausted,
    );
    expect(streamCalls, 0);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    await db.execute("UPDATE usage_budget SET daily_tokens='100'");
    expect(
      (await stream(
        'mismatch',
        expectedProviderId: providerId,
        expectedModel: 'other-model',
        onDelta: (_) {},
      )).failureOrNull?.code,
      FailureCode.conflict,
    );
    expect(streamCalls, 0);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
  });

  test('a foreign owner never reaches the streaming transport', () async {
    await configure();
    final denied = await stream('other', owner: 'bob', onDelta: (_) {});
    expect(denied.failureOrNull?.code, FailureCode.notFound);
    expect(streamCalls, 0);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
  });

  test('expected binding and token cap reach the streaming transport', () async {
    await configure();
    final result = await stream(
      'stream-bound',
      maxTokens: 37,
      expectedProviderId: providerId,
      expectedModel: 'chat-model',
      onDelta: (_) {},
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(streamCalls, 1);
  });

  test('dispatch admission gates the streaming handoff', () async {
    await configure();
    final denied = await stream(
      'stream-denied',
      chatContext: TrustedChatContext(
        initiator: AccountId.parse('alice'),
        conversationKind: ChatConversationKind.private,
        dispatchAdmission:
            (tx, {
              required ai,
              required requestId,
              required providerId,
              required model,
              required baseUrl,
            }) async => false,
      ),
      onDelta: (_) {},
    );
    expect(denied.failureOrNull?.code, FailureCode.conflict);
    expect(streamCalls, 0);
    expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);

    final deltas = <String>[];
    final allowed = await stream(
      'stream-allowed',
      chatContext: TrustedChatContext(
        initiator: AccountId.parse('alice'),
        conversationKind: ChatConversationKind.private,
        dispatchAdmission:
            (tx, {
              required ai,
              required requestId,
              required providerId,
              required model,
              required baseUrl,
            }) async => true,
      ),
      onDelta: deltas.add,
    );
    expect(allowed.isOk, isTrue, reason: '${allowed.failureOrNull}');
    expect(deltas, ['streamed ', 'answer']);
    expect(streamCalls, 1);
  });

  test('a replayed request identity does not stream again', () async {
    await configure();
    expect((await stream('replay', onDelta: (_) {})).isOk, isTrue);
    expect(
      (await stream('replay', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.conflict,
    );
    expect(streamCalls, 1);
  });

  test(
    'a fixture worker that ignores streaming still yields one final delta',
    () async {
      await configure();
      // This child does no networking. It answers the streaming request with
      // the buffered worker envelope, exactly like an older or fixture worker
      // that never implemented the frame protocol.
      final worker = File('${dir.path}/fixture_worker.dart');
      await worker.writeAsString('''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final request = jsonDecode(await utf8.decoder.bind(stdin).join()) as Map;
  final payload = jsonDecode(utf8.decode(base64Decode(request['body'] as String))) as Map;
  if (request['method'] != 'POST' || payload['model'] != 'chat-model' ||
      payload['stream'] != true ||
      Platform.executableArguments.any((arg) => arg.contains('runtime-test-key'))) {
    exitCode = 1;
    return;
  }
  stdout.writeln(jsonEncode({
    'ok': true,
    'statusCode': 200,
    'headers': {'content-type': ['application/json']},
    'body': base64Encode(utf8.encode(jsonEncode({
      'choices': [{'message': {'role': 'assistant', 'content': 'ordinary'}}],
      'usage': {'prompt_tokens': 7, 'completion_tokens': 3, 'total_tokens': 10},
    }))),
  }));
}
''');
      final deltas = <String>[];
      final result = await stream(
        'fixture-worker',
        service: ModelRuntime.withProcess(
          db: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
          executable: Platform.resolvedExecutable,
          workerPath: worker.path,
        ),
        onDelta: deltas.add,
      );
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(result.value.text, 'ordinary');
      expect(result.value.totalTokens, 10);
      expect(deltas, ['ordinary']);
      final row = (await db.query('SELECT * FROM usage_ledger')).single;
      expect(row['source_usage_unknown'], 0);
      expect(row['total_tokens'], '10');
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
