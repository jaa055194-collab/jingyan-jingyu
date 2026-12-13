import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_log.dart';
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
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'recall-owner';
const _otherOwner = 'recall-other';
const _ai = 'recall-ai';
const _profile = 'recall-profile';
const _otherAi = 'recall-other-ai';
const _otherProfile = 'recall-other-profile';
const _modelKey = 'kurolace:test:4:v1';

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
  late _Fixture f;

  setUp(() async => f = await _Fixture.create());
  tearDown(() async {
    await f.close();
    await f.directory.delete(recursive: true);
  });

  test('no evidence yields noEvidence with an empty result', () async {
    final outcome = await f.recall('我上次说的生日是哪天');
    expect(outcome.status, RecallStatus.noEvidence);
    expect(outcome.items, isEmpty);
    final log = await f.db.query('SELECT * FROM memory_recall_log');
    expect(log, hasLength(1));
    expect(log.single['status'], 'noEvidence');
    expect(log.single['usage'], 'candidate');
    expect(log.single['last_used_at'], isNull);
  });

  test('memory lexical hit returns verified evidence and quotes', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-flower',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
      vector: const [1, 0, 0, 0],
    );
    final outcome = await f.recall('桂花');
    expect(outcome.status, RecallStatus.ok);
    expect(outcome.items, hasLength(1));
    final item = outcome.items.single;
    expect(item.kind, RecallSourceKind.memory);
    expect(item.text, '主人喜欢桂花');
    expect(item.quotes.single.messageId, message.messageId);
    expect(item.quotes.single.text, '我喜欢桂花');
    final log = await f.db.query('SELECT * FROM memory_recall_log');
    final dump = jsonEncode(log);
    expect(dump, isNot(contains('桂花')));
    expect(dump, isNot(contains('主人喜欢')));
  });

  test('recalled or edited source drops the whole memory (fail closed)', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-recalled',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    await f.messages.recall(
      conversationId: message.conversationId,
      messageId: message.messageId,
      senderId: _owner,
    );
    final recalled = await f.recall('桂花');
    expect(recalled.status, RecallStatus.noEvidence);
    expect(recalled.items, isEmpty);

    final edited = await f.appendOwnerText('我养了一只猫');
    await f.seedMemory(
      id: 'mem-edited',
      body: '主人养了一只猫',
      sourceMessageIds: [edited.messageId],
    );
    await f.messages.edit(
      conversationId: edited.conversationId,
      messageId: edited.messageId,
      senderId: _owner,
      body: {'text': '我养了一只狗'},
    );
    final afterEdit = await f.recall('猫');
    expect(afterEdit.items, isEmpty);
  });

  test('source outside the current grant keeps the body but drops quotes',
      () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-out-of-scope',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    // Re-pairing revokes the source stamp's grant revision, so the message is
    // no longer proveable in the current grant.
    await f.db.execute(
      "UPDATE owner_ai_direct_sources SET grant_revision = grant_revision + 5 "
      "WHERE source_message_id = ?",
      [message.messageId],
    );
    final outcome = await f.recall('桂花');
    expect(outcome.items, hasLength(1));
    expect(outcome.items.single.text, '主人喜欢桂花');
    expect(outcome.items.single.quotes, isEmpty);
  });

  test('T2, pending and model-claim memories never surface', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-t2',
      body: '我喜欢桂花',
      sourceMessageIds: [message.messageId],
      tier: 't2',
    );
    await f.seedMemory(
      id: 'mem-pending',
      body: '我喜欢桂花茶',
      sourceMessageIds: [message.messageId],
      status: 'pending',
    );
    await f.seedMemory(
      id: 'mem-claim',
      body: '我喜欢桂花糕',
      sourceMessageIds: [message.messageId],
      evidence: 'modelClaim',
    );
    final outcome = await f.recall('桂花');
    expect(outcome.items, isEmpty);
  });

  test('cross-AI and cross-owner canaries never leak', () async {
    final otherMessage = await f.appendOwnerTextFor(
      owner: _otherOwner,
      profile: _otherProfile,
      ai: _otherAi,
      text: '我喜欢桂花',
    );
    await f.seedMemory(
      id: 'mem-other',
      body: '主人喜欢桂花',
      sourceMessageIds: [otherMessage.messageId],
      owner: _otherOwner,
      profile: _otherProfile,
      vector: const [1, 0, 0, 0],
      modelKey: _modelKey,
    );
    final outcome = await f.recall('桂花');
    expect(outcome.items, isEmpty);
    expect(outcome.status, RecallStatus.noEvidence);
  });

  test('message lexical channel finds stamped owner text only', () async {
    final message = await f.appendOwnerText('我上次说过我喜欢桂花');
    await f.blind.indexMessage(
      messageId: message.messageId,
      conversationId: message.conversationId,
      body: message.body,
    );
    final outcome = await f.recall('桂花');
    expect(outcome.status, RecallStatus.ok);
    final item = outcome.items.single;
    expect(item.kind, RecallSourceKind.message);
    expect(item.id, message.messageId);
    expect(item.quotes.single.messageId, message.messageId);
    expect(item.text, '我上次说过我喜欢桂花');
  });

  test('message semantic channel uses the stored vector', () async {
    final message = await f.appendOwnerText('我养的那只猫叫团子');
    await f.embeddings.upsert(
      owner: _owner,
      aiProfileId: _profile,
      scopeKey: f.scope,
      sourceKind: RecallSourceKind.message,
      sourceId: message.messageId,
      vector: const [0, 1, 0, 0],
      sourceRevision: 'none',
      contentHash: 'h-message',
    );
    // The query embeds to the same direction but shares no lexical token.
    final outcome = await f.recall('宠物名字', embedQueryAs: const [0, 1, 0, 0]);
    expect(outcome.status, RecallStatus.ok);
    expect(outcome.items.single.id, message.messageId);
  });

  test('RRF combines channels and a memory covers its quoted message', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.blind.indexMessage(
      messageId: message.messageId,
      conversationId: message.conversationId,
      body: message.body,
    );
    await f.seedMemory(
      id: 'mem-covered',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
      vector: const [1, 0, 0, 0],
    );
    final outcome = await f.recall('桂花');
    expect(outcome.items.map((item) => item.kind), [RecallSourceKind.memory]);
    expect(
      outcome.omitted.any(
        (item) =>
            item.kind == RecallSourceKind.message && item.reason == 'covered',
      ),
      isTrue,
      reason: 'the message is already quoted by the memory',
    );
  });

  test('authorizer denial skips without reading or logging evidence', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-denied',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    final denied = await f.recall(
      '桂花',
      authorizer: const DenyRecallPurposeAuthorizer().call,
    );
    expect(denied.status, RecallStatus.skipped);
    expect(denied.items, isEmpty);
    expect(denied.skipReason, 'notAuthorized');
  });

  test('opt-out query never queries and never logs', () async {
    final before = (await f.db.query('SELECT COUNT(*) AS n FROM memory_recall_log'))
        .single['n']! as int;
    final outcome = await f.recall('别记这个，也别外传');
    expect(outcome.status, RecallStatus.skipped);
    expect(outcome.skipReason, 'optedOut');
    final after = (await f.db.query('SELECT COUNT(*) AS n FROM memory_recall_log'))
        .single['n']! as int;
    expect(after, before);
  });

  test('stale grant revision blocks recall', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-stale',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    final outcome = await f.recall('桂花', grantRevisionDelta: 1);
    expect(outcome.status, RecallStatus.blockedStale);
    expect(outcome.items, isEmpty);
  });

  test('lexical works when the local embedder is unavailable', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-no-embedder',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    final outcome = await f.recall('桂花', embedderUnavailable: true);
    expect(outcome.status, RecallStatus.ok);
    expect(outcome.items, hasLength(1));
    expect(outcome.channelCounts['memorySemantic'], 0);
  });

  test('calibrated rerank floor can filter everything to noEvidence', () async {
    final message = await f.appendOwnerText('我喜欢桂花');
    await f.seedMemory(
      id: 'mem-rerank',
      body: '主人喜欢桂花',
      sourceMessageIds: [message.messageId],
    );
    final outcome = await f.recall(
      '桂花',
      limits: const RecallLimits(rerankMinBlended: 99),
      reranker: const _FlatReranker(0).call,
    );
    expect(outcome.status, RecallStatus.noEvidence);
    expect(outcome.items, isEmpty);
  });

  test('budget omits whole items instead of truncating', () async {
    for (var i = 1; i <= 6; i++) {
      final message = await f.appendOwnerText('我喜欢桂花$i');
      await f.seedMemory(
        id: 'mem-$i',
        body: '主人喜欢桂花$i',
        sourceMessageIds: [message.messageId],
      );
    }
    final outcome = await f.recall('桂花');
    expect(outcome.items.length, lessThanOrEqualTo(5));
    expect(outcome.omitted, isNotEmpty);
    for (final item in outcome.items) {
      expect(item.text, startsWith('主人喜欢桂花'));
    }
  });

  test('markPublished is the only path to last_used_at', () async {
    final log = MemoryRecallLog(database: f.db, clock: f.clock);
    final outcome = await f.recall('您好');
    final rows = await f.db.query('SELECT id FROM memory_recall_log');
    expect(rows, isEmpty, reason: 'skipped plans do not log');
    final written = await log.write(
      request: f.request('桂花'),
      outcome: outcome,
      embeddingModelKey: _modelKey,
    );
    expect(written, isNotNull);
    expect(
      (await f.db.query(
        'SELECT last_used_at FROM memory_recall_log WHERE id=?',
        [written],
      )).single['last_used_at'],
      isNull,
    );
    expect(await log.markPublished(written!), isTrue);
    expect(
      (await f.db.query(
        'SELECT usage, last_used_at FROM memory_recall_log WHERE id=?',
        [written],
      )).single,
      allOf(
        containsPair('usage', 'published'),
        isNot(containsPair('last_used_at', null)),
      ),
    );
  });

  test(
    'performance: local recall stays under the review p95 target',
    () async {
      for (var i = 1; i <= 50; i++) {
        final message = await f.appendOwnerText('我喜欢桂花$i');
        await f.seedMemory(
          id: 'perf-$i',
          body: '主人喜欢桂花$i',
          sourceMessageIds: [message.messageId],
        );
      }
      final samples = <int>[];
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        await f.recall('桂花');
        watch.stop();
        samples.add(watch.elapsedMicroseconds);
      }
      samples.sort();
      final p95 = samples[(samples.length * 0.95).floor() - 1];
      expect(p95, lessThan(300000), reason: 'review initial p95 <= 300ms');
    },
    skip: !const bool.fromEnvironment('P1_3_PERF'),
  );
}

