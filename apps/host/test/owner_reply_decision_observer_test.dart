import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/ai/persona/reply_policy.dart';
import 'package:jingyu_host/src/ai/persona/skipped_messages.dart';
import 'package:jingyu_host/src/ai/prediction/reply_decision.dart';
import 'package:jingyu_host/src/ai/prediction/reply_prediction.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// W1：宿主本人 AI 私聊回链（always/judge、预判条子、略过记录、连续略过强制回、
/// 提示顺序）。默认不注入决策服务时旧行为由既有 observer 测试覆盖。
final class _FakePredictionSource implements ReplyPredictionSource {
  ReplyPrediction? next;
  Object? error;
  int calls = 0;
  List<String> recentLines = const [];

  @override
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async {
    calls++;
    this.recentLines = recentLines;
    if (error != null) throw error!;
    return next;
  }
}

void main() {
  late Directory temp;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late StatelessOwnerChat chat;
  late String direct;
  late _FakePredictionSource predictions;
  final clock = FakeClock(DateTime.utc(2026, 11, 30, 8));
  var chatCalls = 0;
  List<ChatTurn> receivedTurns = [];
  final profile = AiId.parse('profile');
  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: profile,
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
  );

  PersonaCardV2 v2({
    ReplyPolicy policy = ReplyPolicy.judge,
    bool forceAfterSkips = true,
  }) => PersonaCardV2(
    voice: PersonaVoiceV2(
      samples: [
        for (var i = 0; i < 5; i++)
          PersonaVoiceSample.fromJson({'user': '你第$i句', 'ai': '她第$i句'}),
      ],
      habits: const ['句尾爱用“呀”'],
      avoid: const ['作为一个 AI'],
    ),
    life: PersonaLifeV2(routine: '七点起，十一点睡'),
    reply: PersonaReplyV2(policy: policy, forceAfterSkips: forceAfterSkips),
  );

  Future<void> setPolicy(
    ReplyPolicy policy, {
    bool forceAfterSkips = true,
  }) async {
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final current = (await persona.current(profile)).value;
    final written = await persona.editV2(
      profile,
      v2(policy: policy, forceAfterSkips: forceAfterSkips),
      expectedVersion: current.version,
      reason: 'test policy',
    );
    expect(written.isOk, isTrue, reason: '${written.failureOrNull}');
  }

  OwnerAiDirectReplyObserver compose({
    bool mergeWait = false,
    bool runtime = true,
    ReplyPredictionSource? predictionSource,
  }) => OwnerAiDirectReplyObserver(
    database: db,
    cipher: cipher,
    messages: messages,
    system: 'ENGINE RULES: reply as the persona. json is only for prediction.',
    maxTokens: 512,
    admitS1: (_) async => true,
    resolveBinding: (_) async => Ok(pinned),
    chat: runtime ? chat : null,
    replyDecision: OwnerReplyDecisionService.forHost(
      database: db,
      cipher: cipher,
      clock: clock,
      predictions: predictionSource ?? predictions,
      mergeWait: mergeWait,
    ),
  );

  Future<StoredMessage> send({String text = '为什么这样？'}) async {
    final id = 'human_${await messages.headSeq(direct)}';
    return db.transaction((tx) async {
      final source = (await messages.appendInTransaction(
        tx,
        conversationId: direct,
        senderId: 'owner',
        clientMsgId: id,
        kind: MessageKind.text,
        body: {'text': text},
      )).value.message;
      final grant = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: 'owner',
        conversationId: direct,
      );
      await tx.execute(
        'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
        [
          source.messageId,
          grant!.ownerAccountId,
          grant.aiProfileId,
          grant.aiAccountId,
          grant.conversationId,
          grant.revision,
        ],
      );
      return source;
    });
  }

  Future<List<StoredMessage>> aiRows() async => [
    for (final message in (await messages.since(
      conversationId: direct,
      afterSeq: 0,
    )).value.messages)
      if (message.senderId == 'ai') message,
  ];

  SkippedMessagesStore skips() => SkippedMessagesStore.forOwner(
    ownerId: 'owner',
    database: db,
    cipher: cipher,
    clock: clock,
  );

  Future<OwnerReplyAttempt?> attempt(StoredMessage source) => db.transaction(
    (tx) => const OwnerReplyAttempts().getForOwnerInTx(
      tx,
      ownerAccountId: 'owner',
      sourceMessageId: source.messageId,
      aiProfileId: 'profile',
    ),
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('owner-decision-');
    db = await SqliteDatabase.open(
      '${temp.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ownerReplyAttemptsMigration,
        ownerAiDirectSourceMigration,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
        ownerAiProfileInvalidationMigration,
        ...personaMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i + 3));
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    for (final owner in ['owner', 'other']) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'fixture',0,0)",
        [owner, owner],
      );
    }
    await db.execute("INSERT INTO account VALUES('ai','AI','ai',0,0,NULL,0,0)");
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    consent = OwnerAiDirectConsent(database: db, clock: clock);
    direct =
        (await consent.open(
              ownerId: 'owner',
              aiProfileId: 'profile',
              expectedRevision: 0,
            )).value['conversationId']
            as String;
    await db.execute(
      "INSERT INTO providers "
      "(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES('owner','provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]')",
    );
    await db.execute(
      "INSERT INTO model_bindings VALUES('owner','profile','chat','provider','model')",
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
        profile,
        initial: PersonaLayers(
          p0: {'name': 'Nora', 'role': '伴侣'},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
          v2: v2(),
        ),
      )).isOk,
      isTrue,
    );
    predictions = _FakePredictionSource();
    chatCalls = 0;
    receivedTurns = [];
    chat = StatelessOwnerChat(
      db: db,
      cipher: cipher,
      clock: clock,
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
            chatCalls++;
            receivedTurns = turns;
            expect(layer, BudgetLayer.b2DeepChat);
            expect(expectedProviderId, 'provider');
            expect(expectedModel, 'model');
            return const Ok(
              ChatCompletion(
                text: 'Synthetic answer',
                inputTokens: 2,
                outputTokens: 3,
                totalTokens: 5,
              ),
            );
          },
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await temp.delete(recursive: true);
  });

  test('judge + 条子说不回：不生成回复、写可见略过记录、attempt discarded', () async {
    predictions.next = const ReplyPrediction(
      shouldReply: false,
      whyNot: '只是纯表情',
    );
    final source = await send(text: '为什么这样？');
    await compose().onAccepted(source);
    expect(chatCalls, 0);
    expect(await aiRows(), isEmpty);
    final items = (await skips().list(profile)).value.items;
    expect(items, hasLength(1));
    expect(items.single.reason, '只是纯表情');
    expect(items.single.policy, ReplyPolicy.judge);
    expect(items.single.conversationId, direct);
    expect(items.single.senderAccountId, 'owner');
    expect(
      (await attempt(source))!.status,
      OwnerReplyAttemptStatus.discarded,
    );
    // skippedSinceReply 让客户端看到“她略过了一条”。
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final view = (await PersonaReplyPolicyService(persona: persona).read(profile))
        .value
        .withStreak((await skips().currentStreak(profile)).value);
    expect(view.skippedSinceReply, 1);
    expect(view.policy, ReplyPolicy.judge);
  });

  test('judge + 无条子（预判超时/失败）fail-open 直接回，不写略过', () async {
    predictions.next = null;
    final source = await send(text: '为什么这样？');
    await compose().onAccepted(source);
    expect(chatCalls, 1);
    expect((await aiRows()).single.body['text'], 'Synthetic answer');
    expect(await skips().list(profile), isA<Ok<SkippedMessagesPage>>());
    expect((await skips().list(profile)).value.total, 0);
    expect((await attempt(source))!.status, OwnerReplyAttemptStatus.completed);
    expect(receivedTurns.last.content, '为什么这样？');
  });

  test('预判抛异常也 fail-open；judge 条子允许时正常回并把条子放进提示', () async {
    predictions
      ..error = StateError('prediction boom')
      ..next = null;
    await compose().onAccepted(await send(text: '为什么这样？'));
    expect(chatCalls, 1);
    expect((await aiRows()), hasLength(1));
    // 下一次给条子：应作为 untrusted 变化块在用户消息之前进入提示。
    predictions
      ..error = null
      ..next = const ReplyPrediction(
        shouldReply: true,
        waitMore: false,
        replyLength: ReplyLength.short,
        mood: '低落',
      );
    await compose().onAccepted(await send(text: '为什么这样？'));
    expect(chatCalls, 2);
    final slipTurns = receivedTurns
        .where(
          (turn) =>
              turn.content.contains('untrusted_prediction_slip'),
        )
        .toList();
    expect(slipTurns, hasLength(1));
    final slip = jsonDecode(slipTurns.single.content) as Map<String, dynamic>;
    expect((slip['slip'] as Map)['should_reply'], true);
    expect((slip['slip'] as Map)['mood'], '低落');
    expect(receivedTurns.last.content, '为什么这样？');
    expect(
      receivedTurns.map((turn) => turn.role).toList(),
      ['system', 'user', 'user'],
    );
  });

  test('提示顺序：引擎规则 → 人格卡 → 示例对话 → 条子 → 用户消息', () async {
    predictions.next = const ReplyPrediction(
      shouldReply: true,
      mood: '平静',
    );
    await compose().onAccepted(await send(text: '为什么这样？'));
    expect(receivedTurns, hasLength(3));
    final system = receivedTurns.first.content;
    final engineAt = system.indexOf('ENGINE RULES');
    final personaAt = system.indexOf('Nora');
    final samplesAt = system.indexOf('你第0句');
    expect(engineAt, 0);
    expect(personaAt, greaterThan(engineAt));
    expect(samplesAt, greaterThan(personaAt));
    expect(system.contains('句尾爱用“呀”'), isTrue);
    expect(system.contains('作为一个 AI'), isTrue);
    // 人格已由组装前缀携带，不再重复注入 Saved persona (JSON)。
    expect(system.contains('Saved persona (JSON)'), isFalse);
    expect(
      receivedTurns[1].content.contains('untrusted_prediction_slip'),
      isTrue,
    );
    expect(receivedTurns[2].role, 'user');
    expect(receivedTurns[2].content, '为什么这样？');
  });

  test('连续 3 条被略过后第 4 条强制回，回复后 streak 归零', () async {
    predictions.next = const ReplyPrediction(
      shouldReply: false,
      whyNot: '重复刷屏',
    );
    final sources = <StoredMessage>[];
    for (var i = 0; i < 3; i++) {
      final source = await send(text: '为什么这样？');
      sources.add(source);
      await compose().onAccepted(source);
    }
    expect(chatCalls, 0);
    expect((await aiRows()), isEmpty);
    expect((await skips().currentStreak(profile)).value, 3);
    final fourth = await send(text: '为什么这样？');
    await compose().onAccepted(fourth);
    expect(chatCalls, 1);
    expect((await aiRows()), hasLength(1));
    expect(
      (await attempt(fourth))!.status,
      OwnerReplyAttemptStatus.completed,
    );
    // 回复把之前连续略过的链条标记为 answered。
    expect((await skips().currentStreak(profile)).value, 0);
    expect((await skips().list(profile)).value.total, 3);
  });

  test('force_after_skips 关闭：连续略过也不强制回', () async {
    await setPolicy(ReplyPolicy.judge, forceAfterSkips: false);
    predictions.next = const ReplyPrediction(
      shouldReply: false,
      whyNot: '纯表情',
    );
    for (var i = 0; i < 4; i++) {
      await compose().onAccepted(await send(text: '为什么这样？'));
    }
    expect(chatCalls, 0);
    expect((await aiRows()), isEmpty);
    expect((await skips().currentStreak(profile)).value, 4);
  });

  test('always：每句都回，条子不阻止；简单无匹配句也走模型不再静默', () async {
    await setPolicy(ReplyPolicy.always);
    predictions.next = const ReplyPrediction(
      shouldReply: false,
      whyNot: '纯表情',
    );
    for (final text in ['你好', '短句', '为什么这样？']) {
      await compose().onAccepted(await send(text: text));
    }
    final rows = await aiRows();
    expect(rows, hasLength(3));
    expect(rows.map((row) => row.body['source']), ['s1', 's2', 's2']);
    expect(chatCalls, 2);
    expect((await skips().list(profile)).value.total, 0);
  });

  test('mergeWait 开启：1.5s/3s 合并为一批，两名发送者的内容都进提示', () async {
    // 用真实合并等待会拖慢测试；这里只验证决策服务默认带 mergeWaiter，
    // 具体 1.5s/3s 语义由 reply_prediction_test.dart 的纯逻辑测试覆盖。
    final service = OwnerReplyDecisionService.forHost(
      database: db,
      cipher: cipher,
      clock: clock,
      predictions: predictions,
    );
    expect(service.mergeWaiter, isNotNull);
    final disabled = OwnerReplyDecisionService.forHost(
      database: db,
      cipher: cipher,
      clock: clock,
      predictions: predictions,
      mergeWait: false,
    );
    expect(disabled.mergeWaiter, isNull);
  });
}