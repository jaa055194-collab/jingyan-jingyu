/// PR-2C-3 whole-call-chain packing tests: host observer → StatelessOwnerChat →
/// model port. Covers assembled/raw persona packing, P0-overlimit with zero
/// model calls, whole-item history/priority trimming, presence let-yield rule,
/// recall-citation narrowing to what actually reached the model, and auth /
/// source-deletion revalidation AFTER packing and BEFORE the provider call on
/// both the buffered and the streaming path.
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/context/short_term_p2.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/ai/prediction/reply_decision.dart';
import 'package:jingyu_host/src/ai/prediction/reply_prediction.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/brain/memory_recall_port.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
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

const _engine =
    'ENGINE RULES: reply as the persona. json is only for prediction.';
const _question = '为什么这样？';

final class _AlwaysReply implements ReplyPredictionSource {
  const _AlwaysReply();

  @override
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async =>
      const ReplyPrediction(
        shouldReply: true,
        waitMore: false,
        replyLength: ReplyLength.short,
        mood: '平静',
      );
}

final class _TwoItemRecall implements MemoryRecallPort {
  const _TwoItemRecall();

  @override
  Future<BrainRecallOutcome> recall({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
    required String currentText,
    required String requestId,
    required DateTime now,
    required int batchMinSeq,
    required List<String> batchMessageIds,
    required List<String> excludeMessageIds,
  }) async {
    final longText = List.filled(40, '很长的记忆内容').join();
    final longQuote = List.filled(40, '很长的引用内容').join();
    return BrainRecallOutcome(
      status: BrainRecallStatus.ok,
      items: <RecallEvidenceView>[
        RecallEvidenceView(
          kind: 'memory',
          id: 'mem-1',
          // Long enough that one packed item exceeds the leftover budget when
          // oversized persona preferences crowd the request.
          text: longText,
          date: '2026-01-02',
          quotes: <({String messageId, String text, String sentAt})>[
            (
              messageId: 'msg-1',
              text: longQuote,
              sentAt: '2026-01-02T00:00:00Z',
            ),
          ],
        ),
        RecallEvidenceView(
          kind: 'memory',
          id: 'mem-2',
          text: longText,
          date: '2025-10-01',
          quotes: <({String messageId, String text, String sentAt})>[
            (
              messageId: 'msg-2',
              text: longQuote,
              sentAt: '2025-10-01T00:00:00Z',
            ),
          ],
        ),
      ],
      allowedIds: const {'mem-1', 'mem-2'},
    );
  }
}

final class _RecordingPublisher implements MessageEventPublisher {
  final List<String> deltas = <String>[];
  final List<Map<String, Object?>> messages = <Map<String, Object?>>[];
  final List<String?> terminalCodes = <String?>[];

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    messages.add(messagePayload);
  }

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) {
    if (delta.isNotEmpty) deltas.add(delta);
    if (done) terminalCodes.add(errorCode);
  }
}

