import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/owner_history_context.dart';
import 'package:jingyu_host/src/ai/memory/owner_history_context_migration.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/brain/memory_recall_port.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_direct_history.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/composition/owner_history_context_adapter.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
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

void main() {
  late Directory temp;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late OwnerHistoryContext historyContext;
  late StatelessOwnerChat chat;
  late String direct;
  final clock = FakeClock(DateTime.utc(2026, 12, 14));
  var calls = 0;
  List<ChatTurn> receivedTurns = [];
  Future<void> Function()? duringModelCall;

  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: AiId.parse('profile'),
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
  );

  OwnerAiDirectReplyObserver compose({MemoryRecallPort? memoryRecall}) =>
      OwnerAiDirectReplyObserver(
        database: db,
        cipher: cipher,
        messages: messages,
        system: 'Trusted system.',
        maxTokens: 32,
        admitS1: (_) async => true,
        resolveBinding: (_) async => Ok(pinned),
        chat: chat,
        attempts: const OwnerReplyAttempts(),
        historyContext: historyContextPortFor(historyContext),
        history: OwnerDirectHistory(cipher: cipher),
        memoryRecall: memoryRecall,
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

  /// One already published turn: owner text, AI reply and the attempt row that
  /// is the only sanctioned pairing record.
  Future<void> publishEarlierTurn({
    String userText = '上一句',
    String replyText = '上一答',
  }) async {
    await db.transaction((tx) async {
      final user = (await messages.appendInTransaction(
        tx,
        conversationId: direct,
        senderId: 'owner',
        clientMsgId: 'earlier-user',
        kind: MessageKind.text,
        body: {'text': userText},
      )).value.message;
      final requestId = 'earlier-request';
      final reply = (await messages.appendInTransaction(
        tx,
        conversationId: direct,
        senderId: 'ai',
        clientMsgId: requestId,
        kind: MessageKind.text,
        body: {'text': replyText, 'source': 's2'},
      )).value.message;
      await tx.execute(
        'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,owner_account_id,ai_account_id,'
        "conversation_id,grant_revision,request_id,status,reply_id) VALUES(?,?,?,?,?,0,?,'completed',?)",
        [user.messageId, 'profile', 'owner', 'ai', direct, requestId, reply.messageId],
      );
    });
  }

  Future<List<StoredMessage>> rows() async =>
      (await messages.since(conversationId: direct, afterSeq: 0)).value.messages;

  Future<OwnerReplyAttempt?> attempt(StoredMessage source) => db.transaction(
    (tx) => const OwnerReplyAttempts().getForOwnerInTx(
      tx,
      ownerAccountId: 'owner',
      sourceMessageId: source.messageId,
      aiProfileId: 'profile',
    ),
  );

  Future<void> setEnabled(bool enabled) async {
    final current = await historyContext.settings(
      owner: 'owner',
      aiId: 'profile',
    );
    final written = await historyContext.settings(
      owner: 'owner',
      aiId: 'profile',
      write: (
        expectedRevision: current.value['revision']! as int,
        enabled: enabled,
      ),
    );
    expect(written.isOk, isTrue, reason: written.failureOrNull?.message);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('history-context-observer-');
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
        ...ownerHistoryContextMigrations,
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
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities,kind)"
      " VALUES('owner','provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]','cloud')",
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
        AiId.parse('profile'),
        initial: PersonaLayers(
          p0: {'name': 'Nora'},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
        ),
      )).isOk,
      isTrue,
    );
    historyContext = OwnerHistoryContext(database: db, clock: clock);

    calls = 0;
    receivedTurns = [];
    duringModelCall = null;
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
            calls++;
            receivedTurns = turns;
            await duringModelCall?.call();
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

  test('default-on sends the earlier complete turn as real turns', () async {
    await publishEarlierTurn();
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    final roles = receivedTurns.map((turn) => turn.role).toList();
    expect(roles, containsAllInOrder(['user', 'assistant', 'user']));
    expect(receivedTurns[roles.indexOf('assistant')].content, '上一答');
    expect(receivedTurns.last.content, '为什么这样？');
    expect((await rows()).last.body['text'], 'Synthetic answer');
    expect(
      (await attempt(source))!.status,
      OwnerReplyAttemptStatus.completed,
    );
  });

  test('switch off sends no history', () async {
    await publishEarlierTurn();
    await setEnabled(false);
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect(receivedTurns.any((turn) => turn.content == '上一句'), isFalse);
    expect((await rows()).last.body['text'], 'Synthetic answer');
  });

  test('switch turned off before publish discards the reply', () async {
    await publishEarlierTurn();
    duringModelCall = () => setEnabled(false);
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect(receivedTurns.any((turn) => turn.content == '上一句'), isTrue);
    expect(
      (await rows()).where((row) => row.senderId == 'ai').length,
      1,
      reason: 'only the earlier published reply exists',
    );
    final finished = await attempt(source);
    expect(finished!.status, OwnerReplyAttemptStatus.discarded);
    expect(finished.failureCode, FailureCode.conflict);
  });

  test('S1 neither loads nor injects history while S2 does', () async {
    await publishEarlierTurn();
    // S1: a curated simple greeting answers without any model call, so no
    // history can be loaded or injected.
    final s1 = await send(text: '你好');
    await compose().onAccepted(s1);
    expect(calls, 0, reason: 'S1 must not call the model');
    expect(receivedTurns, isEmpty);
    expect((await rows()).last.body['text'], '你好呀');
    expect((await rows()).last.body['source'], 's1');

    // Same fixture, S2 input: the earlier complete turn is injected.
    final s2 = await send(text: '为什么这样？');
    await compose().onAccepted(s2);
    expect(calls, 1);
    expect(receivedTurns.any((turn) => turn.content == '上一句'), isTrue);
    expect(receivedTurns.any((turn) => turn.content == '上一答'), isTrue);
  });

  test('a recalled history source before publish discards the reply', () async {
    await publishEarlierTurn();
    duringModelCall = () async {
      await db.execute(
        'UPDATE messages SET recalled_at=? WHERE sender_id=? AND client_msg_id=?',
        ['2026-12-14T05:00:00.000Z', 'owner', 'earlier-user'],
      );
    };
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    final finished = await attempt(source);
    expect(finished!.status, OwnerReplyAttemptStatus.discarded);
    expect(finished.failureCode, FailureCode.conflict);
  });

  test('an unpublished earlier owner text never becomes history', () async {
    await db.transaction((tx) async {
      await messages.appendInTransaction(
        tx,
        conversationId: direct,
        senderId: 'owner',
        clientMsgId: 'orphan',
        kind: MessageKind.text,
        body: {'text': '没人回答我'},
      );
    });
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect(receivedTurns.any((turn) => turn.content == '没人回答我'), isFalse);
  });

  test('a no-evidence recall still sends the recent turns to the model',
      () async {
    await publishEarlierTurn();
    final source = await send();
    await compose(memoryRecall: _NoEvidenceRecall()).onAccepted(source);
    expect(calls, 1, reason: 'no evidence must never replace the model reply');
    expect(receivedTurns.any((turn) => turn.content == '上一句'), isTrue);
    expect(receivedTurns.any((turn) => turn.content == '上一答'), isTrue);
    expect((await rows()).last.body['text'], 'Synthetic answer');
    expect(
      (await attempt(source))!.status,
      OwnerReplyAttemptStatus.completed,
    );
  });
}

/// Recall that ran and found nothing: the reply must still reach the model with
/// the recent turns, instead of a canned sentence that hides them.
final class _NoEvidenceRecall implements MemoryRecallPort {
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
  }) async => const BrainRecallOutcome(
    status: BrainRecallStatus.noEvidence,
    items: [],
    allowedIds: {},
  );
}
