import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/about_me.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/ai/companion/owner_about_me_context.dart';
import 'package:jingyu_host/src/ai/companion/owner_about_me_context_migration.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/composition/owner_about_me_context_adapter.dart';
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
  late AboutMeService aboutMe;
  late OwnerAboutMeContext aboutMeContext;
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

  OwnerAiDirectReplyObserver compose() => OwnerAiDirectReplyObserver(
    database: db,
    cipher: cipher,
    messages: messages,
    system: 'Trusted system.',
    maxTokens: 32,
    admitS1: (_) async => true,
    resolveBinding: (_) async => Ok(pinned),
    chat: chat,
    attempts: const OwnerReplyAttempts(),
    aboutMeContext: aboutMeContextPortFor(aboutMeContext),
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
      await tx.execute('INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)', [
        source.messageId,
        grant!.ownerAccountId,
        grant.aiProfileId,
        grant.aiAccountId,
        grant.conversationId,
        grant.revision,
      ]);
      return source;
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
    final current = await aboutMeContext.settings(
      owner: 'owner',
      aiId: 'profile',
    );
    final written = await aboutMeContext.settings(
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
    temp = await Directory.systemTemp.createTemp('about-me-observer-');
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
        companionMigration,
        ownerAboutMeContextMigration,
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
    aboutMe = AboutMeService(database: db, cipher: cipher, clock: clock);
    aboutMeContext = OwnerAboutMeContext(
      database: db,
      clock: clock,
      aboutMe: aboutMe,
    );
    final saved = await aboutMe.save(
      ownerAccountId: 'owner',
      aiAccountId: 'ai',
      changes: const {'addressTerm': '阿鲸', 'likes': '桂花'},
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);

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

  test('default-on injects the saved about-me as an untrusted user segment', () async {
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    final segment = receivedTurns
        .map((turn) => turn.content)
        .whereType<String>()
        .map((content) {
          try {
            return jsonDecode(content);
          } on FormatException {
            return null;
          }
        })
        .whereType<Map<String, Object?>>()
        .where((json) => json['kind'] == 'untrusted_owner_about_me')
        .single;
    expect(segment['summary'], contains('称呼：阿鲸'));
    expect(
      receivedTurns
          .firstWhere(
            (turn) => turn.content.contains('untrusted_owner_about_me'),
          )
          .role,
      'user',
    );
    expect((await rows()).last.body['text'], 'Synthetic answer');
    expect((await attempt(source))!.status, OwnerReplyAttemptStatus.completed);
  });

  test('switch off injects nothing', () async {
    await setEnabled(false);
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect(
      receivedTurns.any(
        (turn) => turn.content.contains('untrusted_owner_about_me'),
      ),
      isFalse,
    );
    expect((await rows()).last.body['text'], 'Synthetic answer');
  });

  test('switch turned off before publish discards the reply', () async {
    duringModelCall = () => setEnabled(false);
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect(
      receivedTurns.any(
        (turn) => turn.content.contains('untrusted_owner_about_me'),
      ),
      isTrue,
    );
    expect((await rows()).length, 1, reason: 'only the owner message exists');
    final finished = await attempt(source);
    expect(finished!.status, OwnerReplyAttemptStatus.discarded);
    expect(finished.failureCode, FailureCode.conflict);
  });

  test('recipient change before publish discards the reply', () async {
    duringModelCall = () async {
      await db.execute(
        "UPDATE providers SET base_url='https://other.invalid' WHERE owner_id='owner' AND id='provider'",
      );
    };
    final source = await send();
    await compose().onAccepted(source);
    expect(calls, 1);
    expect((await rows()).length, 1);
    expect((await attempt(source))!.status, OwnerReplyAttemptStatus.discarded);
  });
}
