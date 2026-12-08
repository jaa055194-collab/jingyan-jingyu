import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/brain/meme_library.dart';
import 'package:jingyu_host/src/brain/meme_store.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/brain/owner_reply_liveness.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// FR-47 persisted personal memes must be visible to the real owner-reply S1
/// path, including inside the claim transaction. This is deliberately an
/// integration test, not a second in-memory matcher test.
void main() {
  late Directory temp;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late OwnerReplyLiveness liveness;
  late String direct;
  final clock = FakeClock(DateTime.utc(2026, 12, 8, 6));
  final pinned = ResolvedBinding(
    ownerId: 'owner',
    aiProfileId: AiId.parse('profile'),
    aiAccountId: AccountId.parse('ai'),
    capability: ProviderCapability.chat,
    providerId: 'provider',
    model: 'model',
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

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('meme-reply-host-');
    db = await SqliteDatabase.open(
      '${temp.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    await db.execute(
      "INSERT INTO account VALUES(?,?,'human',0,0,'fixture',0,0)",
      ['owner', 'owner'],
    );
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
    liveness = OwnerReplyLiveness(
      database: db,
      cipher: cipher,
      clock: clock,
      sleep: (_) async {},
    );
    final store = MemeLibraryStore(database: db, clock: clock);
    final created = await store.create(
      ownerAccountId: 'owner',
      ai: AiId.parse('profile'),
      layer: MemeLayer.personal,
      reply: '内部暗号回复',
      keywords: const <String>['内部暗号'],
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    liveness.attachMemeStore(store);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await temp.delete(recursive: true);
  });

  test(
    'owner-reply observer uses a persisted personal meme inside its tx',
    () async {
      final source = await send('内部暗号');
      final observer = OwnerAiDirectReplyObserver(
        database: db,
        cipher: cipher,
        messages: messages,
        system: 'Trusted system.',
        maxTokens: 32,
        admitS1: (_) async => true,
        resolveBinding: (_) async => Ok(pinned),
        liveness: liveness,
      );
      await observer.onAccepted(source);

      final rows = (await messages.since(
        conversationId: direct,
        afterSeq: 0,
      )).value.messages;
      expect(rows, hasLength(2));
      expect(rows.last.senderId, 'ai');
      expect(rows.last.body, {
        'text': '内部暗号回复',
        'source': 's1',
        'activityRefs': <String>[],
      });
    },
  );
}
