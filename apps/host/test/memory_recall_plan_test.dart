import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart'
    show RecallSourceKind;
import 'package:jingyu_host/src/ai/memory/memory_recall_fusion.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_plan.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:test/test.dart';

RecallCandidate candidate(RecallSourceKind kind, String id, double score) =>
    RecallCandidate(kind: kind, id: id, channel: 'ch', score: score);

RecallEvidence evidence(
  RecallSourceKind kind,
  String id,
  String text, {
  int quoteCount = 0,
}) => RecallEvidence(
  kind: kind,
  id: id,
  text: text,
  quotes: [
    for (var i = 0; i < quoteCount; i++)
      RecallQuote(messageId: 'm$i', text: 'q$i', sentAt: '2026-12-14'),
  ],
  score: 1,
  rank: 0,
  channels: const ['ch'],
);

void main() {
  const planner = MemoryRecallPlanner(tokenizer: BlindIndexService.tokensFor);

  group('plan', () {
    test('greetings and comfort skip unless they point at a memory', () {
      expect(
        planner.plan(
          currentText: '晚安',
          purpose: RecallPurpose.chat,
        ).skipReason,
        'notNeeded',
      );
      expect(
        planner.plan(
          currentText: '你还记得上次我说的生日吗',
          purpose: RecallPurpose.chat,
        ).needRecall,
        isTrue,
      );
    });

    test('opt-out text never plans a recall', () {
      final plan = planner.plan(
        currentText: '别记这个，也别外传',
        purpose: RecallPurpose.agentRecall,
      );
      expect(plan.needRecall, isFalse);
      expect(plan.skipReason, 'optedOut');
      expect(plan.tokens, isEmpty);
    });

    test('sanitises mentions, control characters and length', () {
      final raw = '@小鲸 你好\u200b，我${'很' * 300}久以前说过';
      final plan = planner.plan(
        currentText: raw,
        purpose: RecallPurpose.chat,
      );
      expect(plan.query, isNot(contains('@')));
      expect(plan.query, isNot(contains('\u200b')));
      expect(plan.query.runes.length, lessThanOrEqualTo(200));
      expect(plan.tokens.length, lessThanOrEqualTo(24));
    });

    test('agent recall uses the tool query as-is after sanitising', () {
      final plan = planner.plan(
        currentText: '我喜欢什么花',
        purpose: RecallPurpose.agentRecall,
      );
      expect(plan.needRecall, isTrue);
      expect(plan.query, '我喜欢什么花');
      expect(plan.tokens, isNotEmpty);
    });

    test('empty or one-character input skips', () {
      for (final text in ['', ' ', '。', '好']) {
        expect(
          planner.plan(currentText: text, purpose: RecallPurpose.chat).needRecall,
          isFalse,
          reason: text,
        );
      }
    });
  });

  group('RRF', () {
    test('merges channels by rank and dedupes the same id', () {
      final fused = fuseRrf({
        'memoryLexical': [
          candidate(RecallSourceKind.memory, 'm1', 0.9),
          candidate(RecallSourceKind.memory, 'm2', 0.8),
        ],
        'memorySemantic': [
          candidate(RecallSourceKind.memory, 'm2', 0.7),
          candidate(RecallSourceKind.message, 'msg1', 0.6),
        ],
      });
      expect(fused.map((item) => '${item.kind.name}:${item.id}'), [
        'memory:m2',
        'memory:m1',
        'message:msg1',
      ]);
      expect(fused.first.channels, ['memoryLexical', 'memorySemantic']);
      // 1/(60+2) + 1/(60+1) for the double-hit candidate.
      expect(fused.first.rrf, closeTo(1 / 62 + 1 / 61, 1e-12));
      expect(fused.last.rrf, closeTo(1 / 62, 1e-12));
    });

    test('respects channel weights and empty channels', () {
      final fused = fuseRrf(
        {
          'memoryLexical': [candidate(RecallSourceKind.memory, 'm1', 1)],
          'messageLexical': [candidate(RecallSourceKind.message, 'msg1', 1)],
          'memorySemantic': const [],
        },
        weights: const {'messageLexical': 0.5},
      );
      expect(fused.first.id, 'm1');
      expect(fused.first.rrf, closeTo(1 / 61, 1e-12));
      expect(fused.last.rrf, closeTo(0.5 / 61, 1e-12));
    });
  });

  group('rerank blend', () {
    test('0.4 cosine + 0.6 rerank z-score ordering', () {
      final blended = blendRerankScores(
        const [0.9, 0.5, 0.2],
        const [0.1, 0.4, 0.9],
      );
      expect(blended, hasLength(3));
      expect(blended[2], greaterThan(blended[0]));
      expect(
        () => blendRerankScores(const [0.1], const [0.1, 0.2]),
        throwsArgumentError,
      );
    });
  });

  group('budget', () {
    test('caps memories, messages and bytes without truncating a body', () {
      final ranked = [
        evidence(RecallSourceKind.memory, 'm1', 'a' * 300, quoteCount: 1),
        evidence(RecallSourceKind.memory, 'm2', 'b' * 300),
        evidence(RecallSourceKind.memory, 'm3', 'c' * 300),
        evidence(RecallSourceKind.memory, 'm4', 'd' * 300),
        evidence(RecallSourceKind.memory, 'm5', 'e' * 300),
        evidence(RecallSourceKind.memory, 'm6', 'f' * 300),
        evidence(RecallSourceKind.message, 'msg1', 'g' * 100),
        evidence(RecallSourceKind.message, 'msg2', 'h' * 100),
        evidence(RecallSourceKind.message, 'msg3', 'i' * 100),
        evidence(RecallSourceKind.message, 'msg4', 'j' * 100),
      ];
      final packed = packEvidenceBudget(ranked, limits: const RecallLimits());
      // 3 memories (900 bytes incl. one quote -> 1200 over? no: 300*3 = 900)
      // then one 100-byte message fits (1000), the next would exceed 1024.
      expect(
        packed.selected.where((item) => item.kind == RecallSourceKind.memory),
        hasLength(3),
      );
      expect(
        packed.selected.where((item) => item.kind == RecallSourceKind.message),
        hasLength(1),
      );
      expect(packed.selected.length, 4);
      expect(
        packed.omitted.map((item) => item.reason).toSet(),
        <String>{'budget'},
      );
      for (final item in packed.selected) {
        expect(item.text.length, anyOf(300, 100));
      }
    });

    test('count caps omit the overflowing item with the count reason', () {
      final packed = packEvidenceBudget(
        [
          for (var i = 1; i <= 6; i++)
            evidence(RecallSourceKind.memory, 'm$i', 'x' * 10),
          for (var i = 1; i <= 4; i++)
            evidence(RecallSourceKind.message, 'msg$i', 'y' * 10),
        ],
        limits: const RecallLimits(),
      );
      expect(
        packed.selected.where((item) => item.kind == RecallSourceKind.memory),
        hasLength(5),
      );
      expect(
        packed.selected.where((item) => item.kind == RecallSourceKind.message),
        hasLength(3),
      );
      expect(
        packed.omitted.map((item) => item.reason).toSet(),
        <String>{'count'},
      );
    });

    test('exact budget boundary keeps whole item', () {
      final packed = packEvidenceBudget(
        [evidence(RecallSourceKind.memory, 'm1', 'x' * 1024)],
        limits: const RecallLimits(maxSelectedMemories: 1, maxEvidenceBytes: 1024),
      );
      expect(packed.selected, hasLength(1));
      expect(packed.omitted, isEmpty);
    });
  });
}