Future<RecallGrantCheck> _verifyGrant(Tx tx, RecallRequest request) async {
  final rows = await tx.query(
    'SELECT owner_account_id, ai_profile_id, ai_account_id, revision '
    'FROM owner_ai_direct_grants WHERE owner_account_id=? AND conversation_id=?',
    [request.ownerAccountId, request.conversationId],
  );
  if (rows.length != 1) return RecallGrantCheck.stale;
  final row = rows.single;
  if (row['owner_account_id'] != request.ownerAccountId ||
      row['ai_profile_id'] != request.aiProfileId ||
      row['ai_account_id'] != request.aiAccountId ||
      row['revision'] != request.grantRevision) {
    return RecallGrantCheck.stale;
  }
  return RecallGrantCheck.allowed;
}

final class _FlatReranker {  const _FlatReranker(this.value);
  final double value;

  Future<List<double>?> call(String query, List<String> texts) async =>
      List<double>.filled(texts.length, value);
}

final class _Fixture {
  _Fixture(this.directory, this.clock);

  final Directory directory;
  final FakeClock clock;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late SqliteMessageStore messages;
  late OwnerAiDirectIncoming incoming;
  late BlindIndexService blind;
  late MemoryEmbeddingStore embeddings;
  late OwnerAiDirectConsent consent;
  String? conversationId;
  String? otherConversationId;

