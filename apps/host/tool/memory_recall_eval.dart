// Offline metrics for the synthetic Chinese retrieval golden set.
//
// This is a *reporting* tool, not a gate: it prints Recall@10, a sparse-set
// Precision@5 (and hit-rate@5), and the no-evidence refusal rate, together with
// the reference thresholds from the review. It never claims a threshold passed.
//
// Usage:
//   dart run tool/memory_recall_eval.dart [fixturePath] [flags]
//
// Flags (all optional, defaults are the shipped production values):
//   --embedder=off|kurolace          semantic channels (default off)
//   --reranker=off|kurolace          local Kurolace rerank over hydrated evidence
//   --reranker-raw=off|kurolace      raw reranker logits for the semantic support gate
//   --margin-min=<double>            absolute top1−top2 cosine gap (default 0.10)
//   --logit-min=<double>             raw logit support floor (default off)
//   --time-range-min=<double>        semantic floor override for time-range queries
//   --negation-min=<double>          semantic floor override for negation queries
//   --nickname-min=<double>          semantic floor override for nickname queries
//   --category-margin-min=<double>   margin override for the three categories
//   --rrf-k=<int>                    RRF k (default 60)
//   --memory-lexical-min=<double>    default 0.34
//   --memory-semantic-min=<double>   default 0.68 (calibrated; see design report)
//   --message-lexical-min=<double>   default 0.5
//   --message-semantic-min=<double>  default 0.76 (calibrated)
//   --max-memory-candidates=<int>    default 50
//   --max-message-candidates=<int>   default 200
//   --max-fused=<int>                default 24
//   --max-selected-memories=<int>    default 5
//   --max-selected-messages=<int>    default 3
//   --max-evidence-bytes=<int>       default 1024
//   --rerank-min=<double>            optional blended floor
//
// The Kurolace options open the bundled local model only (`JY_KUROLACE_ASSET_DIR`
// or `assets/kurolace`); no remote provider or network path exists here.
// T2/cross-AI/recall isolation is enforced by test/memory_recall_service_test.dart;
// this script only reports retriever quality over the seeded corpus.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_assets.dart';
import 'package:jingyu_host/src/ai/memory/kurolace_runtime.dart';
import 'package:jingyu_host/src/ai/memory/local_kurolace_embedder.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_indexer.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_log.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_ports.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_service.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';

const _owner = 'eval-owner';
const _ai = 'eval-ai';
const _profile = 'eval-profile';
const _lexicalModelKey = 'kurolace:local:512:v1-baseline';
const _kurolaceModelKey = 'kurolace:embed-small-zh-v1.1:512:v1';

final class _Config {
  _Config({
    required this.fixturePath,
    required this.embedder,
    required this.reranker,
    required this.rerankerRaw,
    required this.limits,
  });

  final String fixturePath;
  final String embedder;
  final String reranker;
  final String rerankerRaw;
  final RecallLimits limits;

  Map<String, Object?> toJson() => {
    'embedder': embedder,
    'reranker': reranker,
    'rerankerRaw': rerankerRaw,
    'rrfK': limits.rrfK,
    'memoryLexicalMin': limits.memoryLexicalMin,
    'memorySemanticMin': limits.memorySemanticMin,
    'messageLexicalMin': limits.messageLexicalMin,
    'messageSemanticMin': limits.messageSemanticMin,
    'semanticMarginMin': limits.semanticMarginMin,
    'rerankLogitMin': limits.rerankLogitMin,
    'logitGateAllEvidence': limits.logitGateAllEvidence,
    'categoryThresholds': {
      for (final entry in limits.categoryThresholds.entries)
        entry.key.name: {
          'memorySemanticMin': entry.value.memorySemanticMin,
          'messageSemanticMin': entry.value.messageSemanticMin,
          'marginMin': entry.value.marginMin,
        },
    },
    'maxMemoryCandidates': limits.maxMemoryCandidates,
    'maxMessageCandidates': limits.maxMessageCandidates,
    'maxFused': limits.maxFused,
    'maxSelectedMemories': limits.maxSelectedMemories,
    'maxSelectedMessages': limits.maxSelectedMessages,
    'maxEvidenceBytes': limits.maxEvidenceBytes,
    'rerankMinBlended': limits.rerankMinBlended,
  };
}

