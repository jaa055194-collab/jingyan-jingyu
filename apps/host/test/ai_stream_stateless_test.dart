import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late StatelessOwnerChat facade;
  final clock = FakeClock(DateTime.utc(2026, 11, 17));
  final ai = AiId.parse('profile');
  var bufferedCalls = 0;
  var streamCalls = 0;
  var output = '答复';
  List<String> deltas = const ['答', '复'];
  Failure? portFailure;
  List<ChatTurn> received = [];
  TrustedChatContext? receivedContext;
  BudgetLayer? receivedLayer;
  int? receivedMax;

  StatelessOwnerChat compose({
    int inputCap = 4096,
    int outputCap = 8192,
    int encodedCap = 8192,
    int tokenCap = 2048,
    bool withStreamPort = true,
  }) => StatelessOwnerChat(
    db: db,
    cipher: cipher,
    clock: clock,
    maxInputBytes: inputCap,
    maxOutputBytes: outputCap,
    maxEncodedRequestBytes: encodedCap,
    maxAllowedTokens: tokenCap,
    chat:
        ({
          required ownerId,
          required ai,
          required turns,
          required requestId,
          required layer,
          required context,
          maxTokens,
          expectedProviderId,
          expectedModel,
        }) async {
          bufferedCalls++;
          received = turns;
          receivedContext = context;
          receivedLayer = layer;
          receivedMax = maxTokens;
          if (portFailure != null) return Err<ChatCompletion>(portFailure!);
          return Ok(
            ChatCompletion(
              text: output,
              inputTokens: 2,
              outputTokens: 3,
              totalTokens: 5,
            ),
          );
        },
    streamChat: withStreamPort
        ? ({
            required ownerId,
            required ai,
            required turns,
            required requestId,
            required layer,
            required context,
            maxTokens,
            expectedProviderId,
            expectedModel,
            required onDelta,
          }) async {
            streamCalls++;
            received = turns;
            receivedContext = context;
            receivedLayer = layer;
            receivedMax = maxTokens;
            for (final delta in deltas) {
              onDelta(delta);
            }
            if (portFailure != null) return Err<ChatCompletion>(portFailure!);
            return Ok(
              ChatCompletion(
                text: output,
                inputTokens: 2,
                outputTokens: 3,
                totalTokens: 5,
              ),
            );
          }
        : null,
  );

  Future<Result<ChatCompletion>> ask({
    String owner = 'owner',
    String scope = 'direct',
    String input = '你好',
    String system = 'System.',
    String provider = 'pinned-provider',
    String model = 'pinned-model',
    int maxTokens = 32,
    String requestId = 'r1',
    required void Function(String delta) onDelta,
  }) => facade.streamChat(
    ownerId: owner,
    ai: ai,
    conversationId: scope,
    requestId: requestId,
    system: system,
    input: input,
    expectedProviderId: provider,
    expectedModel: model,
    maxTokens: maxTokens,
    onDelta: onDelta,
  );

  setUp(() async {
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        privateConversationMigration,
        ...personaMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    for (final owner in ['owner', 'other']) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'synthetic',0,0)",
        [owner, owner],
      );
    }
    await db.execute("INSERT INTO account VALUES('ai','AI','ai',0,0,NULL,0,0)");
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    await db.execute(
      "INSERT INTO direct_conversations VALUES('direct','ai','owner',0)",
    );
    await db.execute(
      "INSERT INTO direct_conversations VALUES('foreign','ai','other',0)",
    );
    expect(
      (await SqlitePersonaService.forOwner(
        ownerId: 'owner',
        actorAccountId: 'owner',
        database: db,
        cipher: cipher,
        clock: clock,
      ).initialize(
        ai,
        initial: PersonaLayers(
          p0: {'name': 'Nora'},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
        ),
      )).isOk,
      isTrue,
    );
    bufferedCalls = 0;
    streamCalls = 0;
    output = '答复';
    deltas = const ['答', '复'];
    portFailure = null;
    received = [];
    receivedContext = null;
    receivedLayer = null;
    receivedMax = null;
    facade = compose();
  });
  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  test('mirrors chat turn shape, pairing and relays deltas', () async {
    final seen = <String>[];
    final result = await ask(onDelta: seen.add);
    expect(result.value.text, '答复');
    expect(result.value.totalTokens, 5);
    expect(seen, ['答', '复']);
    expect(streamCalls, 1);
    expect(bufferedCalls, 0);
    expect(received.map((turn) => turn.role).toList(), ['system', 'user']);
    expect(received.map((turn) => turn.content).toList(), [
      'System.\n\nSaved persona (JSON):\n{"p0":{"name":"Nora"},"p1":{"style":"warm"},"p2":{"mood":"calm"}}',
      '你好',
    ]);
    expect(receivedLayer, BudgetLayer.b2DeepChat);
    expect(receivedContext!.initiator.value, 'owner');
    expect(receivedContext!.conversationKind, ChatConversationKind.private);
    expect(receivedContext!.scopeKey, 'direct');
    expect(receivedMax, 32);
  });

  test('streaming caps trim optional persona; P0 overlimit never streams', () async {
    const savedP0 = '{"p0":{"name":"Nora"}}';
    const prefix = 'System.\n\nSaved persona (JSON):\n';
    final p0Bytes =
        utf8.encode(prefix).length +
        utf8.encode(savedP0).length +
        utf8.encode('你😀').length;
    facade = compose(inputCap: p0Bytes - 1);
    expect(
      (await ask(input: '你😀', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.invalidArgument,
    );
    expect(streamCalls, 0);
    facade = compose(inputCap: p0Bytes);
    expect((await ask(input: '你😀', onDelta: (_) {})).isOk, isTrue);
    expect(streamCalls, 1);
    // Optional p1/p2 persona items are trimmed whole; p0 stays complete and
    // both paths share exactly the same packing rules.
    expect(received.first.content, '$prefix$savedP0');
    facade = compose(tokenCap: 10);
    expect(
      (await ask(maxTokens: 11, onDelta: (_) {})).failureOrNull?.code,
      FailureCode.invalidArgument,
    );
    expect(streamCalls, 1);
    facade = compose();
    for (final run in <Future<Result<ChatCompletion>> Function()>[
      () => ask(input: '', onDelta: (_) {}),
      () => ask(system: ' ', onDelta: (_) {}),
      () => ask(provider: ' ', onDelta: (_) {}),
      () => ask(model: ' bad', onDelta: (_) {}),
      () => ask(maxTokens: 0, onDelta: (_) {}),
      () => ask(input: String.fromCharCode(0xd800), onDelta: (_) {}),
      () => ask(requestId: 'bad/id', onDelta: (_) {}),
      () => ask(scope: 'bad/id', onDelta: (_) {}),
      () => ask(owner: 'bad/id', onDelta: (_) {}),
    ]) {
      expect((await run()).isErr, isTrue);
    }
    expect(streamCalls, 1);
  });

  test('foreign owner, foreign scope and missing persona fail closed', () async {
    expect(
      (await ask(owner: 'other', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect(
      (await ask(scope: 'foreign', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect(
      (await ask(scope: 'group', onDelta: (_) {})).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect(streamCalls, 0);
  });

  test('output cap is enforced after the streaming port settled', () async {
    facade = compose(outputCap: 7);
    output = '你😀a';
    final seen = <String>[];
    final result = await ask(requestId: 'r2', onDelta: seen.add);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.valueOrNull, isNull);
    expect(streamCalls, 1);
    // Deltas are an ephemeral preview: they may precede the final rejection.
    expect(seen, ['答', '复']);
  });

  test('malformed streamed output is a safe failure after one call', () async {
    output = String.fromCharCode(0xdc00);
    expect(
      (await ask(onDelta: (_) {})).failureOrNull?.code,
      FailureCode.modelUnavailable,
    );
    expect(streamCalls, 1);
  });

  test('streaming port failures propagate once without retries', () async {
    for (final code in [
      FailureCode.rateLimited,
      FailureCode.modelUnavailable,
      FailureCode.budgetExhausted,
      FailureCode.conflict,
    ]) {
      portFailure = Failure(code, 'safe existing runtime error');
      expect(
        (await ask(onDelta: (_) {})).failureOrNull?.code,
        code,
      );
    }
    expect(streamCalls, 4);
    expect(bufferedCalls, 0);
  });

  test('without a streaming port the buffered result arrives as one delta', () async {
    facade = compose(withStreamPort: false);
    final seen = <String>[];
    final result = await ask(onDelta: seen.add);
    expect(result.value.text, '答复');
    expect(seen, ['答复']);
    expect(bufferedCalls, 1);
    expect(streamCalls, 0);
    // A rejected buffered output must not publish a delta at all.
    facade = compose(withStreamPort: false, outputCap: 1);
    final rejected = <String>[];
    expect(
      (await ask(requestId: 'r2', onDelta: rejected.add))
          .failureOrNull
          ?.code,
      FailureCode.modelUnavailable,
    );
    expect(rejected, isEmpty);
  });
}
