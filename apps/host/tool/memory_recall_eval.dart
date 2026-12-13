// Offline metrics for the synthetic Chinese retrieval golden set.
//
// This is a *reporting* tool, not a gate: it prints Recall@10, a sparse-set
// Precision@5 (and hit-rate@5), and the no-evidence refusal rate, together with
// the reference thresholds from the review. It never claims a threshold passed.
//
// Usage: dart run tool/memory_recall_eval.dart [fixturePath]
//
// The lexical baseline runs with the local embedder unavailable, so no vector
// model or network is required. T2/cross-AI/recall isolation is enforced by
// test/memory_recall_service_test.dart; this script only reports retriever
// quality over the seeded corpus.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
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
const _modelKey = 'kurolace:local:512:v1-baseline';

Future<void> main(List<String> args) async {
  final fixturePath = args.isNotEmpty
      ? args.first
      : 'test/fixtures/memory_recall/zh_golden_v1.json';
  final fixtureFile = File(fixturePath);
  if (!fixtureFile.existsSync()) {
    stderr.writeln('fixture not found: $fixturePath');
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
      modelKey: _modelKey,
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

    final expectedByCase = <String, Set<String>>{};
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
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: conversationId,
          body: message.body,
        );
        final memoryId = 'mem-$caseId-$i';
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
            'private:$_profile:$_owner',
            cipher.encrypt(
              memory['text']! as String,
              aad: jsonEncode(
                [_owner, _profile, 'private:$_profile:$_owner', memoryId],
              ),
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
      // Lexical-only baseline: no local model, no network.
      embedder: (_) async => null,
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
    for (final item in cases) {
      final caseId = item['id']! as String;
      final query = item['query']! as String;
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
        ),
      );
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
      'fixture': fixturePath,
      'fixtureHash': sha256.convert(fixtureBytes).toString(),
      'configuration': 'lexical-only (embedder unavailable), no network',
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
            'not by this lexical-quality report.',
      ],
    };
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  } finally {
    await database.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  }
}

double _mean(List<double> values) =>
    values.isEmpty ? 0 : values.reduce((a, b) => a + b) / values.length;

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
