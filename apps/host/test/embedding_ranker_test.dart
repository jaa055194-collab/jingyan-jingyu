/// Provider embedding 语义排序器（M05 embedding → M06 记忆检索消费者）。
///
/// 纯排序逻辑用假 embed 回调测试，不触网。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/memory/embedding_ranker.dart';
import 'package:test/test.dart';

final _ai = AiId.parse('profile');
const _owner = 'alice';

void main() {
  test(
    'orders candidates by cosine similarity and passes owner/AI context',
    () async {
      final calls = <({String owner, AiId ai, List<String> texts})>[];
      final ranker = EmbeddingMemoryRanker(
        embedTexts: ({required owner, required ai, required texts}) async {
          calls.add((owner: owner, ai: ai, texts: List<String>.of(texts)));
          // query 与第 2 个候选取向一致，第 1 个正交。
          return Ok<List<List<double>>>([
            [1, 0],
            [0, 1],
            [1, 0],
            [0.5, 0.5],
          ]);
        },
      );

      final order = await ranker.rank(_owner, _ai, '桂花', const [
        '猫',
        '桂花香',
        '混合',
      ]);

      expect(order, [1, 2, 0]);
      final call = calls.single;
      expect(call.owner, _owner);
      expect(call.ai, _ai);
      expect(call.texts, ['桂花', '猫', '桂花香', '混合']);
    },
  );

  test('bounds the number of embedded candidates', () async {
    final seen = <List<String>>[];
    final ranker = EmbeddingMemoryRanker(
      maxCandidates: 2,
      embedTexts: ({required owner, required ai, required texts}) async {
        seen.add(List<String>.of(texts));
        return Ok<List<List<double>>>([
          for (var i = 0; i < texts.length; i++) [1, 0],
        ]);
      },
    );
    final order = await ranker.rank(_owner, _ai, 'query', const [
      'a',
      'b',
      'c',
      'd',
    ]);
    expect(seen.single, ['query', 'a', 'b']);
    expect(order, [0, 1]);
  });

  test(
    'throws on empty query, transport failure and malformed vectors',
    () async {
      Future<Result<List<List<double>>>> ok(List<List<double>> vectors) async =>
          Ok<List<List<double>>>(vectors);

      final empty = EmbeddingMemoryRanker(
        embedTexts: ({required owner, required ai, required texts}) => ok([
          [1],
        ]),
      );
      expect(
        () => empty.rank(_owner, _ai, '   ', const ['a']),
        throwsA(isA<StateError>()),
      );

      final failing = EmbeddingMemoryRanker(
        embedTexts: ({required owner, required ai, required texts}) async =>
            err<List<List<double>>>(FailureCode.modelUnavailable, 'down'),
      );
      expect(
        () => failing.rank(_owner, _ai, 'q', const ['a']),
        throwsA(isA<StateError>()),
      );

      for (final vectors in <List<List<double>>>[
        <List<double>>[], // 数量不足
        [
          [1, 0],
          [1], // 维度不一致
        ],
        [
          [1, 0],
          [double.nan, 0],
        ],
        [
          [0, 0],
          [0, 0],
        ], // 零向量无法定义余弦
      ]) {
        final malformed = EmbeddingMemoryRanker(
          embedTexts: ({required owner, required ai, required texts}) =>
              ok(vectors),
        );
        expect(
          () => malformed.rank(_owner, _ai, 'q', const ['a']),
          throwsA(isA<StateError>()),
          reason: '$vectors',
        );
      }
    },
  );
}
