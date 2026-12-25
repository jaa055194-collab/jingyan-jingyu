import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

void main() {
  PromptBudgetLimits limits(int input, [int? encoded = 8192]) =>
      PromptBudgetLimits(
        maxInputBytes: input,
        maxEncodedRequestBytes: encoded,
        model: 'm',
        maxTokens: 32,
      );

  group('packPromptBudget 真实 UTF-8 输入字节', () {
    test('4095 / 4096 / 4097：emoji 多字节按真实字节判定', () {
      // P0 = '你😀' * 585 + 'a' = 585 * 7 + 1 = 4096 UTF-8 字节。
      final p0 = '${'你😀' * 585}a';
      expect(utf8.encode(p0).length, 4096);

      List<PromptTurn> render(Set<String> selected) => <PromptTurn>[
        PromptTurn(role: 'user', content: p0),
      ];

      PromptPackResult run(int budget) => packPromptBudget(
        candidates: const <PromptCandidate>[],
        render: render,
        limits: limits(budget),
      );

      expect(run(4095), isA<PromptOverBudget>());
      expect(run(4096), isA<PromptPacked>());
      expect(run(4097), isA<PromptPacked>());
      final over = run(4095) as PromptOverBudget;
      expect(over.overlimit.reason, PromptOverlimitReason.inputBytes);
      expect(over.overlimit.requiredInputBytes, 4096);
      expect(over.overlimit.limits.maxInputBytes, 4095);
      expect(over.overlimit.toDetails()['reason'], 'prompt_input_over_limit');
    });

    test('编码请求字节含 JSON 转义开销，边界同样精确', () {
      final tricky = '"\\\n' * 200; // 引号/反斜杠/换行都要转义
      List<PromptTurn> renderTricky(Set<String> selected) => <PromptTurn>[
        PromptTurn(role: 'system', content: tricky),
      ];
      final turns = renderTricky(const <String>{});
      final encoded = encodedChatRequestBytes(
        model: 'm',
        turns: turns,
        maxTokens: 32,
      );
      expect(encoded, greaterThan(utf8.encode(tricky).length));
      PromptPackResult runEncoded(int? cap) => packPromptBudget(
        candidates: const <PromptCandidate>[],
        render: renderTricky,
        limits: limits(8192, cap),
      );
      expect(runEncoded(encoded), isA<PromptPacked>());
      final over = runEncoded(encoded - 1) as PromptOverBudget;
      expect(over.overlimit.reason, PromptOverlimitReason.encodedRequestBytes);
      expect(over.overlimit.requiredEncodedRequestBytes, encoded);
    });

    test('输入字节合规但转义后编码请求超限也明确报 P0 超限', () {
      final content = '"' * 6000; // input 6000，编码后约 12000
      List<PromptTurn> renderQuotes(Set<String> selected) => <PromptTurn>[
        PromptTurn(role: 'user', content: content),
      ];
      final result = packPromptBudget(
        candidates: const <PromptCandidate>[],
        render: renderQuotes,
        limits: limits(8192, 8192),
      );
      expect(result, isA<PromptOverBudget>());
      expect(
        (result as PromptOverBudget).overlimit.reason,
        PromptOverlimitReason.encodedRequestBytes,
      );
    });
  });

  group('packPromptBudget 优先级整项取舍', () {
    final texts = <String, String>{
      'p1': 'P1-当前合法事实',
      'p2a': 'P2-一组短样例',
      'p2b': 'P2-相关历史',
      'p3': 'P3-无关生活细节',
    };
    final candidates = <PromptCandidate>[
      const PromptCandidate(id: 'p1', priority: PromptPriority.p1),
      const PromptCandidate(id: 'p2a', priority: PromptPriority.p2),
      const PromptCandidate(id: 'p2b', priority: PromptPriority.p2),
      const PromptCandidate(id: 'p3', priority: PromptPriority.p3),
    ];
    const p0 = 'RULES+用户原话';
    List<PromptTurn> render(Set<String> selected) => <PromptTurn>[
      const PromptTurn(role: 'system', content: p0),
      for (final entry in texts.entries)
        if (selected.contains(entry.key))
          PromptTurn(role: 'user', content: texts[entry.key]!),
    ];

    PromptPacking? fit(int extra) {
      final base = promptInputBytes(render(const <String>{}));
      final result = packPromptBudget(
        candidates: candidates,
        render: render,
        limits: limits(base + extra),
      );
      return switch (result) {
        PromptPacked(:final packing) => packing,
        PromptOverBudget() => null,
      };
    }

    int sizeOf(String id) => utf8.encode(texts[id]!).length;

    test('预算只够 P1：P2/P3 整项丢弃，P0 完整', () {
      final packing = fit(sizeOf('p1'))!;
      expect(packing.selectedIds, {'p1'});
      expect(packing.droppedIds, ['p2a', 'p2b', 'p3']);
      expect(packing.turns, hasLength(2));
      expect(packing.turns.first.content, p0);
      expect(packing.turns.any((t) => t.content == texts['p1']), isTrue);
      expect(packing.inputBytes, promptInputBytes(packing.turns));
    });

    test('预算到 P2：P3 先丢，历史与样例按整项保留', () {
      final packing = fit(sizeOf('p1') + sizeOf('p2a') + sizeOf('p2b'))!;
      expect(packing.selectedIds, {'p1', 'p2a', 'p2b'});
      expect(packing.droppedIds, ['p3']);
    });

    test('全部装得下时不丢任何项，且与 render 全量一致', () {
      final packing = fit(1 << 20)!;
      expect(packing.selectedIds, {'p1', 'p2a', 'p2b', 'p3'});
      expect(packing.droppedIds, isEmpty);
      expect(packing.turns, hasLength(5));
    });

    test('高优先级项过大被整项丢弃后，低优先级小项仍可保留，不逐字截断', () {
      final big = '很长的证据' * 500;
      final localCandidates = <PromptCandidate>[
        PromptCandidate(id: 'big', priority: PromptPriority.p1),
        const PromptCandidate(id: 'small', priority: PromptPriority.p3),
      ];
      List<PromptTurn> renderLocal(Set<String> selected) => <PromptTurn>[
        const PromptTurn(role: 'system', content: 'P0'),
        if (selected.contains('big')) PromptTurn(role: 'user', content: big),
        if (selected.contains('small'))
          const PromptTurn(role: 'user', content: '小'),
      ];
      final result = packPromptBudget(
        candidates: localCandidates,
        render: renderLocal,
        limits: limits(64),
      );
      final packing = (result as PromptPacked).packing;
      expect(packing.selectedIds, {'small'});
      expect(packing.droppedIds, ['big']);
      expect(packing.turns.any((t) => t.content.contains('很长的证据')), isFalse);
    });

    test('重复候选 id 直接报错，避免静默错包', () {
      expect(
        () => packPromptBudget(
          candidates: const [
            PromptCandidate(id: 'x', priority: PromptPriority.p1),
            PromptCandidate(id: 'x', priority: PromptPriority.p2),
          ],
          render: (selected) => const <PromptTurn>[],
          limits: limits(64),
        ),
        throwsArgumentError,
      );
    });
  });
}