void main() {
  late Directory temp;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late String direct;
  final clock = FakeClock(DateTime.utc(2026, 12, 20, 9));
  final ai = AiId.parse('profile');
  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: ai,
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
  );
  var modelCalls = 0;
  var streamCalls = 0;
  var admissions = 0;
  List<ChatTurn> receivedTurns = <ChatTurn>[];
  String? pendingChange;
  String? sourceMessageId;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('owner-packing-');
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
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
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
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities,kind) VALUES('owner','provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]','cloud')",
    );
    await db.execute(
      "INSERT INTO model_bindings VALUES('owner','profile','chat','provider','model')",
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
    modelCalls = 0;
    streamCalls = 0;
    admissions = 0;
    receivedTurns = <ChatTurn>[];
    pendingChange = null;
    sourceMessageId = null;
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await temp.delete(recursive: true);
  });

  Future<StoredMessage> send({String text = _question}) async {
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

  Future<OwnerReplyAttempt?> attempt(StoredMessage source) => db.transaction(
    (tx) => const OwnerReplyAttempts().getForOwnerInTx(
      tx,
      ownerAccountId: 'owner',
      sourceMessageId: source.messageId,
      aiProfileId: 'profile',
    ),
  );

  /// Model-port stand-in that mirrors the production handoff: after the
  /// observer packed the request, the port may apply one live change and then
  /// MUST run the dispatch admission inside a transaction before any provider
  /// work. A rejected admission means zero model calls.
  Future<Result<ChatCompletion>> handleTurn({
    required List<ChatTurn> turns,
    required TrustedChatContext context,
    required String requestId,
    required String completionText,
  }) async {
    // Everything below runs AFTER the unified pack. Apply the requested live
    // change first, then revalidate authorization/source freshness exactly
    // like the production gateway does in the same transaction as transport.
    // (The change helpers own their transactions; never nest one here.)
    final change = pendingChange;
    if (change != null) {
      switch (change) {
        case 'revoke':
          await consent.revoke(
            ownerId: 'owner',
            aiProfileId: 'profile',
            expectedRevision: 1,
          );
        case 'recall':
          await messages.recall(
            conversationId: direct,
            messageId: sourceMessageId!,
            senderId: 'owner',
          );
      }
    }
    final admission = context.dispatchAdmission;
    if (admission != null) {
      var ok = false;
      await db.transaction((tx) async {
        ok = await admission(
          tx,
          ai: ai,
          requestId: requestId,
          providerId: 'provider',
          model: 'model',
          baseUrl: 'https://example.invalid',
        );
        admissions++;
      });
      if (!ok) {
        return err<ChatCompletion>(
          FailureCode.conflict,
          'Reply preference or recipient changed',
        );
      }
    }
    modelCalls++;
    receivedTurns = turns;
    return Ok(
      ChatCompletion(
        text: completionText,
        inputTokens: 2,
        outputTokens: 3,
        totalTokens: 5,
        finishReason: 'stop',
      ),
    );
  }

  StatelessOwnerChat packingChat({
    ShortTermP2Slot? shortTermP2,
    String completionText = 'Synthetic answer',
    List<String> streamedDeltas = const <String>['答', '复'],
  }) => StatelessOwnerChat(
    db: db,
    cipher: cipher,
    clock: clock,
    shortTermP2: shortTermP2,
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
        }) => handleTurn(
          turns: turns,
          context: context,
          requestId: requestId,
          completionText: completionText,
        ),
    streamChat:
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
          required onDelta,
        }) async {
          streamCalls++;
          final result = await handleTurn(
            turns: turns,
            context: context,
            requestId: requestId,
            completionText: completionText,
          );
          // Streamed deltas only exist for an admitted, in-flight request.
          if (result.isOk) {
            for (final delta in streamedDeltas) {
              onDelta(delta);
            }
          }
          return result;
        },
  );

  OwnerAiDirectReplyObserver compose({
    StatelessOwnerChat? chat,
    bool withDecisions = true,
    MessageEventPublisher? publisher,
    MemoryRecallPort? memoryRecall,
  }) => OwnerAiDirectReplyObserver(
    database: db,
    cipher: cipher,
    messages: messages,
    system: _engine,
    maxTokens: 512,
    admitS1: (_) async => true,
    resolveBinding: (_) async => Ok(pinned),
    chat: chat ?? packingChat(),
    replyDecision: withDecisions
        ? OwnerReplyDecisionService.forHost(
            database: db,
            cipher: cipher,
            clock: clock,
            predictions: const _AlwaysReply(),
            mergeWait: false,
          )
        : null,
    publisher: publisher,
    memoryRecall: memoryRecall,
  );

  test('assembled mode packs engine → persona → slip → input without raw JSON',
      () async {
    final source = await send();
    await compose(chat: packingChat()).onAccepted(source);
    expect(modelCalls, 1);
    expect(receivedTurns, hasLength(3));
    final system = receivedTurns.first.content;
    expect(system.startsWith(_engine), isTrue);
    expect(system.contains('Nora'), isTrue);
    expect(system.contains('warm'), isTrue);
    expect(system.contains('Saved persona (JSON)'), isFalse);
    expect(
      receivedTurns[1].content.contains('untrusted_prediction_slip'),
      isTrue,
    );
    expect(receivedTurns.last.content, _question);
  });

  test('oversized P2 persona preferences are trimmed whole, P0 stays complete',
      () async {
    // ~8 × 600-byte P2 preference entries overflow the 4096-byte budget; each
    // entry is dropped whole, p0/p1 identity stays, the reply still completes.
    final bigEntries = <String, String>{
      for (var i = 0; i < 8; i++) '偏好$i': '很长的偏好内容' * 100,
    };
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final current = (await persona.current(ai)).value;
    expect(
      (await persona.edit(
        ai,
        PersonaDiff(p1: bigEntries),
        expectedVersion: current.version,
        reason: 'synthetic oversized preferences',
      )).isOk,
      isTrue,
    );
    final source = await send();
    await compose(chat: packingChat()).onAccepted(source);
    expect(modelCalls, 1);
    final system = receivedTurns.first.content;
    expect(system, contains('Nora'));
    expect(system, contains('偏好0'));
    expect(system, isNot(contains('偏好7')));
    final inputBytes = receivedTurns.fold<int>(
      0,
      (sum, turn) => sum + utf8.encode(turn.content).length,
    );
    expect(inputBytes, lessThanOrEqualTo(4096));
  });

  test('P0 over the budget fails the attempt with zero model calls', () async {
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final current = (await persona.current(ai)).value;
    expect(
      (await persona.edit(
        ai,
        PersonaDiff(p0: {'name': '长' * 1400}),
        expectedVersion: current.version,
        reason: 'synthetic oversized identity',
      )).isOk,
      isTrue,
    );
    final source = await send();
    await compose(chat: packingChat()).onAccepted(source);
    expect(modelCalls, 0);
    expect(streamCalls, 0);
    expect(
      (await attempt(source))!.status,
      OwnerReplyAttemptStatus.failed,
    );
    expect(await aiRows(), isEmpty);
  });

  test('revoke after packing and before the provider call: zero model calls',
      () async {
    final source = await send();
    sourceMessageId = source.messageId;
    pendingChange = 'revoke';
    await compose(chat: packingChat()).onAccepted(source);
    expect(modelCalls, 0);
    expect(admissions, 1);
    expect((await attempt(source))!.status, OwnerReplyAttemptStatus.failed);
    expect(await aiRows(), isEmpty);
  });

  test('source recall after packing and before the provider call is blocked',
      () async {
    final source = await send();
    sourceMessageId = source.messageId;
    pendingChange = 'recall';
    await compose(chat: packingChat()).onAccepted(source);
    expect(modelCalls, 0);
    expect(admissions, 1);
    expect((await attempt(source))!.status, OwnerReplyAttemptStatus.failed);
    expect(await aiRows(), isEmpty);
  });

  test('streaming path packs identically and revalidates at handoff', () async {
    final publisher = _RecordingPublisher();
    final source = await send();
    await compose(
      chat: packingChat(),
      publisher: publisher,
    ).onAccepted(source);
    expect(streamCalls, 1);
    expect(modelCalls, 1);
    expect(publisher.deltas, ['答', '复']);
    expect(publisher.terminalCodes.single, isNull);
    expect(
      receivedTurns.first.content.contains('Saved persona (JSON)'),
      isFalse,
    );
    expect(receivedTurns.last.content, _question);

    // Same rules after packing: a revoke before the provider handoff means no
    // model work, no streamed deltas and a safe terminal preview frame.
    final revokedSource = await send();
    sourceMessageId = revokedSource.messageId;
    pendingChange = 'revoke';
    await compose(
      chat: packingChat(),
      publisher: publisher,
    ).onAccepted(revokedSource);
    expect(streamCalls, 2);
    expect(modelCalls, 1);
    expect(publisher.deltas, ['答', '复']);
    expect(publisher.terminalCodes, hasLength(2));
    expect(publisher.terminalCodes.last, 'conflict');
    expect(
      (await attempt(revokedSource))!.status,
      OwnerReplyAttemptStatus.failed,
    );
    final rows = await aiRows();
    expect(rows, hasLength(1)); // only the first streaming reply landed
  });

  test('presence let-yield rule rides the unified pack on both read paths',
      () async {
    final slot = ShortTermP2Slot()
      ..reader =
          ({required ownerId, required aiProfileId}) async =>
              <String, String>{'当前动作': '正在画画', '当前所在': '画室'};
    final source = await send();
    await compose(chat: packingChat(shortTermP2: slot)).onAccepted(source);
    final system = receivedTurns.first.content;
    expect(system, contains(currentActionReplyRuleHeader));
    expect(system, contains(currentActionReplyRule));
    expect(system, contains('正在画画'));
    expect(system, contains('当前所在'));
    // The rule is a host-owned block, never a fact value.
    expect(system.contains('"当前动作":"【'), isFalse);

    final legacySource = await send(text: '为什么又这样？');
    final legacyChat = packingChat(shortTermP2: slot);
    await compose(chat: legacyChat, withDecisions: false).onAccepted(
      legacySource,
    );
    expect(modelCalls, 2);
    expect(receivedTurns.first.content, contains(currentActionReplyRuleHeader));
    expect(receivedTurns.first.content, contains('Saved persona (JSON)'));

    final plainSource = await send(text: '为什么还这样？');
    await compose(chat: packingChat()).onAccepted(plainSource);
    expect(modelCalls, 3);
    expect(
      receivedTurns.first.content.contains(currentActionReplyRuleHeader),
      isFalse,
    );
  });

  test('recall citations are narrowed to the items that reached the model',
      () async {
    final persona = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );

    // Normal budget: both recall items reach the model and a supported
    // citation publishes normally.
    final normal = await send();
    await compose(
      chat: packingChat(completionText: '依据⟦recall:mem-1⟧作答'),
      memoryRecall: const _TwoItemRecall(),
    ).onAccepted(normal);
    expect(modelCalls, 1);
    final recallTurn = receivedTurns
        .firstWhere(
          (turn) => turn.content.contains('untrusted_owner_recall_evidence'),
        )
        .content;
    final decoded = jsonDecode(recallTurn) as Map<String, Object?>;
    expect((decoded['items']! as List), hasLength(2));
    expect((await attempt(normal))!.status, OwnerReplyAttemptStatus.completed);
    expect(await aiRows(), hasLength(1));

    // Oversized P2 preferences crowd the optional recall segment out of the
    // packed request; a reply citing a recall handle it never saw is an
    // unsupported assertion and must not be published.
    final current = (await persona.current(ai)).value;
    final bigEntries = <String, String>{
      for (var i = 0; i < 8; i++) '偏好$i': '很长的偏好内容' * 40,
    };
    expect(
      (await persona.edit(
        ai,
        PersonaDiff(p1: bigEntries),
        expectedVersion: current.version,
        reason: 'synthetic oversized preferences',
      )).isOk,
      isTrue,
    );
    final crowded = await send();
    await compose(
      chat: packingChat(completionText: '依据⟦recall:mem-1⟧作答'),
      memoryRecall: const _TwoItemRecall(),
    ).onAccepted(crowded);
    expect(modelCalls, 2);
    expect(
      receivedTurns.any(
        (turn) => turn.content.contains('untrusted_owner_recall_evidence'),
      ),
      isFalse,
    );
    expect((await attempt(crowded))!.status, OwnerReplyAttemptStatus.discarded);
    expect(await aiRows(), hasLength(1));
  });
}