_Config _parse(List<String> args) {
  final positional = <String>[];
  final flags = <String, String>{};
  for (final arg in args) {
    if (arg.startsWith('--')) {
      final split = arg.substring(2).split('=');
      if (split.length == 2) flags[split[0]] = split[1];
    } else {
      positional.add(arg);
    }
  }
  int intFlag(String name, int fallback) =>
      int.tryParse(flags[name] ?? '') ?? fallback;
  double doubleFlag(String name, double fallback) =>
      double.tryParse(flags[name] ?? '') ?? fallback;
  final rerankMin = flags.containsKey('rerank-min')
      ? double.tryParse(flags['rerank-min']!)
      : null;
  final logitMin = flags.containsKey('logit-min')
      ? double.tryParse(flags['logit-min']!)
      : null;
  final marginMin = doubleFlag('margin-min', 0.10);
  double? categoryFlag(String name) => flags.containsKey(name)
      ? double.tryParse(flags[name]!)
      : null;
  final categoryMargin = categoryFlag('category-margin-min');
  final timeRangeMin = categoryFlag('time-range-min');
  final negationMin = categoryFlag('negation-min');
  final nicknameMin = categoryFlag('nickname-min');
  SemanticCategoryThresholds category(double? floor) =>
      SemanticCategoryThresholds(
        memorySemanticMin: floor,
        messageSemanticMin: floor,
        marginMin: categoryMargin,
      );
  return _Config(
    fixturePath: positional.isNotEmpty
        ? positional.first
        : 'test/fixtures/memory_recall/zh_golden_v1.json',
    embedder: flags['embedder'] ?? 'off',
    reranker: flags['reranker'] ?? 'off',
    rerankerRaw: flags['reranker-raw'] ?? 'off',
    limits: RecallLimits(
      maxMemoryCandidates: intFlag('max-memory-candidates', 50),
      maxMessageCandidates: intFlag('max-message-candidates', 200),
      maxFused: intFlag('max-fused', 24),
      maxSelectedMemories: intFlag('max-selected-memories', 5),
      maxSelectedMessages: intFlag('max-selected-messages', 3),
      maxEvidenceBytes: intFlag('max-evidence-bytes', 1024),
      rrfK: intFlag('rrf-k', 60),
      memoryLexicalMin: doubleFlag('memory-lexical-min', 0.34),
      memorySemanticMin: doubleFlag('memory-semantic-min', 0.68),
      messageLexicalMin: doubleFlag('message-lexical-min', 0.5),
      messageSemanticMin: doubleFlag('message-semantic-min', 0.76),
      semanticMarginMin: marginMin,
      rerankLogitMin: logitMin,
      logitGateAllEvidence: flags['logit-all'] == '1',
      categoryThresholds: {
        RecallQueryCategory.general: const SemanticCategoryThresholds(),
        RecallQueryCategory.timeRange: category(timeRangeMin),
        RecallQueryCategory.negation: category(negationMin),
        RecallQueryCategory.nickname: category(nicknameMin),
      },
      rerankMinBlended: rerankMin,
    ),
  );
}

