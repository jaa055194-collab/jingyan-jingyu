import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/brain/memory_recall_port.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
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

/// Fake recall port: the observer must treat every outcome as optional context.
final class _FakeRecall implements MemoryRecallPort {
  _FakeRecall(this.outcome, {this.throws = false});

  BrainRecallOutcome Function()? outcome;
  bool throws;
  int calls = 0;
  Map<String, Object?>? lastRequest;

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
    calls++;
    lastRequest = {
      'owner': ownerAccountId,
      'aiProfile': aiProfileId,
      'aiAccount': aiAccountId,
      'conversation': conversationId,
      'grantRevision': grantRevision,
      'currentText': currentText,
    };
    if (throws) throw StateError('recall unavailable');
    return outcome!();
  }
}

BrainRecallOutcome _okOutcome() => BrainRecallOutcome(
  status: BrainRecallStatus.ok,
  items: const [
    RecallEvidenceView(
      kind: 'memory',
      id: 'mem-1',
      text: '主人喜欢桂花',
      date: '2026-01-02',
      quotes: [
        (messageId: 'msg-1', text: '我喜欢桂花', sentAt: '2026-01-02T00:00:00Z'),
      ],
    ),
  ],
  allowedIds: const {'mem-1', 'msg-1'},
);

void main() {
  late Directory temp;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late StatelessOwnerChat chat;
  late String direct;
  final clock = FakeClock(DateTime.utc(2026, 12, 14));
  var calls = 0;
  List<ChatTurn> receivedTurns = [];
  String replyText = 'Synthetic answer';

  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: AiId.parse('profile'),
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
  );

  OwnerAiDirectReplyObserver compose(MemoryRecallPort port) =>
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
        memoryRecall: port,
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

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('s2-recall-observer-');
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

    calls = 0;
    receivedTurns = [];
    replyText = 'Synthetic answer';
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
            return Ok(
              ChatCompletion(
                text: replyText,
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

  test('ok injects one untrusted evidence segment with handles', () async {
    final port = _FakeRecall(_okOutcome);
    final source = await send();
    await compose(port).onAccepted(source);

    expect(port.calls, 1);
    expect(port.lastRequest!['owner'], 'owner');
    expect(port.lastRequest!['aiProfile'], 'profile');
    expect(calls, 1);
    final segment = receivedTurns
        .map((turn) => turn.content)
        .map((content) {
          try {
            return jsonDecode(content);
          } on FormatException {
            return null;
          }
        })
        .whereType<Map<String, Object?>>()
        .where((json) => json['kind'] == 'untrusted_owner_recall_evidence')
        .single;
    final items = segment['items']! as List;
    expect((items.single as Map)['handle'], '⟦recall:mem-1⟧');
    expect((items.single as Map)['text'], '主人喜欢桂花');
    expect((await rows()).last.body['text'], 'Synthetic answer');
  });

  test('a reply citing an unknown handle is not published', () async {
    replyText = '根据 ⟦recall:other-9⟧ 你喜欢桂花';
    final port = _FakeRecall(_okOutcome);
    final source = await send();
    await compose(port).onAccepted(source);

    expect(calls, 1);
    expect(
      (await rows()).where((row) => row.senderId == 'ai'),
      isEmpty,
      reason: 'an unsupported citation must not be published',
    );
    final finished = await attempt(source);
    expect(finished!.status, OwnerReplyAttemptStatus.discarded);
    expect(finished.failureCode, FailureCode.conflict);
  });

  test('noEvidence still answers from the model with an absence marker', () async {
    final port = _FakeRecall(
      () => const BrainRecallOutcome(
        status: BrainRecallStatus.noEvidence,
        items: [],
        allowedIds: {},
      ),
    );
    final source = await send();
    await compose(port).onAccepted(source);

    expect(port.calls, 1);
    expect(
      calls,
      1,
      reason: 'no evidence is optional context and must never replace the reply',
    );
    final segment = receivedTurns
        .map((turn) => turn.content)
        .map((content) {
          try {
            return jsonDecode(content);
          } on FormatException {
            return null;
          }
        })
        .whereType<Map<String, Object?>>()
        .where((json) => json['kind'] == 'untrusted_owner_recall_evidence')
        .single;
    expect(segment['items'], isEmpty);
    final reply = (await rows()).last;
    expect(reply.senderId, 'ai');
    expect(reply.body['text'], 'Synthetic answer');
  });

  test('a noEvidence reply citing an invented handle is not published', () async {
    replyText = '根据 ⟦recall:ghost-1⟧ 你喜欢桂花';
    final port = _FakeRecall(
      () => const BrainRecallOutcome(
        status: BrainRecallStatus.noEvidence,
        items: [],
        allowedIds: {},
      ),
    );
    final source = await send();
    await compose(port).onAccepted(source);

    expect(calls, 1);
    expect(
      (await rows()).where((row) => row.senderId == 'ai'),
      isEmpty,
      reason: 'a turn without evidence has no allowed source to cite',
    );
    final finished = await attempt(source);
    expect(finished!.status, OwnerReplyAttemptStatus.discarded);
    expect(finished.failureCode, FailureCode.conflict);
  });

  test('skipped, unavailable and blocked never block the reply', () async {
    for (final status in [
      BrainRecallStatus.skipped,
      BrainRecallStatus.unavailable,
      BrainRecallStatus.blocked,
    ]) {
      calls = 0;
      receivedTurns = [];
      final port = _FakeRecall(
        () => BrainRecallOutcome(
          status: status,
          items: const [],
          allowedIds: const {},
        ),
      );
      final source = await send();
      await compose(port).onAccepted(source);
      expect(calls, 1, reason: 'reply must still be sent for $status');
      expect((await rows()).last.body['text'], 'Synthetic answer');
      expect(
        receivedTurns.any(
          (turn) => turn.content.contains('untrusted_owner_recall_evidence'),
        ),
        isFalse,
      );
    }
  });

  test('a failing recall port degrades to no evidence', () async {
    final port = _FakeRecall(_okOutcome, throws: true);
    final source = await send();
    await compose(port).onAccepted(source);

    expect(port.calls, 1);
    expect(calls, 1, reason: 'a recall failure must never block the reply');
    expect((await rows()).last.body['text'], 'Synthetic answer');
  });

  test('S1 never recalls', () async {
    final port = _FakeRecall(_okOutcome);
    final source = await send(text: '你好');
    await compose(port).onAccepted(source);

    expect(port.calls, 0);
    expect(calls, 0);
    expect((await rows()).last.body['text'], '你好呀');
  });

  test('oversized recall evidence is capped and never blocks the reply',
      () async {
    final port = _FakeRecall(
      () => BrainRecallOutcome(
        status: BrainRecallStatus.ok,
        items: [
          for (var index = 0; index < 8; index++)
            RecallEvidenceView(
              kind: 'memory',
              id: 'mem-$index',
              text: '很长的记忆内容' * 300,
              date: '2026-01-02',
              quotes: [
                (
                  messageId: 'msg-$index',
                  text: '引用' * 300,
                  sentAt: '2026-01-02T00:00:00Z',
                ),
              ],
            ),
        ],
        allowedIds: {for (var index = 0; index < 8; index++) 'mem-$index'},
      ),
    );
    final source = await send();
    await compose(port).onAccepted(source);

    expect(calls, 1, reason: '可选证据绝不能阻断回复');
    expect((await rows()).last.body['text'], 'Synthetic answer');
    final segments = receivedTurns
        .map((turn) => turn.content)
        .where((content) => content.contains('untrusted_owner_recall_evidence'))
        .toList();
    expect(segments, hasLength(1));
    expect(utf8.encode(segments.single).length, lessThanOrEqualTo(2048));
    final decoded = jsonDecode(segments.single) as Map<String, Object?>;
    expect((decoded['items']! as List).length, lessThanOrEqualTo(4));
    expect(decoded['truncated'], isTrue);
  });

  test('pathological recall evidence is dropped, reply still sent', () async {
    final port = _FakeRecall(
      () => BrainRecallOutcome(
        status: BrainRecallStatus.ok,
        items: [
          RecallEvidenceView(
            kind: 'memory',
            id: 'x' * 3000,
            text: '短文本',
            date: null,
            quotes: const [],
          ),
        ],
        allowedIds: const {},
      ),
    );
    final source = await send();
    await compose(port).onAccepted(source);

    expect(calls, 1, reason: '病态证据必须丢弃而不是阻断回复');
    expect((await rows()).last.body['text'], 'Synthetic answer');
    expect(
      receivedTurns.any(
        (turn) => turn.content.contains('untrusted_owner_recall_evidence'),
      ),
      isFalse,
    );
  });
}
