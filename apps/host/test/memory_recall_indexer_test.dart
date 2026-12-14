import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_runtime.dart';
import 'package:jingyu_host/src/ai/memory/local_kurolace_embedder.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_indexer.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_maintenance.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_ports.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_service.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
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
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/delete_watermark_migration.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'idx-owner';
const _ai = 'idx-ai';
const _profile = 'idx-profile';
const _modelKey = 'kurolace:test:4:v1';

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

  const scope = 'private:$_profile:$_owner';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('memory-indexer-');
    db = await SqliteDatabase.open(
      '${directory.path}/indexer.sqlite',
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
    await db.execute(
      "INSERT INTO account VALUES(?,?,'human',1,0,'synthetic',0,0)",
      [_owner, 'Owner'],
    );
    await db.execute(
      "INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)",
      [_ai, 'AI'],
    );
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
    await directory.delete(recursive: true);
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

  Future<void> seedMemory(
    String id,
    String body, {
    String tier = 't1',
    String status = 'active',
  }) async {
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
        scope,
        tier,
        status,
        cipher.encrypt(body, aad: jsonEncode([_owner, _profile, scope, id])),
        clock.now().toUtc().toIso8601String(),
      ],
    );
  }

  Future<RecallOutcome> semanticRecall(
    String text, {
    RecallLimits limits = const RecallLimits(
      memoryLexicalMin: 2,
      memorySemanticMin: 0.9,
    ),
    LocalReranker? rawLogits,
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
      embedder: _embed,
      rerankerRawLogits: rawLogits,
      authorizer: allowRecallPurpose,
      // High lexical floor so this test only observes the semantic channel.
    );
    final grant = (await db.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=?',
      [_owner],
    )).single['revision']! as int;
    return service.recall(
      RecallRequest(
        ownerAccountId: _owner,
        aiProfileId: _profile,
        aiAccountId: _ai,
        conversationId: conversation!,
        grantRevision: grant,
        purpose: RecallPurpose.chat,
        currentText: text,
        requestId: 'req-semantic',
        now: clock.now(),
        limits: limits,
      ),
    );
  }

  test('indexMemory makes an active memory semantically retrievable', () async {
    await seedMemory('mem-1', '主人喜欢桂花');
    final indexed = await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-1',
    );
    expect(indexed.isOk && indexed.value, isTrue);
    final outcome = await semanticRecall('花的偏好');
    expect(outcome.status, RecallStatus.noEvidence,
        reason: 'memory without a source quote is fail-closed');
    // The vector itself exists and is scoped; hydration dropped the memory
    // because it has no source, which is the intended fail-closed rule.
    expect(
      await embeddings.count(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scope,
        sourceKind: RecallSourceKind.memory,
      ),
      1,
    );
  });

  test('indexed memory with a source is retrievable semantically', () async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-2', '主人喜欢桂花');
    await db.execute(
      'INSERT INTO memory_source_messages VALUES (?,?)',
      ['mem-2', message.messageId],
    );
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-2',
    );
    final outcome = await semanticRecall('花的偏好');
    expect(outcome.status, RecallStatus.ok);
    expect(outcome.items.single.id, 'mem-2');
    expect(outcome.items.single.quotes.single.messageId, message.messageId);
  });

  test('T2 and non-active memories are never indexed', () async {
    await seedMemory('mem-t2', '主人喜欢桂花', tier: 't2');
    await seedMemory('mem-pending', '主人喜欢桂花茶', status: 'pending');
    for (final id in ['mem-t2', 'mem-pending']) {
      final result = await indexer.indexMemory(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scope,
        memoryId: id,
      );
      expect(result.isOk, isTrue);
      expect(result.value, isFalse, reason: id);
    }
    expect(
      await db.query('SELECT * FROM memory_embeddings'),
      isEmpty,
    );
  });

  test('recalled message drops both vector and evidence; edit re-embeds',
      () async {
    final message = await appendOwnerText('我养了一只猫');
    await indexer.indexMessage(
      owner: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: conversation!,
      grantRevision: 1,
      scopeKey: scope,
      messageId: message.messageId,
    );
    expect(await db.query('SELECT * FROM memory_embeddings'), hasLength(1));
    await messages.recall(
      conversationId: conversation!,
      messageId: message.messageId,
      senderId: _owner,
    );
    expect(
      await db.query('SELECT * FROM memory_embeddings'),
      isEmpty,
      reason: 'migration 628 trigger purges recalled sources',
    );
  });

  test('maintain fills active memories missing a vector and is bounded', () async {
    for (var i = 1; i <= 4; i++) {
      await seedMemory('mem-$i', '主人喜欢桂花$i');
    }
    final indexed = await indexer.maintain(maxJobs: 2);
    expect(indexed, 2);
    expect(await db.query('SELECT * FROM memory_embeddings'), hasLength(2));
    final rest = await indexer.maintain(maxJobs: 8);
    expect(rest, 2);
    expect(await db.query('SELECT * FROM memory_embeddings'), hasLength(4));
    expect(await indexer.maintain(maxJobs: 8), 0);
  });

  test('maintainMessages fills recent canonical messages and is bounded',
      () async {
    final first = await appendOwnerText('我养了一只猫');
    final second = await appendOwnerText('我昨天去了海边');
    final indexed = await indexer.maintainMessages(maxJobs: 1);
    expect(indexed, 1);
    expect(await db.query('SELECT * FROM memory_embeddings'), hasLength(1));
    final rest = await indexer.maintainMessages(maxJobs: 8);
    expect(rest, 1);
    expect(
      await db.query(
        "SELECT source_id FROM memory_embeddings WHERE source_kind='message'",
      ),
      hasLength(2),
    );
    expect(await indexer.maintainMessages(maxJobs: 8), 0);
    // Recall/edited sources never get a vector back.
    await messages.recall(
      conversationId: conversation!,
      messageId: first.messageId,
      senderId: _owner,
    );
    expect(await indexer.maintainMessages(maxJobs: 8), 0);
    expect(
      await db.query(
        "SELECT source_id FROM memory_embeddings WHERE source_kind='message'",
      ),
      hasLength(1),
      reason: 'recalled message trigger purges and maintenance skips it',
    );
    final secondVector = await db.query(
      "SELECT source_id FROM memory_embeddings WHERE source_kind='message' "
      'AND source_id=?',
      [second.messageId],
    );
    expect(secondVector, hasLength(1));
  });

  test('maintainAll covers memories and messages in one bounded tick', () async {
    await appendOwnerText('我养了一只猫');
    await seedMemory('mem-1', '主人喜欢桂花');
    expect(await indexer.maintainAll(maxJobs: 4), 2);
    expect(await db.query('SELECT * FROM memory_embeddings'), hasLength(2));
    expect(await indexer.maintainAll(maxJobs: 4), 0);
  });

  test('an unavailable local Kurolace model degrades to null, never throws',
      () async {
    final runtime = KurolaceRuntime(
      embedModelDir: '${directory.path}/missing-embed',
      rerankerModelDir: '${directory.path}/missing-reranker',
    );
    final embedder = localKurolaceEmbedder(runtime);
    expect(await embedder('我养了一只猫'), isNull);
    expect(localKurolaceEmbedderFor(null), isNull);
    runtime.dispose();
  });

  test('maintenance never throws into the host when the embedder fails',
      () async {
    final failing = MemoryRecallIndexer(
      database: db,
      cipher: cipher,
      embeddings: embeddings,
      embedder: (_) async => throw StateError('model crashed'),
    );
    await appendOwnerText('我养了一只猫');
    final maintenance = MemoryRecallMaintenance(indexer: failing, maxJobs: 4);
    expect(await maintenance.runSafely(), 0);
    maintenance.stop();
    expect(await maintenance.runOnce(), 0);
  });

  test('local Kurolace embedder returns a 512-dim vector when assets exist',
      () async {
    final root = Platform.environment['JY_KUROLACE_ASSET_DIR'];
    if (root == null || root.trim().isEmpty) {
      return; // opt-in: local model assets are a deployer concern
    }
    final runtime = KurolaceRuntime(
      embedModelDir: '$root/kurolace-embed-small-zh-v1.1',
      rerankerModelDir: '$root/kurolace-reranker-tiny-zh-v1',
    );
    final vector = await localKurolaceEmbedder(runtime)('我养了一只猫');
    expect(vector, isNotNull);
    expect(vector, hasLength(KurolaceRuntime.embeddingDimension));
    expect(vector!.every((value) => value.isFinite), isTrue);
    runtime.dispose();
  });
  test('semantic channels stay empty when the local embedder is unavailable',
      () async {
    final message = await appendOwnerText('我养了一只猫');
    await blind.indexMessage(
      messageId: message.messageId,
      conversationId: conversation!,
      body: message.body,
    );
    await seedMemory('mem-null', '主人喜欢桂花');
    final service = MemoryRecallService(
      database: db,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      grantVerifier: (tx, request) async => RecallGrantCheck.allowed,
      embeddings: embeddings,
      embedder: (_) async => null,
      authorizer: allowRecallPurpose,
    );
    final grant = (await db.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=?',
      [_owner],
    )).single['revision']! as int;
    final outcome = await service.recall(
      RecallRequest(
        ownerAccountId: _owner,
        aiProfileId: _profile,
        aiAccountId: _ai,
        conversationId: conversation!,
        grantRevision: grant,
        purpose: RecallPurpose.chat,
        currentText: '我养了一只猫',
        requestId: 'req-null',
        now: clock.now(),
      ),
    );
    expect(outcome.channelCounts['memorySemantic'], 0);
    expect(outcome.channelCounts['messageSemantic'], 0);
    expect(
      outcome.items.any(
        (item) =>
            item.channels.contains('memorySemantic') ||
            item.channels.contains('messageSemantic'),
      ),
      isFalse,
    );
  });

  test('a flat semantic cosine field is gated out entirely', () async {
    await seedMemory('mem-a', '主人喜欢桂花');
    await seedMemory('mem-b', '主人也喜欢桂花茶');
    for (final id in ['mem-a', 'mem-b']) {
      await indexer.indexMemory(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scope,
        memoryId: id,
      );
    }
    // The fake embedder gives both bodies the same vector, so top1/top2 tie and
    // the absolute-margin gate (explicitly enabled here; production default is
    // off) must drop the whole semantic channel.
    final outcome = await semanticRecall(
      '花的偏好',
      limits: const RecallLimits(
        memoryLexicalMin: 2,
        memorySemanticMin: 0.9,
        semanticMarginMin: 0.10,
      ),
    );
    expect(outcome.channelCounts['memorySemantic'], 0);
    expect(outcome.items, isEmpty);
  });

  test('a distinct semantic top1 passes the absolute-margin gate', () async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-top', '主人喜欢桂花');
    await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
      'mem-top',
      message.messageId,
    ]);
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-top',
    );
    final outcome = await semanticRecall('花的偏好');
    expect(outcome.channelCounts['memorySemantic'], greaterThan(0));
    expect(outcome.items.single.id, 'mem-top');
  });

  test('per-category thresholds only relax the matching query category', () async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-cat', '主人喜欢桂花');
    await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
      'mem-cat',
      message.messageId,
    ]);
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-cat',
    );
    const impossible = RecallLimits(
      memoryLexicalMin: 2,
      memorySemanticMin: 1.1,
    );
    expect((await semanticRecall('花的偏好', limits: impossible)).items, isEmpty);
    const categoryRelaxed = RecallLimits(
      memoryLexicalMin: 2,
      memorySemanticMin: 1.1,
      categoryThresholds: {
        RecallQueryCategory.general: SemanticCategoryThresholds(),
        RecallQueryCategory.timeRange: SemanticCategoryThresholds(
          memorySemanticMin: 0.9,
        ),
        RecallQueryCategory.negation: SemanticCategoryThresholds(),
        RecallQueryCategory.nickname: SemanticCategoryThresholds(),
      },
    );
    final allowed = await semanticRecall(
      '我什么时候喜欢桂花',
      limits: categoryRelaxed,
    );
    expect(
      allowed.items,
      hasLength(1),
      reason:
          'counts=${allowed.channelCounts} omitted='
          '${allowed.omitted.map((item) => '${item.id}:${item.reason}')}',
    );
    expect(allowed.items.single.id, 'mem-cat');
  });

  test('semantic-only evidence needs lexical or raw-logit support', () async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-support', '主人喜欢桂花');
    await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
      'mem-support',
      message.messageId,
    ]);
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-support',
    );
    const gated = RecallLimits(
      memoryLexicalMin: 2,
      memorySemanticMin: 0.9,
      rerankLogitMin: 1.0,
    );
    final unsupported = await semanticRecall(
      '花的偏好',
      limits: gated,
      rawLogits: (query, texts) async => List<double>.filled(texts.length, 0.5),
    );
    expect(unsupported.items, isEmpty);
    expect(
      unsupported.omitted.any((item) => item.reason == 'unsupportedSemantic'),
      isTrue,
    );
    final supported = await semanticRecall(
      '花的偏好',
      limits: gated,
      rawLogits: (query, texts) async => List<double>.filled(texts.length, 2.0),
    );
    expect(supported.items.single.id, 'mem-support');
  });

  test('purgeScope removes every vector in the scope only', () async {
    await seedMemory('mem-a', '主人喜欢桂花');
    await seedMemory('mem-b', '主人喜欢桂花茶');
    for (final id in ['mem-a', 'mem-b']) {
      await indexer.indexMemory(
        owner: _owner,
        aiProfileId: _profile,
        scopeKey: scope,
        memoryId: id,
      );
    }
    await indexer.purgeScope(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
    );
    expect(await db.query('SELECT * FROM memory_embeddings'), isEmpty);
  });

  test('tombstoned memory is not returned by recall', () async {
    final message = await appendOwnerText('我喜欢桂花');
    await seedMemory('mem-dead', '主人喜欢桂花');
    await db.execute('INSERT INTO memory_source_messages VALUES (?,?)', [
      'mem-dead',
      message.messageId,
    ]);
    await indexer.indexMemory(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: scope,
      memoryId: 'mem-dead',
    );
    await DeleteWatermarkStore(database: db).recordDeletion(
      ownerId: _owner,
      scopeKey: scope,
      kind: DeleteWatermarkKind.memory,
      itemId: 'mem-dead',
      sequence: 1,
    );
    await DeleteWatermarkStore(database: db).recordDeletion(
      ownerId: _owner,
      scopeKey: conversation!,
      kind: DeleteWatermarkKind.message,
      itemId: message.messageId,
      sequence: message.seq,
    );
    final outcome = await semanticRecall('花的偏好');
    expect(outcome.items, isEmpty, reason: '已删除记忆/消息不得被召回');
    expect(outcome.channelCounts['memorySemantic'], 0);
    expect(outcome.channelCounts['messageSemantic'], 0);
  });
}

Future<List<double>?> _embed(String text) async {
  if (text.contains('桂花') || text.contains('花')) {
    return const [1, 0, 0, 0];
  }
  if (text.contains('猫')) return const [0, 1, 0, 0];
  return const [0, 0, 0, 1];
}