  String get scope => 'private:$_profile:$_owner';

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp('memory-recall-');
    final clock = FakeClock(DateTime.utc(2026, 12, 14, 9));
    final f = _Fixture(directory, clock);
    f.db = await SqliteDatabase.open(
      '${directory.path}/recall.sqlite',
      migrations: _migrations,
    );
    f.cipher = AesGcmColumnCipher(List.filled(32, 11));
    f.messages = SqliteMessageStore(
      database: f.db,
      cipher: f.cipher,
      clock: clock,
    );
    f.incoming = OwnerAiDirectIncoming(database: f.db, messages: f.messages);
    f.blind = BlindIndexService(database: f.db, cipher: f.cipher);
    f.embeddings = MemoryEmbeddingStore(
      database: f.db,
      cipher: f.cipher,
      modelKey: _modelKey,
      clock: clock,
    );
    f.consent = OwnerAiDirectConsent(database: f.db, clock: clock);
    await f.seedIdentity();
    f.conversationId = await f.openConsent(_owner, _profile);
    f.otherConversationId = await f.openConsent(_otherOwner, _otherProfile);
    return f;
  }

  Future<void> seedIdentity() async {
    for (final (id, kind, name) in [
      (_owner, 'human', 'Owner'),
      (_otherOwner, 'human', 'Other owner'),
      (_ai, 'ai', 'Recall AI'),
      (_otherAi, 'ai', 'Other AI'),
    ]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,?,0,0,?,0,0)",
        [id, name, kind, kind == 'human' ? 'synthetic' : null],
      );
    }
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [
      _otherProfile,
      _otherAi,
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [
      _otherAi,
      _otherOwner,
    ]);
  }

  Future<String> openConsent(String owner, String profile) async {
    final result = await consent.open(
      ownerId: owner,
      aiProfileId: profile,
      expectedRevision: 0,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value['conversationId']! as String;
  }

  Future<StoredMessage> appendOwnerText(String text) =>
      appendOwnerTextFor(owner: _owner, profile: _profile, ai: _ai, text: text);

  Future<StoredMessage> appendOwnerTextFor({
    required String owner,
    required String profile,
    required String ai,
    required String text,
  }) async {
    final conversationRows = await db.query(
      'SELECT conversation_id FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    );
    final conversation =
        conversationRows.single['conversation_id']! as String;
    final result = await incoming.append(
      conversationId: conversation,
      senderId: owner,
      clientMsgId: 'c-${clock.now().microsecondsSinceEpoch}-${text.hashCode}',
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value.message;
  }

  Future<void> seedMemory({
    required String id,
    required String body,
    required List<String> sourceMessageIds,
    String tier = 't1',
    String status = 'active',
    String evidence = 'userStated',
    String owner = _owner,
    String profile = _profile,
    List<double>? vector,
    String modelKey = _modelKey,
  }) async {
    final scopeKey = 'private:$profile:$owner';
    final sealed = cipher.encrypt(
      body,
      aad: jsonEncode([owner, profile, scopeKey, id]),
    );
    await db.execute(
      '''INSERT INTO encrypted_memory
         (id, owning_operator_id, ai_profile_id, source_account_id,
          scope_key, tier, status, evidence, encrypted_body, created_at)
         VALUES (?,?,?,?,?,?,?,?,?,?)''',
      [
        id,
        owner,
        profile,
        owner,
        scopeKey,
        tier,
        status,
        evidence,
        sealed,
        clock.now().toUtc().toIso8601String(),
      ],
    );
    for (final source in sourceMessageIds) {
      await db.execute(
        'INSERT INTO memory_source_messages VALUES (?,?)',
        [id, source],
      );
    }
    if (vector != null) {
      final store = MemoryEmbeddingStore(
        database: db,
        cipher: cipher,
        modelKey: modelKey,
        clock: clock,
      );
      final written = await store.upsert(
        owner: owner,
        aiProfileId: profile,
        scopeKey: scopeKey,
        sourceKind: RecallSourceKind.memory,
        sourceId: id,
        vector: vector,
        sourceRevision: '$status:$tier',
        contentHash: 'hash-$id',
      );
      expect(written.isOk, isTrue);
    }
  }

  RecallRequest request(
    String text, {
    int grantRevisionDelta = 0,
    RecallLimits limits = const RecallLimits(),
  }) {
    final grant = _grantFor(_owner, _profile);
    return RecallRequest(
      ownerAccountId: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: conversationId!,
      grantRevision: grant + grantRevisionDelta,
      purpose: RecallPurpose.chat,
      currentText: text,
      requestId: 'req-1',
      now: clock.now(),
      limits: limits,
    );
  }

  int _grantFor(String owner, String profile) {
    // Read synchronously through a cached value refreshed before each recall.
    return _grants['$owner/$profile'] ?? 0;
  }

  final Map<String, int> _grants = {};

  Future<RecallOutcome> recall(
    String text, {
    LocalEmbedder? embedder,
    LocalReranker? reranker,
    RecallLimits limits = const RecallLimits(),
    RecallPurposeAuthorizer? authorizer,
    bool embedderUnavailable = false,
    List<double>? embedQueryAs,
    int grantRevisionDelta = 0,
  }) async {
    for (final entry in await db.query(
      'SELECT owner_account_id, ai_profile_id, revision FROM owner_ai_direct_grants',
    )) {
      _grants['${entry['owner_account_id']}/${entry['ai_profile_id']}'] =
          entry['revision']! as int;
    }
    final LocalEmbedder effectiveEmbedder;
    if (embedderUnavailable) {
      effectiveEmbedder = (_) async => null;
    } else if (embedQueryAs != null) {
      effectiveEmbedder = (_) async => embedQueryAs;
    } else {
      effectiveEmbedder = embedder ?? _defaultEmbedder;
    }
    final service = MemoryRecallService(
      database: db,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      grantVerifier: _verifyGrant,
      embeddings: embeddings,
      embedder: effectiveEmbedder,
      reranker: reranker,
      authorizer: authorizer ?? allowRecallPurpose,
      log: MemoryRecallLog(database: db, clock: clock),
      rerankerModelKey: reranker == null ? null : 'test-reranker:v1',
    );
    return service.recall(
      request(text, grantRevisionDelta: grantRevisionDelta, limits: limits),
    );
  }

  Future<List<double>?> _defaultEmbedder(String text) async {
    if (text.contains('桂花') || text.contains('花')) {
      return const [1, 0, 0, 0];
    }
    if (text.contains('宠物') || text.contains('猫')) {
      return const [0, 1, 0, 0];
    }
    return const [0, 0, 0, 1];
  }

  Future<void> close() async {
    await db.close();
    cipher.dispose();
  }
}
