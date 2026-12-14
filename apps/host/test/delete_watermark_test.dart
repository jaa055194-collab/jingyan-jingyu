import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_indexer.dart';
import 'package:jingyu_host/src/brain/owner_direct_history.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_import_sink.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'wm-owner';
const _other = 'wm-other';
const _conversation = 'wm-direct';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late DeleteWatermarkStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('delete-watermark-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    store = DeleteWatermarkStore(database: db);
    for (final id in [_owner, _other]) {
      await db.execute(
        'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
        'password_hash,failed_passwords,locked_until) VALUES(?,?,?,0,0,?,0,0)',
        [id, id, 'human', 'hash'],
      );
    }
    await db.execute(
      'INSERT INTO social_conversations(id, owner_account_id, name, '
      'history_visibility, created_at) VALUES(?,?,?,?,?)',
      [_conversation, _owner, 'wm', 'joined', 1],
    );
    for (final (id, seq) in [('m-1', 3), ('m-2', 7), ('m-3', 9)]) {
      await db.execute(
        'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
        'client_msg_id, kind, body, sent_at) VALUES(?,?,?,?,?,?,?,?)',
        [id, _conversation, seq, _owner, 'c-$id', 'text', 'sealed', '2026-12-14'],
      );
    }
  });

  tearDown(() async {
    await db.close();
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  });

  test('migration 636 creates watermark and tombstone tables', () async {
    final tables = await db.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
      "('owner_delete_watermarks','owner_delete_tombstones') ORDER BY name",
    );
    expect(tables.map((row) => row['name']), [
      'owner_delete_tombstones',
      'owner_delete_watermarks',
    ]);
    final columns = await db.query(
      'PRAGMA table_info(owner_delete_watermarks)',
    );
    final names = columns.map((row) => row['name']).toSet();
    expect(names, containsAll(['owner_id', 'scope_key', 'kind', 'sequence']));
  });

  test('watermark is monotonic and never moves backwards', () async {
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'm-3',
      sequence: 9,
    );
    expect(
      await store.watermark(
        ownerId: _owner,
        scopeKey: _conversation,
        kind: DeleteWatermarkKind.message,
      ),
      9,
    );
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'm-1',
      sequence: 3,
    );
    expect(
      await store.watermark(
        ownerId: _owner,
        scopeKey: _conversation,
        kind: DeleteWatermarkKind.message,
      ),
      9,
      reason: 'a lower deletion never lowers the watermark',
    );
    expect(
      () => db.execute(
        'UPDATE owner_delete_watermarks SET sequence=1 WHERE owner_id=?',
        [_owner],
      ),
      throwsA(anything),
      reason: 'the database trigger rejects a backwards UPDATE',
    );
  });

  test('tombstones are recorded per owner and read back exactly', () async {
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'm-3',
      sequence: 9,
    );
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'm-1',
      sequence: 3,
    );
    expect(
      await store.tombstonedIds(
        ownerId: _owner,
        kind: DeleteWatermarkKind.message,
      ),
      {'m-1', 'm-3'},
    );
    expect(
      await store.tombstonedIds(
        ownerId: _other,
        kind: DeleteWatermarkKind.message,
      ),
      isEmpty,
      reason: 'tombstones never leak across owners',
    );
    expect(
      await store.isTombstoned(
        ownerId: _owner,
        kind: DeleteWatermarkKind.message,
        itemId: 'm-2',
      ),
      isFalse,
    );
  });

  test('a failed deletion transaction leaves no watermark behind', () async {
    await expectLater(
      db.transaction((tx) async {
        await store.recordDeletionInTx(
          tx,
          ownerId: _owner,
          scopeKey: _conversation,
          kind: DeleteWatermarkKind.message,
          itemId: 'm-3',
          sequence: 9,
        );
        throw StateError('crash before commit');
      }),
      throwsStateError,
    );
    expect(
      await store.watermark(
        ownerId: _owner,
        scopeKey: _conversation,
        kind: DeleteWatermarkKind.message,
      ),
      0,
    );
    expect(
      await store.tombstonedIds(
        ownerId: _owner,
        kind: DeleteWatermarkKind.message,
      ),
      isEmpty,
    );
  });

  test('replay applies live watermarks to a restored database', () async {
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'm-3',
      sequence: 9,
    );
    final restoredPath = '${directory.path}/restored.sqlite';
    final restored = await SqliteDatabase.open(
      restoredPath,
      migrations: defaultMigrationPlan(),
    );
    addTearDown(restored.close);
    // The old backup still carries the deleted row and its derived copies.
    for (final (id, seq) in [('m-1', 3), ('m-3', 9)]) {
      await restored.execute(
        'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
        'client_msg_id, kind, body, sent_at) VALUES(?,?,?,?,?,?,?,?)',
        [id, _conversation, seq, _owner, 'c-$id', 'text', 'sealed', '2026-12-14'],
      );
    }
    await restored.execute(
      'INSERT INTO message_search_tokens(message_id, conversation_id, token_hmac) '
      'VALUES(?,?,?)',
      ['m-3', _conversation, 'hmac'],
    );
    final report = await replayDeleteWatermarks(
      live: db,
      restored: restored,
    );
    expect(report.tombstones, greaterThan(0));
    final rows = await restored.query(
      'SELECT message_id FROM messages ORDER BY message_id',
    );
    expect(rows.map((row) => row['message_id']), ['m-1']);
    expect(
      await restored.query('SELECT * FROM message_search_tokens'),
      isEmpty,
      reason: 'derived rows of deleted sources are removed before publish',
    );
  });

  test('indexer never resurrects a tombstoned memory', () async {
    final cipher = AesGcmColumnCipher(List.filled(32, 21));
    await db.execute(
      "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
      "password_hash,failed_passwords,locked_until) "
      "VALUES('wm-ai','wm-ai','ai',0,0,NULL,0,0)",
    );
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      'wm-profile',
      'wm-ai',
    ]);
    await db.execute(
      '''INSERT INTO encrypted_memory
         (id, owning_operator_id, ai_profile_id, source_account_id, scope_key,
          tier, status, evidence, encrypted_body, created_at)
         VALUES (?,?,?,?,?,?,?,?,?,?)''',
      [
        'mem-del',
        _owner,
        'wm-profile',
        _owner,
        'chat',
        't1',
        'active',
        'userStated',
        cipher.encrypt(
          '主人喜欢桂花',
          aad: jsonEncode([_owner, 'wm-profile', 'chat', 'mem-del']),
        ),
        '2026-12-14T00:00:00.000Z',
      ],
    );
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: 'chat',
      kind: DeleteWatermarkKind.memory,
      itemId: 'mem-del',
      sequence: 1,
    );
    final indexer = MemoryRecallIndexer(
      database: db,
      cipher: cipher,
      embeddings: MemoryEmbeddingStore(
        database: db,
        cipher: cipher,
        modelKey: 'test:4:v1',
      ),
      embedder: (_) async => [1, 0, 0, 0],
    );
    final result = await indexer.indexMemory(
      owner: _owner,
      aiProfileId: 'wm-profile',
      scopeKey: 'chat',
      memoryId: 'mem-del',
    );
    expect(result.valueOrNull, isFalse);
    expect(
      await db.query('SELECT * FROM memory_embeddings'),
      isEmpty,
      reason: 'a tombstoned source must not be re-indexed',
    );
  });

  test('restore import skips tombstoned messages', () async {
    final cipher = AesGcmColumnCipher(List.filled(32, 21));
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: 'wm-restore',
      kind: DeleteWatermarkKind.message,
      itemId: 'imp-2',
      sequence: 2,
    );
    final sink = SqliteImportSink(database: db, cipher: cipher);
    await sink.begin();
    await sink.putConversation(_owner, 'wm-restore', [
      ExportMessage(
        messageId: 'imp-1',
        seq: 1,
        senderId: _owner,
        kind: 'text',
        body: {'text': 'hi'},
        sentAt: DateTime.utc(2026, 12, 14),
      ),
      ExportMessage(
        messageId: 'imp-2',
        seq: 2,
        senderId: _owner,
        kind: 'text',
        body: {'text': 'bye'},
        sentAt: DateTime.utc(2026, 12, 14),
      ),
    ]);
    await sink.commit();
    final rows = await db.query(
      "SELECT message_id FROM messages WHERE conversation_id='wm-restore' "
      'ORDER BY message_id',
    );
    expect(
      rows.map((row) => row['message_id']),
      ['imp-1'],
      reason: 'an old export must not resurrect a deleted message',
    );
  });

  test('another owner importing an old package cannot resurrect it', () async {
    final cipher = AesGcmColumnCipher(List.filled(32, 21));
    // A（离场账号）把自己发出的消息墓碑在 A 名下。
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: 'wm-cross',
      kind: DeleteWatermarkKind.message,
      itemId: 'cross-a',
      sequence: 1,
    );
    final sink = SqliteImportSink(database: db, cipher: cipher);
    await sink.begin();
    // B 导入同一份旧包：导出保留原 senderId，墓碑必须在跨 owner 时同样生效。
    await sink.putConversation(_other, 'wm-cross', [
      ExportMessage(
        messageId: 'cross-a',
        seq: 1,
        senderId: _owner,
        kind: 'text',
        body: {'text': 'A 的旧消息'},
        sentAt: DateTime.utc(2026, 12, 14),
      ),
      ExportMessage(
        messageId: 'cross-b',
        seq: 2,
        senderId: _other,
        kind: 'text',
        body: {'text': 'B 的消息'},
        sentAt: DateTime.utc(2026, 12, 14),
      ),
    ]);
    await sink.commit();
    final rows = await db.query(
      "SELECT message_id FROM messages WHERE conversation_id='wm-cross' "
      'ORDER BY message_id',
    );
    expect(
      rows.map((row) => row['message_id']),
      ['cross-b'],
      reason: 'A 离场删除的消息不得被 B 导入旧包复活',
    );
  });

  test('history loader never returns a tombstoned message', () async {
    final cipher = AesGcmColumnCipher(List.filled(32, 21));
    await db.execute(
      "INSERT INTO account(id,display_name,kind,is_admin,disabled,"
      "password_hash,failed_passwords,locked_until) "
      "VALUES('wm-ai','wm-ai','ai',0,0,NULL,0,0)",
    );
    for (final (id, sender, seq) in [
      ('h-user', _owner, 1),
      ('h-ai', 'wm-ai', 2),
    ]) {
      await db.execute(
        'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
        "client_msg_id, kind, body, sent_at) "
        "VALUES(?,'$_conversation',?,?,?,'text',?,?)",
        [
          id,
          seq,
          sender,
          'c-$id',
          cipher.encrypt(jsonEncode({'text': id}), aad: 'messages:body:$id'),
          '2026-12-14T00:00:00.000Z',
        ],
      );
    }
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      'wm-profile',
      'wm-ai',
    ]);
    await db.execute(
      'INSERT INTO owner_reply_attempts(owner_account_id, ai_profile_id, '
      'ai_account_id, conversation_id, source_message_id, reply_id, request_id, '
      "grant_revision, status) VALUES(?,?,?,?,?,?,?,1,'completed')",
      [_owner, 'wm-profile', 'wm-ai', _conversation, 'h-user', 'h-ai', 'req-1'],
    );
    final history = OwnerDirectHistory(cipher: cipher);
    await store.recordDeletion(
      ownerId: _owner,
      scopeKey: _conversation,
      kind: DeleteWatermarkKind.message,
      itemId: 'h-user',
      sequence: 1,
    );
    final result = await db.transaction(
      (tx) => history.loadInTx(
        tx,
        ownerAccountId: _owner,
        aiProfileId: 'wm-profile',
        aiAccountId: 'wm-ai',
        conversationId: _conversation,
        beforeSeq: 100,
        excludeMessageIds: const {},
      ),
    );
    expect(result.pairs, isEmpty, reason: '已删除消息不得进入历史上下文');
  });
}
