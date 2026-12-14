import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart'
    show RecallSourceKind;
import 'package:jingyu_host/src/ai/memory/memory_recall_gate.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:test/test.dart';

RecallCandidate _candidate(String id, double score) => RecallCandidate(
  kind: RecallSourceKind.memory,
  id: id,
  channel: 'memorySemantic',
  score: score,
);

void main() {
  group('classifyRecallQuery', () {
    test('detects time-range questions', () {
      for (final query in ['我什么时候说过喜欢桂花', '去年去过哪里', '纪念日是哪天', '上个月聊了什么']) {
        expect(classifyRecallQuery(query), RecallQueryCategory.timeRange, reason: query);
      }
    });

    test('detects nickname questions', () {
      for (final query in ['我的昵称是什么', '你叫我什么', '小名怎么称呼']) {
        expect(classifyRecallQuery(query), RecallQueryCategory.nickname, reason: query);
      }
    });

    test('detects negation questions', () {
      for (final query in ['我不喜欢什么', '我没说过讨厌香菜', '从来没有提过']) {
        expect(classifyRecallQuery(query), RecallQueryCategory.negation, reason: query);
      }
    });

    test('anything else is general', () {
      expect(classifyRecallQuery('我喜欢什么花'), RecallQueryCategory.general);
    });
  });

  group('gateSemanticChannel', () {
    test('drops the whole channel below the absolute floor', () {
      final kept = gateSemanticChannel(
        [_candidate('a', 0.5), _candidate('b', 0.2)],
        absoluteMin: 0.68,
        marginMin: 0.1,
      );
      expect(kept, isEmpty);
    });

    test('drops a flat cosine field (no distinct evidence)', () {
      final kept = gateSemanticChannel(
        [_candidate('a', 0.71), _candidate('b', 0.70), _candidate('c', 0.69)],
        absoluteMin: 0.68,
        marginMin: 0.1,
      );
      expect(kept, isEmpty);
    });

    test('keeps only the distinct best candidate', () {
      final kept = gateSemanticChannel(
        [_candidate('a', 0.82), _candidate('b', 0.70), _candidate('c', 0.69)],
        absoluteMin: 0.68,
        marginMin: 0.1,
      );
      expect(kept.map((item) => item.id), ['a']);
    });

    test('a single candidate only needs the absolute floor', () {
      expect(
        gateSemanticChannel([_candidate('a', 0.70)], absoluteMin: 0.68, marginMin: 0.1),
        hasLength(1),
      );
      expect(
        gateSemanticChannel([_candidate('a', 0.60)], absoluteMin: 0.68, marginMin: 0.1),
        isEmpty,
      );
    });

    test('zero margin keeps the best candidate', () {
      expect(
        gateSemanticChannel(
          [_candidate('a', 0.70), _candidate('b', 0.699)],
          absoluteMin: 0.68,
          marginMin: 0,
        ),
        hasLength(1),
      );
    });
  });

  group('semanticEvidenceSupported', () {
    test('lexical support always wins', () {
      expect(
        semanticEvidenceSupported(
          kind: RecallSourceKind.memory,
          id: 'mem-1',
          lexicalSupport: {'memory:mem-1'},
          rawLogit: null,
          logitMin: 1,
        ),
        isTrue,
      );
    });

    test('raw logit above the calibrated floor supports the evidence', () {
      expect(
        semanticEvidenceSupported(
          kind: RecallSourceKind.message,
          id: 'msg-1',
          lexicalSupport: const {},
          rawLogit: 3.5,
          logitMin: 2.0,
        ),
        isTrue,
      );
      expect(
        semanticEvidenceSupported(
          kind: RecallSourceKind.message,
          id: 'msg-1',
          lexicalSupport: const {},
          rawLogit: 1.0,
          logitMin: 2.0,
        ),
        isFalse,
      );
    });

    test('without any support the evidence is rejected', () {
      expect(
        semanticEvidenceSupported(
          kind: RecallSourceKind.memory,
          id: 'mem-1',
          lexicalSupport: const {},
          rawLogit: null,
          logitMin: 2.0,
        ),
        isFalse,
      );
    });
  });
}
