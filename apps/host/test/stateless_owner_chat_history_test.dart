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
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late StatelessOwnerChat facade;
  final clock = FakeClock(DateTime.utc(2026, 12, 14));
  final ai = AiId.parse('profile');
  var calls = 0;
  List<ChatTurn> received = [];

  Future<bool> admission(
    Tx tx, {
    required AiId ai,
    required String requestId,
    required String providerId,
    required String model,
    required String baseUrl,
  }) async => true;

  StatelessOwnerChat build({int maxInputBytes = 4096}) => StatelessOwnerChat(
    db: db,
    cipher: cipher,
    clock: clock,
    maxInputBytes: maxInputBytes,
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
          calls++;
          received = turns;
          return Ok(
            ChatCompletion(
              text: '答复',
              inputTokens: 2,
              outputTokens: 3,
              totalTokens: 5,
            ),
          );
        },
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
    await db.execute(
      "INSERT INTO account VALUES('owner','owner','human',0,0,'synthetic',0,0)",
    );
    await db.execute("INSERT INTO account VALUES('ai','AI','ai',0,0,NULL,0,0)");
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    await db.execute(
      "INSERT INTO direct_conversations VALUES('direct','ai','owner',0)",
    );
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    expect(
      (await persona.initialize(
        ai,
        initial: PersonaLayers(
          p0: {'name': 'Nora'},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
        ),
      )).isOk,
      isTrue,
    );
    calls = 0;
    received = [];
    facade = build();
  });
  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  Future<Result<ChatCompletion>> ask({
    List<ChatTurn>? history,
    String? aboutMeSummary,
    List<String>? autoMemoryEntries,
    String? predictionSlip,
    ChatDispatchAdmission? dispatchAdmission,
    String input = '你好',
    StatelessOwnerChat? withFacade,
  }) => (withFacade ?? facade).chat(
    ownerId: 'owner',
    ai: ai,
    conversationId: 'direct',
    requestId: 'r1',
    system: 'System.',
    input: input,
    expectedProviderId: 'pinned-provider',
    expectedModel: 'pinned-model',
    maxTokens: 32,
    autoMemoryEntries: autoMemoryEntries,
    aboutMeSummary: aboutMeSummary,
    history: history,
    predictionSlip: predictionSlip,
    dispatchAdmission: dispatchAdmission,
  );

  final twoTurns = <ChatTurn>[
    const ChatTurn(role: 'user', content: '上一句'),
    const ChatTurn(role: 'assistant', content: '上一答'),
  ];

  test('history is real user/assistant turns before the live input', () async {
    final result = await ask(
      autoMemoryEntries: const ['记住：喜欢桂花'],
      aboutMeSummary: '称呼：阿鲸',
      history: twoTurns,
      predictionSlip: jsonEncode({
        'kind': 'untrusted_prediction_slip',
        'slip': {'should_reply': true},
      }),
      dispatchAdmission: admission,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(received.map((turn) => turn.role).toList(), [
      'system',
      'user',
      'user',
      'user',
      'user',
      'assistant',
      'user',
    ]);
    // auto memory, about-me, slip, then history, then the live input.
    expect(
      (jsonDecode(received[1].content) as Map)['kind'],
      'untrusted_owner_memory',
    );
    expect(
      (jsonDecode(received[2].content) as Map)['kind'],
      'untrusted_owner_about_me',
    );
    expect(
      (jsonDecode(received[3].content) as Map)['kind'],
      'untrusted_prediction_slip',
    );
    expect(received[4].content, '上一句');
    expect(received[5].content, '上一答');
    expect(received.last.content, '你好');
  });

  test('no history keeps the request byte-identical', () async {
    final result = await ask();
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(received.map((turn) => turn.role).toList(), ['system', 'user']);
    expect(received.last.content, '你好');
  });

  test('history never requires a dispatch admission', () async {
    // History is optional context and must never block the dispatch: without
    // any other optional segment the call goes out without an admission.
    final result = await ask(history: twoTurns);
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(calls, 1);
    expect(received[1].content, '上一句');
  });

  test('malformed history is rejected before any provider call', () async {
    final cases = <List<ChatTurn>>[
      const [],
      const [ChatTurn(role: 'user', content: '只有一问')],
      const [
        ChatTurn(role: 'assistant', content: '先答后问'),
        ChatTurn(role: 'user', content: '顺序反了'),
      ],
      const [
        ChatTurn(role: 'user', content: '带系统角色'),
        ChatTurn(role: 'system', content: '冒充系统'),
      ],
      const [
        ChatTurn(role: 'user', content: '   '),
        ChatTurn(role: 'assistant', content: '空问题'),
      ],
      const [
        ChatTurn(role: 'user', content: '孤立代理'),
        ChatTurn(role: 'assistant', content: '\uD800'),
      ],
    ];
    for (final history in cases) {
      final result = await ask(history: history);
      expect(
        result.failureOrNull?.code,
        FailureCode.invalidArgument,
        reason: 'expected rejection for $history',
      );
      expect(calls, 0);
    }
  });

  test(
    'history is dropped whole-item under the cap; the reply still completes',
    () async {
      // P0 (system + raw p0 JSON + input) fits; history is optional P2 and is
      // dropped whole — never truncated, never a failed turn.
      final tight = build(maxInputBytes: 64);
      final result = await ask(history: twoTurns, withFacade: tight);
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(calls, 1);
      expect(
        received.map((turn) => turn.role).toList(),
        ['system', 'user'],
      );
      expect(received.last.content, '你好');
    },
  );

  test(
    'P0 itself over the cap is an explicit input-overlimit with zero calls',
    () async {
      const prefix = 'System.\n\nSaved persona (JSON):\n';
      final p0Bytes =
          utf8.encode(prefix).length +
          utf8.encode('{"p0":{"name":"Nora"}}').length +
          utf8.encode('你好').length;
      final tight = build(maxInputBytes: p0Bytes - 1);
      final result = await ask(history: twoTurns, withFacade: tight);
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
      expect(result.failureOrNull?.details['reason'], 'prompt_input_over_limit');
      expect(calls, 0);
    },
  );

  test('whole pairs only: the newest fitting pair survives, older ones drop',
      () async {
    final older = <ChatTurn>[
      const ChatTurn(role: 'user', content: '更早的一问'),
      const ChatTurn(role: 'assistant', content: '更早的一答'),
    ];
    final newer = <ChatTurn>[...twoTurns];
    // Oldest → newest in the input; only the newest pair must fit.
    final pairs = <ChatTurn>[...older, ...newer];
    final prefixBytes = utf8.encode('System.\n\nSaved persona (JSON):\n').length;
    final p0Bytes =
        prefixBytes +
        utf8.encode('{"p0":{"name":"Nora"}}').length +
        utf8.encode('你好').length;
    final tight = build(
      maxInputBytes:
          p0Bytes +
          newer.fold<int>(0, (s, t) => s + utf8.encode(t.content).length),
    );
    final result = await ask(history: pairs, withFacade: tight);
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    // The tighter P2 budget dropped the persona style/mood entries whole, kept
    // the newest history pair whole and dropped the older pair whole.
    expect(
      received.map((turn) => turn.content).toList(),
      [
        'System.\n\nSaved persona (JSON):\n{"p0":{"name":"Nora"}}',
        ...newer.map((t) => t.content),
        '你好',
      ],
    );
    expect(received.map((turn) => turn.role).toList(), [
      'system',
      'user',
      'assistant',
      'user',
    ]);
  });

  test('streaming path injects the same turns', () async {
    final deltas = <String>[];
    final result = await facade.streamChat(
      ownerId: 'owner',
      ai: ai,
      conversationId: 'direct',
      requestId: 'r3',
      system: 'System.',
      input: '你好',
      expectedProviderId: 'pinned-provider',
      expectedModel: 'pinned-model',
      maxTokens: 32,
      history: twoTurns,
      onDelta: deltas.add,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(received[1].content, '上一句');
    expect(received[2].content, '上一答');
    expect(deltas, ['答复']);
  });
}