Future<void> main(List<String> args) async {
  final config = _parse(args);
  final fixtureFile = File(config.fixturePath);
  if (!fixtureFile.existsSync()) {
    stderr.writeln('fixture not found: ${config.fixturePath}');
    exitCode = 2;
    return;
  }
  final fixtureBytes = fixtureFile.readAsBytesSync();
  final fixture =
      jsonDecode(utf8.decode(fixtureBytes)) as Map<String, Object?>;
  final cases = (fixture['cases']! as List).cast<Map<String, Object?>>();
  final runId =
      '${DateTime.now().toUtc().toIso8601String()}-'
      '${sha256.convert(fixtureBytes).toString().substring(0, 12)}';

  KurolaceRuntime? runtime;
  if (config.embedder == 'kurolace' || config.reranker == 'kurolace') {
    final root = resolveKurolaceAssetRoot();
    runtime = KurolaceRuntime(
      embedModelDir: '$root/kurolace-embed-small-zh-v1.1',
      rerankerModelDir: '$root/kurolace-reranker-tiny-zh-v1',
    );
  }
  final embedder = config.embedder == 'kurolace'
      ? (localKurolaceEmbedderFor(runtime) ?? (_) async => null)
      : (String _) async => null;
  final rt = runtime;
  final reranker = config.reranker == 'kurolace' && rt != null
      ? (String query, List<String> texts) async {
          if (texts.isEmpty) return null;
          try {
            return rt.rerankScores(query, texts);
          } on Object {
            return null;
          }
        }
      : null;

  final rawLogits = config.rerankerRaw == 'kurolace' && rt != null
      ? (String query, List<String> texts) async {
          if (texts.isEmpty) return null;
          try {
            return rt.rerankScores(query, texts);
          } on Object {
            return null;
          }
        }
      : null;

  final directory = await Directory.systemTemp.createTemp('memory-recall-eval-');
  final database = await SqliteDatabase.open(
    '${directory.path}/eval.sqlite',
    migrations: defaultMigrationPlan(),
  );
  final cipher = AesGcmColumnCipher(List.filled(32, 21));
  final clock = FakeClock(DateTime.utc(2026, 12, 14, 12));
  try {
    await _seedIdentity(database);
    final messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final incoming = OwnerAiDirectIncoming(database: database, messages: messages);
    final blind = BlindIndexService(database: database, cipher: cipher);
    final embeddings = MemoryEmbeddingStore(
      database: database,
      cipher: cipher,
      modelKey: config.embedder == 'kurolace'
          ? _kurolaceModelKey
          : _lexicalModelKey,
      clock: clock,
    );
    final consent = OwnerAiDirectConsent(database: database, clock: clock);
    final granted = await consent.open(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: 0,
    );
    if (granted.isErr) {
      stderr.writeln('cannot open consent: ${granted.failureOrNull?.message}');
      exitCode = 2;
      return;
    }
    final conversationId = granted.value['conversationId']! as String;
    final revision = (await database.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=?',
      [_owner],
    )).single['revision']! as int;
    final scopeKey = 'private:$_profile:$_owner';

    final expectedByCase = <String, Set<String>>{};
    final memoryIds = <String>[];
    final messageIds = <String>[];
    var sequence = 0;
    for (final item in cases.where((item) => item['kind'] == 'positive')) {
      final caseId = item['id']! as String;
      final memories = (item['memories']! as List).cast<Map<String, Object?>>();
      final expected = <String>{};
      for (var i = 0; i < memories.length; i++) {
        sequence++;
        final memory = memories[i];
        final sourceText = memory['source']! as String;
        final appended = await incoming.append(
          conversationId: conversationId,
          senderId: _owner,
          clientMsgId: 'eval-$sequence',
          kind: MessageKind.text,
          body: {'text': sourceText},
        );
        if (appended.isErr) {
          stderr.writeln('seed failed for $caseId');
          exitCode = 2;
          return;
        }
        final message = appended.value.message;
        messageIds.add(message.messageId);
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: conversationId,
          body: message.body,
        );
        final memoryId = 'mem-$caseId-$i';
        memoryIds.add(memoryId);
        await database.execute(
          '''INSERT INTO encrypted_memory
             (id, owning_operator_id, ai_profile_id, source_account_id,
              scope_key, tier, status, evidence, encrypted_body, created_at)
             VALUES (?,?,?,?,?,'t1','active','userStated',?,?)''',
          [
            memoryId,
            _owner,
            _profile,
            _owner,
            scopeKey,
            cipher.encrypt(
              memory['text']! as String,
              aad: jsonEncode([_owner, _profile, scopeKey, memoryId]),
            ),
            clock.now().toUtc().toIso8601String(),
          ],
        );
        await database.execute(
          'INSERT INTO memory_source_messages VALUES (?,?)',
          [memoryId, message.messageId],
        );
        expected.add(memoryId);
      }
      expectedByCase[caseId] = expected;
    }

    var indexedMemories = 0;
    var indexedMessages = 0;
    if (config.embedder == 'kurolace') {
      final indexer = MemoryRecallIndexer(
        database: database,
        cipher: cipher,
        embeddings: embeddings,
        embedder: embedder,
      );
      for (final memoryId in memoryIds) {
        final result = await indexer.indexMemory(
          owner: _owner,
          aiProfileId: _profile,
          scopeKey: scopeKey,
          memoryId: memoryId,
        );
        if (result.isOk && result.value) indexedMemories++;
      }
      for (final messageId in messageIds) {
        final result = await indexer.indexMessage(
          owner: _owner,
          aiProfileId: _profile,
          aiAccountId: _ai,
          conversationId: conversationId,
          grantRevision: revision,
          scopeKey: scopeKey,
          messageId: messageId,
        );
        if (result.isOk && result.value) indexedMessages++;
      }
    }

    final service = MemoryRecallService(
      database: database,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      grantVerifier: (tx, request) async {
        final grant = await OwnerAiDirectConsent.resolveInTx(
          tx,
          ownerAccountId: request.ownerAccountId,
          conversationId: request.conversationId,
        );
        if (grant == null ||
            grant.aiProfileId != request.aiProfileId ||
            grant.aiAccountId != request.aiAccountId ||
            grant.revision != request.grantRevision) {
          return RecallGrantCheck.stale;
        }
        return RecallGrantCheck.allowed;
      },
      embeddings: embeddings,
      embedder: embedder,
      reranker: reranker,
      rerankerRawLogits: rawLogits,
      rerankerModelKey: reranker == null ? null : 'kurolace:reranker-tiny-zh-v1',
      authorizer: allowRecallPurpose,
      log: MemoryRecallLog(database: database, clock: clock),
    );

    var recallSum = 0.0;
    var positiveCount = 0;
    var hitAtFive = 0;
    var expectedTotal = 0;
    var expectedHitAtFive = 0;
    final perCategory = <String, List<double>>{};
    final refusalByCategory = <String, List<bool>>{};
    final latencySamples = <double>[];
    for (final item in cases) {
      final caseId = item['id']! as String;
      final query = item['query']! as String;
      final watch = Stopwatch()..start();
      final outcome = await service.recall(
        RecallRequest(
          ownerAccountId: _owner,
          aiProfileId: _profile,
          aiAccountId: _ai,
          conversationId: conversationId,
          grantRevision: revision,
          purpose: RecallPurpose.chat,
          currentText: query,
          requestId: 'eval-$caseId',
          now: clock.now(),
          limits: config.limits,
        ),
      );
      watch.stop();
      latencySamples.add(watch.elapsedMicroseconds / 1000.0);
      final top10 = outcome.items.take(10).map((item) => item.id).toList();
      final top5 = top10.take(5).toSet();
      if (item['kind'] == 'positive') {
        final expected = expectedByCase[caseId] ?? const <String>{};
        if (expected.isEmpty) continue;
        positiveCount++;
        expectedTotal += expected.length;
        final hits = expected.intersection(top10.toSet()).length;
        recallSum += hits / expected.length;
        expectedHitAtFive += expected.intersection(top5).length;
        if (expected.intersection(top5).isNotEmpty) hitAtFive++;
        (perCategory[item['category']! as String] ??= <double>[]).add(
          hits / expected.length,
        );
      } else {
        final category = item['category']! as String;
        (refusalByCategory[category] ??= <bool>[]).add(outcome.items.isEmpty);
      }
    }

    final negativeCount = refusalByCategory.values.fold<int>(
      0,
      (sum, list) => sum + list.length,
    );
    final refused = refusalByCategory.values.fold<int>(
      0,
      (sum, list) => sum + list.where((value) => value).length,
    );
    final report = <String, Object?>{
      'runId': runId,
      'fixture': config.fixturePath,
      'fixtureHash': sha256.convert(fixtureBytes).toString(),
      'configuration': {
        ...config.toJson(),
        'semanticIndexedMemories': indexedMemories,
        'semanticIndexedMessages': indexedMessages,
        'network': 'none',
      },
      'cases': cases.length,
      'positiveCases': positiveCount,
      'negativeCases': negativeCount,
      'recallAt10Macro': positiveCount == 0 ? null : recallSum / positiveCount,
      'recallAt10PerCategory': {
        for (final entry in perCategory.entries)
          entry.key: _mean(entry.value),
      },
      'precisionAt5StrictMicro': expectedTotal == 0
          ? null
          : expectedHitAtFive / (5 * positiveCount),
      'hitRateAt5': positiveCount == 0 ? null : hitAtFive / positiveCount,
      'noEvidenceRefusalRate': negativeCount == 0 ? null : refused / negativeCount,
      'noEvidenceRefusalByCategory': {
        for (final entry in refusalByCategory.entries)
          entry.key: entry.value.where((value) => value).length / entry.value.length,
      },
      // Local wall-clock per recall call (includes any local embed/rerank work).
      // Reported for the semantic-on vs semantic-off comparison; not a gate.
      'latency': {
        'samples': latencySamples.length,
        'p50Ms': _percentile(latencySamples, 0.50),
        'p95Ms': _percentile(latencySamples, 0.95),
        'maxMs': latencySamples.isEmpty
            ? null
            : latencySamples.reduce((a, b) => a > b ? a : b),
      },
      'referenceThresholds': {
        'recallAt10': 0.90,
        'precisionAt5Dense': 0.85,
        'negativeNoEvidence': 1.0,
        'localP95Ms': 300,
      },
      'notes': [
        'Thresholds above are review initial values; this report does not assert them.',
        'Teams are sparse (one expected memory per case), so Precision@5 is reported '
            'as a strict micro value plus hit-rate@5; no dense-set Precision@5 is claimed.',
        'T2/cross-AI/recall isolation is covered by memory_recall_service_test.dart, '
            'not by this quality report.',
      ],
    };
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  } finally {
    await database.close();
    cipher.dispose();
    runtime?.dispose();
    await directory.delete(recursive: true);
  }
}

double _mean(List<double> values) =>
    values.isEmpty ? 0 : values.reduce((a, b) => a + b) / values.length;

/// Nearest-rank percentile over milliseconds; null when there are no samples.
double? _percentile(List<double> values, double fraction) {
  if (values.isEmpty) return null;
  final sorted = [...values]..sort();
  final index = ((sorted.length - 1) * fraction).round();
  return sorted[index];
}

Future<void> _seedIdentity(SqliteDatabase database) async {
  for (final (id, kind, name) in [
    (_owner, 'human', 'Eval owner'),
    (_ai, 'ai', 'Eval AI'),
  ]) {
    await database.execute(
      "INSERT INTO account VALUES(?,?,?,0,0,?,0,0)",
      [id, name, kind, kind == 'human' ? 'synthetic' : null],
    );
  }
  await database.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
  await database.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
}
