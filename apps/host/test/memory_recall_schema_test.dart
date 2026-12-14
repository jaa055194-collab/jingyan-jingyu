import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'recall-owner';
const _ai = 'recall-ai';
const _profile = 'recall-profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ownerAiDirectSourceMigration,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  ownerAiDirectMigration,
  ...modelsMigrations,
  aiIdentityMigration,
  bindingMigration,
  ...memoryMigrations,
  ...memoryRecallMigrations,
];

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late MemoryEmbeddingStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('memory-recall-schema-');
    database = await SqliteDatabase.open(
      '${directory.path}/recall.sqlite',
      migrations: _migrations,
    );
    cipher = AesGcmColumnCipher(List.filled(32, 9));
    store = MemoryEmbeddingStore(
      database: database,
      cipher: cipher,
      modelKey: 'kurolace:test:4:v1',
    );
    await database.execute(
      "INSERT INTO account VALUES(?,?,'human',?,0,'synthetic',0,0)",
      [_owner, _owner, 0],
    );
    await database.execute(
      "INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)",
      [_ai, 'Recall AI'],
    );
    await database.execute('INSERT INTO ai_profile VALUES(?,?)', [
      _profile,
      _ai,
    ]);
    await database.execute('INSERT INTO ai_operator VALUES(?,?)', [
      _ai,
      _owner,
    ]);
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('migration 628/629 exist and are registrable', () async {
    expect(
      memoryRecallMigrations.map((migration) => migration.version),
      [628, 629],
    );
    expect(await database.schemaVersion(), greaterThanOrEqualTo(629));
    final tables = await database.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
      "('memory_embeddings','memory_recall_log') ORDER BY name",
    );
    expect(tables.map((row) => row['name']), [
      'memory_embeddings',
      'memory_recall_log',
    ]);
  });

  test('recall log schema has no body/query column', () async {
    final columns = await database.query(
      'PRAGMA table_info(memory_recall_log)',
    );
    final names = columns.map((row) => row['name']! as String).toSet();
    for (final forbidden in [
      'body',
      'text',
      'query',
      'query_text',
      'content',
      'message_body',
      'memory_body',
    ]) {
      expect(names, isNot(contains(forbidden)), reason: forbidden);
    }
    for (final required in [
      'owner_id',
      'ai_profile_id',
      'conversation_id',
      'scope_key',
      'purpose',
      'status',
      'usage',
      'last_used_at',
      'latency_bucket',
    ]) {
      expect(names, contains(required), reason: required);
    }
  });

  const scope = 'private:$_profile:$_owner';

  test('vectors round-trip as encrypted float32 BLOB, never JSON', () async {
    final vector = <double>[0.25, -0.5, 0.75, 1.0];
    final written = await store.upsert(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.memory,
      sourceId: 'mem-1',
      vector: vector,
      sourceRevision: 'active:t1',
      contentHash: 'hash-1',
    );
    expect(written.isOk, isTrue, reason: written.failureOrNull?.message);

    final rows = await database.query(
      'SELECT vector, dimensions FROM memory_embeddings',
    );
    expect(rows, hasLength(1));
    expect(rows.single['dimensions'], 4);
    final raw = rows.single['vector']! as List<int>;
    final asText = latin1.decode(raw, allowInvalid: true);
    expect(asText.startsWith('v1:'), isTrue, reason: 'sealed envelope on disk');
    expect(asText, isNot(contains('[')), reason: 'not JSON');
    expect(asText, isNot(contains('0.25')), reason: 'no plaintext floats');

    final loaded = await store.read(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.memory,
      sourceIds: const ['mem-1'],
    );
    expect(loaded.isOk, isTrue);
    expect(loaded.value, hasLength(1));
    expect(loaded.value.single.vector, vector);
    expect(loaded.value.single.dimensions, 4);
  });

  test('model key and scope isolation: other keys/scopes never read', () async {
    Future<void> write(
      String modelKey,
      String scopeKey,
      String sourceId,
    ) async {
      final other = MemoryEmbeddingStore(
        database: database,
        cipher: cipher,
        modelKey: modelKey,
      );
      final result = await other.upsert(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.memory,
        sourceId: sourceId,
        vector: const <double>[1, 0, 0, 0],
        sourceRevision: 'active:t1',
        contentHash: 'hash-$sourceId',
      );
      expect(result.isOk, isTrue);
    }

    await write('kurolace:test:4:v1', scope, 'mem-a');
    await write('kurolace:other:4:v1', scope, 'mem-b');
    await write('kurolace:test:4:v1', 'private:$_profile:someone-else', 'mem-c');

    final loaded = await store.read(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.memory,
      sourceIds: const ['mem-a', 'mem-b', 'mem-c'],
    );
    expect(loaded.isOk, isTrue);
    expect(loaded.value.map((row) => row.sourceId), ['mem-a']);
  });

  test('recalled message trigger purges its vectors', () async {
    await database.execute(
      "INSERT INTO direct_conversations VALUES('conv-1',?,?,0)",
      [_ai, _owner],
    );
    await database.execute(
      'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at, recalled_at) "
      "VALUES('msg-1','conv-1',1,?,'c1','text','sealed',?,NULL)",
      [_owner, '2026-12-14T00:00:00.000Z'],
    );
    final result = await store.upsert(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.message,
      sourceId: 'msg-1',
      vector: const <double>[1, 0, 0, 0],
      sourceRevision: 'none',
      contentHash: 'hash-m1',
    );
    expect(result.isOk, isTrue);

    await database.execute(
      "UPDATE messages SET recalled_at='2026-12-14T00:00:01.000Z' WHERE message_id='msg-1'",
    );
    final rows = await database.query('SELECT * FROM memory_embeddings');
    expect(rows, isEmpty);
  });

  test('memory T2/status change and delete trigger purge vectors', () async {
    Future<void> seedMemory(String id) async {
      await database.execute(
        '''INSERT INTO encrypted_memory
           (id, owning_operator_id, ai_profile_id, source_account_id,
            scope_key, tier, status, evidence, encrypted_body, created_at)
           VALUES (?, ?, ?, ?, ?, 't1', 'active', 'userStated', 'sealed',
                   '2026-12-14T00:00:00.000Z')''',
        [id, _owner, _profile, _owner, scope],
      );
      final written = await store.upsert(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scope,
        sourceKind: RecallSourceKind.memory,
        sourceId: id,
        vector: const <double>[0, 1, 0, 0],
        sourceRevision: 'active:t1',
        contentHash: 'hash-$id',
      );
      expect(written.isOk, isTrue);
    }

    await seedMemory('mem-t2');
    await database.execute(
      "UPDATE encrypted_memory SET tier='t2' WHERE id='mem-t2'",
    );
    expect(
      await database.query('SELECT * FROM memory_embeddings WHERE source_id=?', [
        'mem-t2',
      ]),
      isEmpty,
    );

    await seedMemory('mem-deleted');
    await database.execute(
      "UPDATE encrypted_memory SET status='deleted' WHERE id='mem-deleted'",
    );
    expect(
      await database.query('SELECT * FROM memory_embeddings WHERE source_id=?', [
        'mem-deleted',
      ]),
      isEmpty,
    );

    await seedMemory('mem-hard-delete');
    await database.execute("DELETE FROM encrypted_memory WHERE id='mem-hard-delete'");
    expect(await database.query('SELECT * FROM memory_embeddings'), isEmpty);
  });

  test('edited message purges its vectors', () async {
    await database.execute(
      "INSERT INTO direct_conversations VALUES('conv-2',?,?,0)",
      [_ai, _owner],
    );
    await database.execute(
      'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at, recalled_at) "
      "VALUES('msg-2','conv-2',1,?,'c2','text','sealed',"
      "'2026-12-14T00:00:00.000Z',NULL)",
      [_owner],
    );
    final written = await store.upsert(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.message,
      sourceId: 'msg-2',
      vector: const <double>[0, 0, 1, 0],
      sourceRevision: 'none',
      contentHash: 'hash-m2',
    );
    expect(written.isOk, isTrue);
    await database.execute(
      '''INSERT INTO message_edits(edit_id,message_id,conversation_id,editor_id,body,edited_at)
         VALUES('e1','msg-2','conv-2',?,'sealed','2026-12-14T00:00:02.000Z')''',
      [_owner],
    );
    expect(await database.query('SELECT * FROM memory_embeddings'), isEmpty);
  });

  test('corrupt or wrong-dimension vectors fail closed on read', () async {
    await store.upsert(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.memory,
      sourceId: 'mem-x',
      vector: const <double>[1, 0, 0, 0],
      sourceRevision: 'active:t1',
      contentHash: 'hash-x',
    );
    await database.execute(
      "UPDATE memory_embeddings SET vector=? WHERE source_id='mem-x'",
      [utf8.encode('v1:corrupted')],
    );
    final loaded = await store.read(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      sourceKind: RecallSourceKind.memory,
      sourceIds: const ['mem-x'],
    );
    expect(loaded.isOk, isTrue);
    expect(loaded.value, isEmpty, reason: 'corrupt rows are skipped, not thrown');
  });
}
