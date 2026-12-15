import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/message_append_port.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// P2-14：跨模块投递来源只依赖共享内核的 [MessageTxAppender]，由装配层注入
/// SQLite 实现。这里用真实 SQLite 存储复用同一组契约：提交可见、幂等重复、
/// 回滚零残留、重启恢复；并验证与普通 `MessageStore.append` 共享幂等。
void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore store;
  late MessageTxAppender port;
  final sentAt = DateTime.utc(2026, 12, 15, 3);

  Future<SqliteDatabase> openDatabase() => SqliteDatabase.open(
    path,
    migrations: [...allMigrations, ...messagesMigrations],
  );

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-message-port-');
    path = '${dir.path}/host.sqlite';
    database = await openDatabase();
    cipher = AesGcmColumnCipher(List<int>.filled(32, 41));
    var id = 0;
    store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: FakeClock(sentAt),
      newId: () => 'port-message-${++id}',
    );
    port = store;
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await dir.delete(recursive: true);
  });

  test(
    'a committed append is visible to MessageStore and shares idempotency with it',
    () async {
      final first = await database.transaction(
        (tx) => port.appendInTransaction(
          tx,
          conversationId: 'c',
          senderId: 'ai',
          clientMsgId: 'greeting:2026-12-15',
          kind: MessageKind.text,
          body: const {'text': 'hello', 'source': 'owner_rule_greeting'},
        ),
      );
      expect(first.isOk, isTrue);
      expect(first.value.duplicate, isFalse);
      expect(first.value.message.seq, 1);
      expect(await store.headSeq('c'), 1);
      final page = await store.since(conversationId: 'c', afterSeq: 0);
      expect(page.value.messages.single.messageId, first.value.message.messageId);

      // A retry through the ordinary store path (e.g. HTTP resend) is the same row.
      final duplicate = await store.append(
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'greeting:2026-12-15',
        kind: MessageKind.text,
        body: const {'text': 'ignored retry'},
      );
      expect(duplicate.value.duplicate, isTrue);
      expect(duplicate.value.message.messageId, first.value.message.messageId);
      expect(await store.headSeq('c'), 1);
      expect((await database.query('SELECT * FROM messages')).length, 1);
    },
  );

  test(
    'caller rollback leaves no message, no head and no sequence gap for the retry',
    () async {
      await expectLater(
        database.transaction<void>((tx) async {
          final appended = await port.appendInTransaction(
            tx,
            conversationId: 'c',
            senderId: 'ai',
            clientMsgId: 'rolled-back',
            kind: MessageKind.text,
            body: const {'text': 'must not persist'},
          );
          expect(appended.isOk, isTrue);
          // A later gate in the same caller transaction rejects the delivery.
          throw StateError('caller rejects the delivery');
        }),
        throwsStateError,
      );
      expect(await database.query('SELECT * FROM messages'), isEmpty);
      expect(await database.query('SELECT * FROM message_heads'), isEmpty);
      expect(await store.headSeq('c'), 0);

      final retry = await database.transaction(
        (tx) => port.appendInTransaction(
          tx,
          conversationId: 'c',
          senderId: 'ai',
          clientMsgId: 'rolled-back',
          kind: MessageKind.text,
          body: const {'text': 'retry'},
        ),
      );
      expect(retry.value.duplicate, isFalse);
      expect(retry.value.message.seq, 1);
      expect((await database.query('SELECT * FROM messages')).length, 1);
    },
  );

  test('duplicate submissions across transactions and senders stay bounded to one row', () async {
    final first = await database.transaction(
      (tx) => port.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'same',
        kind: MessageKind.text,
        body: const {'text': 'first'},
      ),
    );
    final second = await database.transaction(
      (tx) => port.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'same',
        kind: MessageKind.text,
        body: const {'text': 'second'},
      ),
    );
    expect(second.value.duplicate, isTrue);
    expect(second.value.message.messageId, first.value.message.messageId);
    expect(second.value.message.body, {'text': 'first'});

    // Idempotency is sender-scoped: another sender's identical client id is new.
    final otherSender = await database.transaction(
      (tx) => port.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'other-ai',
        clientMsgId: 'same',
        kind: MessageKind.text,
        body: const {'text': 'other sender'},
      ),
    );
    expect(otherSender.value.duplicate, isFalse);
    expect(otherSender.value.message.seq, 2);
    expect((await database.query('SELECT * FROM messages')).length, 2);
  });

  test('restart recovery: duplicate replay returns the stored message and seq continues', () async {
    final first = await database.transaction(
      (tx) => port.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'persisted',
        kind: MessageKind.text,
        body: const {'text': 'survives restart'},
      ),
    );
    await database.close();
    database = await openDatabase();
    var id = 100;
    final restarted = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: FakeClock(sentAt.add(const Duration(minutes: 1))),
      newId: () => 'port-message-${++id}',
    );
    final restartedPort = restarted as MessageTxAppender;

    final replay = await database.transaction(
      (tx) => restartedPort.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'persisted',
        kind: MessageKind.text,
        body: const {'text': 'replayed after restart'},
      ),
    );
    expect(replay.value.duplicate, isTrue);
    expect(replay.value.message.messageId, first.value.message.messageId);
    expect(replay.value.message.body, {'text': 'survives restart'});

    final next = await database.transaction(
      (tx) => restartedPort.appendInTransaction(
        tx,
        conversationId: 'c',
        senderId: 'ai',
        clientMsgId: 'after-restart',
        kind: MessageKind.text,
        body: const {'text': 'next'},
      ),
    );
    expect(next.value.duplicate, isFalse);
    expect(next.value.message.seq, 2);
    expect((await database.query('SELECT * FROM messages')).length, 2);
  });
}
