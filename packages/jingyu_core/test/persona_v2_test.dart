import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

void main() {
  Map<String, Object?> fullV2({
    int sampleCount = 5,
    Map<String, Object?>? reply,
  }) => {
    'version': 2,
    'voice': {
      'samples': [
        for (var i = 0; i < sampleCount; i++)
          {'user': '你第$i句', 'ai': '她第$i句'},
      ],
      'habits': ['句尾爱用“呀”', '一般两三句'],
      'avoid': ['作为一个 AI'],
    },
    'life': {
      'routine': '七点起，十一点睡',
      'hobbies': [
        {'name': '养多肉', 'unit': '株'},
      ],
      'places': ['家', '街区'],
      'small_things': ['楼下的猫又来了'],
    },
    'proactive': {
      'closeness': 4,
      'remember_when': ['你考试结束那天'],
    },
    'reply': reply ?? {'policy': 'judge', 'force_after_skips': true},
  };

  group('PersonaCardV2 解析与校验', () {
    test('完整 v2 往返一致，示例对话 5 对', () {
      final v2 = PersonaCardV2.fromJson(fullV2());
      expect(v2.version, 2);
      expect(v2.voice!.samples, hasLength(5));
      expect(v2.voice!.samples.first.user, '你第0句');
      expect(v2.voice!.habits, ['句尾爱用“呀”', '一般两三句']);
      expect(v2.voice!.avoid, ['作为一个 AI']);
      expect(v2.life!.hobbies.single.unit, '株');
      expect(v2.proactive!.closeness, 4);
      expect(v2.reply.policy, ReplyPolicy.judge);
      expect(v2.reply.forceAfterSkips, isTrue);
      expect(PersonaCardV2.fromJson(v2.toJson()), v2);
      expect(v2.sameContent(PersonaCardV2.fromJson(v2.toJson())), isTrue);
    });

    test('回不回策略默认 judge + 连续略过强制回，只写 reply 也合法', () {
      final v2 = PersonaCardV2.fromJson({
        'version': 2,
        'proactive': {'closeness': 3},
      });
      expect(v2.reply.policy, ReplyPolicy.judge);
      expect(v2.reply.forceAfterSkips, isTrue);
      final parsed = PersonaCardV2.fromJson({
        'version': 2,
        'reply': {'policy': 'always', 'force_after_skips': false},
      });
      expect(parsed.reply.policy, ReplyPolicy.always);
      expect(parsed.reply.forceAfterSkips, isFalse);
      expect(PersonaCardV2.fromJson({...fullV2()}).reply.policy,
          ReplyPolicy.judge);
      // 未写 reply 的 v2 仍然给出默认 judge/true。
      final noReply = Map<String, Object?>.from(fullV2())..remove('reply');
      expect(PersonaCardV2.fromJson(noReply).reply.policy, ReplyPolicy.judge);
      // reply 出现时 policy 必填；空对象不是“默认值”。
      expect(
        () => PersonaCardV2.fromJson({'version': 2, 'reply': {}}),
        throwsFormatException,
      );
    });

    test('示例对话数量必须 5–20 对', () {
      expect(
        () => PersonaCardV2.fromJson(fullV2(sampleCount: 4)),
        throwsFormatException,
      );
      expect(
        () => PersonaCardV2.fromJson(fullV2(sampleCount: 21)),
        throwsFormatException,
      );
      expect(PersonaCardV2.fromJson(fullV2(sampleCount: 20)).voice!.samples,
          hasLength(20));
    });

    test('严格拒绝未知字段、错误类型、越界与空值', () {
      final cases = <Map<String, Object?>>[
        {'version': 1, 'reply': {}},
        {'version': 2},
        {
          'version': 2,
          'reply': {'policy': 'sometimes'},
        },
        {
          'version': 2,
          'reply': {'policy': 'judge', 'force_after_skips': 'yes'},
        },
        {
          'version': 2,
          'proactive': {'closeness': 0},
        },
        {
          'version': 2,
          'proactive': {'closeness': 6},
        },
        {
          'version': 2,
          'proactive': {'closeness': 3.0},
        },
        {
          'version': 2,
          'voice': {
            'samples': [
              for (var i = 0; i < 5; i++) {'user': 'u', 'ai': 'a'},
            ],
            'habits': 'not-a-list',
          },
        },
        {
          'version': 2,
          'voice': {
            'samples': [
              for (var i = 0; i < 5; i++) {'user': 'u', 'ai': 'a'},
            ],
          },
          'unknown': true,
        },
        {
          'version': 2,
          'reply': {'policy': 'judge'},
          'extras': [],
        },
        {
          'version': 2,
          'life': {'routine': 'ok', 'hobbies': [{'name': 'x'}]},
        },
      ];
      for (final bad in cases) {
        expect(
          () => PersonaCardV2.fromJson(bad),
          throwsFormatException,
          reason: jsonEncode(bad),
        );
      }
    });

    test('单值超过 2000 码点、控制字符与空字符串被拒绝', () {
      final long = '啊' * 2001;
      for (final bad in <Map<String, Object?>>[
        {
          'version': 2,
          'life': {'routine': long},
        },
        {
          'version': 2,
          'life': {'routine': 'ok\nnext'},
        },
        {
          'version': 2,
          'life': {'routine': '   '},
        },
        {
          'version': 2,
          'voice': {
            'samples': [
              ...List.generate(4, (_) => {'user': 'u', 'ai': 'a'}),
              {'user': 'u', 'ai': long},
            ],
          },
        },
      ]) {
        expect(
          () => PersonaCardV2.fromJson(bad),
          throwsFormatException,
        );
      }
    });
  });

  group('PersonaCardDocument 整卡兼容与导入校验', () {
    Map<String, Object?> legacyCard() => {
      'p0': {'name': 'Nora', 'role': '伴侣'},
      'p1': {'style': 'warm'},
      'p2': {'mood': 'calm'},
    };

    test('旧卡（无 v2）照常解析，导出保持三键', () {
      final card = PersonaCardDocument.fromJson(legacyCard());
      expect(card.v2, isNull);
      expect(card.toJson().keys, ['p0', 'p1', 'p2']);
    });

    test('v2 卡解析、导出与 decode 往返一致', () {
      final card = PersonaCardDocument.fromJson({
        ...legacyCard(),
        'v2': fullV2(),
      });
      expect(card.v2!.voice!.samples, hasLength(5));
      final bytes = utf8.encode(jsonEncode(card.toJson()));
      final again = PersonaCardDocument.decode(bytes);
      expect(jsonEncode(again.toJson()), jsonEncode(card.toJson()));
    });

    test('拒绝缺层、空层、超 32 项、控制字符、超大整卡与非法字节', () {
      expect(
        () => PersonaCardDocument.fromJson({'p0': {'a': 'b'}}),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.fromJson({...legacyCard(), 'p1': {}}),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.fromJson({
          ...legacyCard(),
          'p1': {for (var i = 0; i < 33; i++) 'k$i': 'v'},
        }),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.fromJson({
          ...legacyCard(),
          'p1': {'bad': 'a\nb'},
        }),
        throwsFormatException,
      );
      final huge = {
        ...legacyCard(),
        'p2': {'blob': '啊' * 2000},
      };
      // 单层合法（2000 码点），但整卡仍小于 64 KiB；用重复层把整卡推过上限。
      final oversized = {
        'p0': {for (var i = 0; i < 20; i++) 'k$i': '啊' * 2000},
        'p1': {for (var i = 0; i < 20; i++) 'k$i': '啊' * 2000},
        'p2': {for (var i = 0; i < 20; i++) 'k$i': '啊' * 2000},
        'v2': fullV2(),
      };
      expect(
        () => PersonaCardDocument.fromJson(oversized),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.decode(utf8.encode(jsonEncode(huge))),
        returnsNormally,
      );
      expect(
        () => PersonaCardDocument.decode(
          utf8.encode(jsonEncode(oversized)),
        ),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.decode([0xef, 0xbb, 0xbf, 0x7b, 0x7d]),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.decode([0xff, 0xfe, 0x00]),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.decode(List.filled(65 * 1024, 0x20)),
        throwsFormatException,
      );
      expect(
        () => PersonaCardDocument.fromJson({...legacyCard(), 'v2': {'version': 1}}),
        throwsFormatException,
      );
    });
  });

  group('PersonaPromptAssembler 不变前缀顺序', () {
    final layers = {
      'p0': {'name': 'Nora'},
      'p1': {'style': 'warm'},
      'p2': {'mood': 'calm'},
    };
    final v2 = PersonaCardV2.fromJson(fullV2());

    test('引擎规则 → 人格卡 → habits/avoid → 示例对话', () {
      const engine = 'ENGINE-RULES 不要扮演客服。JSON 与样例由引擎模板提供。';
      final text = const PersonaPromptAssembler().assemble(
        engineRules: engine,
        layers: layers,
        v2: v2,
      );
      final engineAt = text.indexOf(engine);
      final personaAt = text.indexOf('【人格设定】');
      final nameAt = text.indexOf('Nora');
      final habitsAt = text.indexOf('【说话习惯】');
      final avoidAt = text.indexOf('【绝不要说的话】');
      final samplesAt = text.indexOf('【示例对话】');
      expect(engineAt, 0);
      expect(personaAt, greaterThan(engineAt));
      expect(nameAt, greaterThan(personaAt));
      expect(habitsAt, greaterThan(nameAt));
      expect(avoidAt, greaterThan(habitsAt));
      expect(samplesAt, greaterThan(avoidAt));
      expect(text.indexOf('你第0句'), greaterThan(samplesAt));
      expect(text.indexOf('她第0句'), greaterThan(text.indexOf('你第0句')));
      expect(text.contains('养多肉（株）'), isTrue);
      expect(text.contains('黏人程度'), isTrue);
    });

    test('旧卡无 v2 时仍输出人格三层与引擎规则', () {
      final text = const PersonaPromptAssembler().assemble(
        engineRules: 'RULES',
        layers: layers,
      );
      expect(text.startsWith('RULES'), isTrue);
      expect(text.contains('Nora'), isTrue);
      expect(text.contains('【示例对话】'), isFalse);
    });

    test('PR-2C-3：预算到 P2 时保留一组短样例，整项裁生活细节与额外样例', () {
      const engine = 'RULES';
      final cardWithShortSamples = PersonaCardV2.fromJson({
        ...fullV2(),
        'voice': {
          'samples': [
            for (var i = 0; i < 5; i++) {'user': 'u$i', 'ai': 'a$i'},
          ],
        },
      });
      final plan = buildAssembledPersonaPrompt(
        engineRules: engine,
        p0: layers['p0']!,
        p1: layers['p1']!,
        p2: layers['p2']!,
        v2: cardWithShortSamples,
      );
      Set<String> ids(Iterable<PromptPriority> priorities) => <String>{
        for (final candidate in plan.candidates)
          if (priorities.contains(candidate.priority)) candidate.id,
      };
      final assembler = const PersonaPromptAssembler();
      // All P0..P2 content fits exactly (reserved sample is considered first
      // inside P2): one short sample group is retained and every P3 item
      // (extra samples, life details) is dropped whole — never truncated.
      final p2Budget = utf8.encode(
        plan.render(ids(const {
          PromptPriority.p0,
          PromptPriority.p1,
          PromptPriority.p2,
        })),
      ).length;
      final bounded = assembler.assembleBounded(
        engineRules: engine,
        layers: layers,
        v2: cardWithShortSamples,
        maxBytes: p2Budget,
      );
      expect(bounded.samplesIncluded, isTrue);
      expect(bounded.text, contains('u0'));
      expect(bounded.text, contains('a0'));
      expect(bounded.text, isNot(contains('u1')));
      expect(bounded.text, isNot(contains('养多肉（株）')));
      expect(utf8.encode(bounded.text).length, p2Budget);
      // Extreme degradation: even the reserved sample no longer fits. P0
      // (identity + boundaries) stays complete; smaller P2 preferences may
      // still fit; no engineRules-only fallback ever happens.
      final sample0Budget = utf8.encode(
        plan.render({
          ...ids(const {PromptPriority.p0}),
          'persona.voice.sample.0',
        }),
      ).length;
      final minimal = assembler.assembleBounded(
        engineRules: engine,
        layers: layers,
        v2: cardWithShortSamples,
        maxBytes: sample0Budget - 1,
      );
      expect(minimal.samplesIncluded, isFalse);
      expect(minimal.text, contains('Nora'));
      expect(minimal.text.contains('【示例对话】'), isFalse);
      expect(minimal.text, contains('warm'));
      expect(utf8.encode(minimal.text).length, lessThan(sample0Budget));
    });

    test('PR-2C-3：P0 完整保留；P0 超限明确抛出，不再只剩 engineRules', () {
      const engine = 'RULES';
      final plan = buildAssembledPersonaPrompt(
        engineRules: engine,
        p0: layers['p0']!,
        p1: layers['p1']!,
        p2: layers['p2']!,
        v2: v2,
      );
      final p0Bytes = utf8
          .encode(
            plan.render(<String>{
              for (final candidate in plan.candidates)
                if (candidate.priority == PromptPriority.p0) candidate.id,
            }),
          )
          .length;
      final p0Only = const PersonaPromptAssembler().assembleBounded(
        engineRules: engine,
        layers: layers,
        v2: v2,
        maxBytes: p0Bytes,
      );
      expect(p0Only.text, contains('Nora'));
      expect(p0Only.text, contains('作为一个 AI'));
      expect(p0Only.text, isNot(contains('warm')));
      expect(p0Only.text, isNot(contains('calm')));
      expect(p0Only.samplesIncluded, isFalse);
      expect(
        () => const PersonaPromptAssembler().assembleBounded(
          engineRules: engine,
          layers: layers,
          v2: v2,
          maxBytes: p0Bytes - 1,
        ),
        throwsA(isA<PromptBudgetExceeded>()),
      );
      expect(
        () => const PersonaPromptAssembler().assembleBounded(
          engineRules: engine,
          layers: layers,
          v2: v2,
          maxBytes: 0,
        ),
        throwsA(isA<PromptBudgetExceeded>()),
      );
    });

    test('PR-2C-3：预算充足时与 assemble 输出逐字节一致', () {
      const engine = 'RULES';
      final full = const PersonaPromptAssembler().assemble(
        engineRules: engine,
        layers: layers,
        v2: v2,
      );
      final bounded = const PersonaPromptAssembler().assembleBounded(
        engineRules: engine,
        layers: layers,
        v2: v2,
        maxBytes: utf8.encode(full).length,
      );
      expect(bounded.text, full);
      expect(bounded.samplesIncluded, isTrue);
      expect(() => const PersonaPromptAssembler().assemble(
        engineRules: '  ',
        layers: layers,
      ), throwsFormatException);
    });
  });
}