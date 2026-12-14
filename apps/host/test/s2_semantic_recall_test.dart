import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_assets.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_runtime.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_indexer.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_ports.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_service.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/brain/memory_recall_port.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/composition/memory_recall_adapter.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/delete_watermark_migration.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 's2-owner';
const _other = 's2-other';
const _ai = 's2-ai';
const _profile = 's2-profile';
const _modelKey = 'kurolace:test:4:v1';
const _scope = 'private:$_profile:$_owner';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectIncoming incoming;
  late MemoryEmbeddingStore embeddings;
  late MemoryRecallIndexer indexer;
  late BlindIndexService blind;
  late FakeClock clock;
  String? conversation;
  var embedderCalls = 0;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('s2-semantic-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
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
        deleteWatermarkMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.filled(32, 13));
    clock = FakeClock(DateTime.utc(2026, 12, 14, 10));
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    incoming = OwnerAiDirectIncoming(database: db, messages: messages);
    embeddings = MemoryEmbeddingStore(
      database: db,
      cipher: cipher,
      modelKey: _modelKey,
      clock: clock,
    );
    blind = BlindIndexService(database: db, cipher: cipher);
    indexer = MemoryRecallIndexer(
      database: db,
      cipher: cipher,
      embeddings: embeddings,
      embedder: _embed,
    );
    embedderCalls = 0;
    for (final (id, kind, admin) in [
      (_owner, 'human', 1),
      (_other, 'human', 0),
      (_ai, 'ai', 0),
    ]) {
      await db.execute(
        'INSERT INTO account VALUES(?,?,?,?,0,?,0,0)',
        [id, id, kind, admin, kind == 'human' ? 'hash' : null],
      );
    }
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    final consent = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(consent.isOk, isTrue, reason: consent.failureOrNull?.message);
    conversation = consent.value['conversationId']! as String;
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  });

  Future<StoredMessage> appendOwnerText(String text) async {
    final result = await incoming.append(
      conversationId: conversation!,
      senderId: _owner,
      clientMsgId: 'c-${text.hashCode}-${clock.now().microsecondsSinceEpoch}',
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value.message;
  }

  Future<void> seedMemory(String id, String body, {String tier = 't1'}) async {
    await db.execute(
      '''INSERT INTO encrypted_memory
         (id, owning_operator_id, ai_profile_id, source_account_id,
          scope_key, tier, status, evidence, encrypted_body, created_at)
         VALUES (?,?,?,?,?,?,?,'userStated',?,?)''',
      [
        id,
        _owner,
        _profile,
        _owner,
        _scope,
        tier,
        'active',
        cipher.encrypt(body, aad: jsonEncode([_owner, _profile, _scope, id])),
        clock.now().toUtc().toIso8601String(),
      ],
    );
  }

  Future<void> seedFlowerMemory({String tier = 't1'}) async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-flower', '主人喜欢桂花', tier: tier);
    await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
      'mem-flower',
      message.messageId,
    ]);
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: _scope,
      memoryId: 'mem-flower',
    );
  }

  Future<BrainRecallOutcome> s2Recall(
    String text, {
    RecallLimits limits = const RecallLimits(
      memoryLexicalMin: 2,
      memorySemanticMin: 0.5,
    ),
    bool authorize = true,
    LocalEmbedder? embedder,
  }) async {
    final service = MemoryRecallService(
      database: db,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      grantVerifier: (tx, request) async {
        final rows = await tx.query(
          'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=?',
          [request.ownerAccountId],
        );
        if (rows.length != 1 || rows.single['revision'] != request.grantRevision) {
          return RecallGrantCheck.stale;
        }
        return RecallGrantCheck.allowed;
      },
      embeddings: embeddings,
      embedder: embedder ??
          (String text) async {
            embedderCalls++;
            return _embed(text);
          },
      authorizer: authorize ? allowRecallPurpose : denyRecallPurpose,
    );
    final grant = (await db.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=?',
      [_owner],
    )).single['revision']! as int;
    return memoryRecallPortFor(service, limits: limits).recall(
      ownerAccountId: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: conversation!,
      grantRevision: grant,
      currentText: text,
      requestId: 'req-s2-semantic',
      now: clock.now(),
      batchMinSeq: 0,
      batchMessageIds: const [],
      excludeMessageIds: const [],
    );
  }

  test('S2 semantic channel returns evidence lexical cannot find', () async {
    await seedFlowerMemory();
    final outcome = await s2Recall('花的偏好');
    expect(outcome.status, BrainRecallStatus.ok);
    expect(outcome.items.single.id, 'mem-flower');
    expect(outcome.allowedIds, contains('mem-flower'));
  });

  test('S2 applies the preset limits injected by the composition root',
      () async {
    await seedFlowerMemory();
    final blocked = await s2Recall(
      '花的偏好',
      limits: const RecallLimits(memoryLexicalMin: 2, memorySemanticMin: 1.1),
    );
    expect(blocked.status, BrainRecallStatus.noEvidence);
    final allowed = await s2Recall(
      '花的偏好',
      limits: const RecallLimits(memoryLexicalMin: 2, memorySemanticMin: 0.5),
    );
    expect(allowed.status, BrainRecallStatus.ok);
  });

  test('a missing local model degrades to lexical, never a provider', () async {
    await seedFlowerMemory();
    final outcome = await s2Recall('花的偏好', embedder: (_) async => null);
    // No semantic evidence without a local model, and no failure: the recall
    // simply has no usable record for this turn.
    expect(outcome.status, BrainRecallStatus.noEvidence);
    expect(outcome.items, isEmpty);
  });

  test('unauthorised S2 recall never calls the embedder', () async {
    await seedFlowerMemory();
    embedderCalls = 0;
    final outcome = await s2Recall('花的偏好', authorize: false);
    // A denied purpose is skipped (no evidence), never a reply blocker.
    expect(outcome.status, BrainRecallStatus.skipped);
    expect(outcome.items, isEmpty);
    expect(embedderCalls, 0, reason: 'denied turns must not embed');
  });

  test('T2 memories stay excluded from S2 semantic recall', () async {
    await seedFlowerMemory(tier: 't2');
    final outcome = await s2Recall('花的偏好');
    // The T2 memory itself is never indexed or returned; its t1 source message
    // may still be recalled through the ordinary message channels.
    expect(
      outcome.items.where((item) => item.kind == 'memory'),
      isEmpty,
      reason: 'T2 memory must not surface as evidence',
    );
    expect(
      await db.query('SELECT * FROM memory_embeddings'),
      isEmpty,
      reason: 'T2 memories are not indexed at all',
    );
  });

  test(
    'opt-in: local Kurolace embed latency stays inside the reference budget',
    () async {
      final root = resolveKurolaceAssetRoot();
      final modelDir = Directory('$root/kurolace-embed-small-zh-v1.1');
      if (!modelDir.existsSync()) {
        markTestSkipped('local Kurolace assets are not present');
        return;
      }
      final runtime = KurolaceRuntime(
        embedModelDir: modelDir.path,
        rerankerModelDir: '$root/kurolace-reranker-tiny-zh-v1',
      );
      final samples = <int>[];
      for (var index = 0; index < 12; index++) {
        final watch = Stopwatch()..start();
        final vector = runtime.embed('主人喜欢桂花');
        watch.stop();
        expect(vector.length, 512);
        samples.add(watch.elapsedMilliseconds);
      }
      samples.sort();
      final p95 = samples[(samples.length * 0.95).floor().clamp(
        0,
        samples.length - 1,
      )];
      expect(p95, lessThan(5000), reason: 'local embed p95=${p95}ms');
    },
    skip: Platform.environment['JY_KUROLACE_ASSET_DIR'] == null,
  );
}

Future<List<double>?> _embed(String text) async {
  if (text.contains('桂花') || text.contains('花')) {
    return const [1, 0, 0, 0];
  }
  if (text.contains('猫')) return const [0, 1, 0, 0];
  return const [0, 0, 0, 1];
}
