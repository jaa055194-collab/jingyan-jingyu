import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/brain/brain_liveness_settings.dart';
import 'package:jingyu_host/src/brain/brain_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_liveness.dart';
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

/// M07 default-host liveness adapter against the real owner-reply observer:
/// curated meme S1, bounded pacing, one-turn domain context and the at-most-once
/// attempt ledger. No real provider, no sound output.
void main() {
  late SqliteDatabase db;
  late Directory temp;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late StatelessOwnerChat chat;
  late String direct;
  final clock = FakeClock(DateTime.utc(2026, 11, 17, 4));
  var calls = 0;
  var failInvalidArgumentFirst = false;
  List<ChatTurn> receivedTurns = <ChatTurn>[];
  final dispatchedSystems = <String>[];
  final sleeps = <Duration>[];
  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: AiId.parse('profile'),
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
  );

  OwnerReplyLiveness liveness({BrainLivenessSettings? settings}) =>
      OwnerReplyLiveness(
        database: db,
        cipher: cipher,
        clock: clock,
        settings: settings,
        sleep: (delay) async => sleeps.add(delay),
      );

  OwnerAiDirectReplyObserver compose(OwnerReplyLiveness? live) =>
      OwnerAiDirectReplyObserver(
        database: db,
        cipher: cipher,
        messages: messages,
        system: 'Trusted system.',
        maxTokens: 32,
        admitS1: (_) async => true,
        resolveBinding: (_) async => Ok(pinned),
        chat: chat,
        liveness: live,
      );

  Future<StoredMessage> send(String text) async {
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
      await tx.execute(
        'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
        [source.messageId, 'owner', 'profile', 'ai', direct, 1],
      );
      return source;
    });
  }

  Future<List<StoredMessage>> rows() async => (await messages.since(
    conversationId: direct,
    afterSeq: 0,
  )).value.messages;

  Future<OwnerReplyAttempt?> attemptOf(StoredMessage source) =>
      db.transaction(
        (tx) => const OwnerReplyAttempts().getForOwnerInTx(
          tx,
          ownerAccountId: 'owner',
          sourceMessageId: source.messageId,
          aiProfileId: 'profile',
        ),
      );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('owner-liveness-');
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
        ...personaMigrations,
        ...brainMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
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
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) VALUES('owner','provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]')",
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
          p1: {'style': 'warm', 'stance': '偏爱清淡口味'},
          p2: {'mood': 'calm'},
        ),
      )).isOk,
      isTrue,
    );
    calls = 0;
    failInvalidArgumentFirst = false;
    receivedTurns = <ChatTurn>[];
    dispatchedSystems.clear();
    sleeps.clear();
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
            dispatchedSystems.add(turns.first.content);
            if (failInvalidArgumentFirst) {
              failInvalidArgumentFirst = false;
              return err<ChatCompletion>(FailureCode.invalidArgument, 'too big');
            }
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

  test('curated meme answers a simple message through S1 without S2', () async {
    final source = await send('笑死');
    await compose(liveness()).onAccepted(source);
    expect(calls, 0, reason: 'S1 direct answer must not start the main model');
    final messagesRows = await rows();
    expect(messagesRows, hasLength(2));
    expect(messagesRows.last.senderId, 'ai');
    expect(messagesRows.last.body, {
      'text': '哈哈哈',
      'source': 's1',
      'activityRefs': <String>[],
    });
    final attempt = await attemptOf(source);
    expect(attempt!.status, OwnerReplyAttemptStatus.completed);
    expect(attempt.replyId, messagesRows.last.messageId);
  });

  test('complex message gets bounded pacing, then S2 exactly once', () async {
    final source = await send('为什么这样？');
    await compose(liveness()).onAccepted(source);
    expect(calls, 1);
    final messagesRows = await rows();
    // One owner message and exactly one AI message: no standalone filler line.
    expect(messagesRows, hasLength(2));
    expect(messagesRows[0].body, {'text': '为什么这样？'});
    expect(messagesRows[1].senderId, 'ai');
    expect(messagesRows[1].body, {
      'text': 'Synthetic answer',
      'source': 's2',
      'activityRefs': <String>[],
    });
    expect(sleeps, hasLength(1));
    expect(sleeps.single.inSeconds, inInclusiveRange(1, 4));
    final attempt = await attemptOf(source);
    expect(attempt!.status, OwnerReplyAttemptStatus.completed);
    expect(attempt.replyId, messagesRows[1].messageId);
  });

  test('a stored padding switch never adds a standalone filler line', () async {
    await db.execute(
      'INSERT INTO brain_liveness_settings VALUES(?,?,?,?,?,?)',
      ['owner', 'profile', 1, 1, 1, clock.now().toIso8601String()],
    );
    final source = await send('为什么这样？');
    await compose(liveness()).onAccepted(source);
    expect(sleeps, hasLength(1));
    final messagesRows = await rows();
    expect(messagesRows, hasLength(2));
    expect(messagesRows.last.body, containsPair('text', 'Synthetic answer'));
    expect(messagesRows.last.body, containsPair('source', 's2'));
    expect(
      messagesRows.any((row) => row.body['text'] == '嗯……'),
      isFalse,
      reason: 'the retired S1 padding line must never be stored',
    );
  });

  test('owner-disabled padding and pacing keep the plain S2 path', () async {
    await db.execute(
      'INSERT INTO brain_liveness_settings VALUES(?,?,?,?,?,?)',
      ['owner', 'profile', 0, 0, 1, clock.now().toIso8601String()],
    );
    final source = await send('为什么这样？');
    await compose(liveness()).onAccepted(source);
    expect(sleeps, isEmpty);
    final messagesRows = await rows();
    expect(messagesRows, hasLength(2));
    expect(messagesRows.last.body, containsPair('text', 'Synthetic answer'));
    expect(messagesRows.last.body, containsPair('source', 's2'));
  });

  test('one ephemeral domain card is injected into S2 and never stored', () async {
    final source = await send('可以聊聊火锅吗？');
    await compose(liveness()).onAccepted(source);
    expect(calls, 1);
    final system = receivedTurns.first.content;
    expect(system, startsWith('Trusted system.'));
    expect(system, contains('参考领域卡组'));
    expect(system, contains('川菜'));
    expect(system, contains('术语'));
    // The persona P1 stance is injected only as reference context.
    expect(system, contains('偏爱清淡口味'));
    expect(receivedTurns.last.content, '可以聊聊火锅吗？');
    final messagesRows = await rows();
    expect(messagesRows.last.body, containsPair('text', 'Synthetic answer'));
    expect(messagesRows.last.body.toString(), isNot(contains('参考领域卡组')));
    expect(messagesRows.last.body.toString(), isNot(contains('术语')));
  });

  test('no card is injected for text without a known domain', () async {
    final source = await send('为什么这样？');
    await compose(liveness()).onAccepted(source);
    expect(receivedTurns.first.content, startsWith('Trusted system.'));
    expect(receivedTurns.first.content, isNot(contains('参考领域卡组')));
  });

  test(
    'oversized optional context is trimmed whole in one dispatch, no retry',
    () async {
      // PR-2C-3: persona preferences (P2) are packed before the ephemeral
      // domain card (last P2 candidate). When they fill the 4096-byte budget
      // the card is dropped whole and the reply still completes on the FIRST
      // dispatch — the old invalidArgument retry ladder is gone.
      final persona = SqlitePersonaService.forOwner(
        ownerId: 'owner',
        actorAccountId: 'owner',
        database: db,
        cipher: cipher,
        clock: clock,
      );
      final current = (await persona.current(AiId.parse('profile'))).value;
      expect(
        (await persona.edit(
          AiId.parse('profile'),
          PersonaDiff(p1: <String, String>{
            for (var i = 0; i < 8; i++)
              '偏好$i': '很长的偏好内容' * 40,
          }),
          expectedVersion: current.version,
          reason: 'synthetic oversized preferences',
        )).isOk,
        isTrue,
      );
      final source = await send('可以聊聊火锅吗？');
      await compose(liveness()).onAccepted(source);
      expect(calls, 1);
      expect(dispatchedSystems, hasLength(1));
      expect(dispatchedSystems.first, isNot(contains('参考领域卡组')));
      // P0 stays complete and earlier P2 preferences survive whole.
      expect(dispatchedSystems.first, contains('Nora'));
      expect(dispatchedSystems.first, contains('偏好0'));
      final messagesRows = await rows();
      expect(messagesRows.last.body, containsPair('text', 'Synthetic answer'));
      final attempt = await attemptOf(source);
      expect(attempt!.status, OwnerReplyAttemptStatus.completed);
    },
  );

  test('curated greeting stays authoritative when a liveness adapter is present',
      () async {
    await compose(liveness()).onAccepted(await send('你好'));
    final messagesRows = await rows();
    expect(messagesRows.last.body, {
      'text': '你好呀',
      'source': 's1',
      'activityRefs': <String>[],
    });
  });
}
