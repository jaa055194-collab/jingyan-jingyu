import 'package:client_flutter/app/android_private_ai_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// The Android direct-chat persona prompt must stay byte-identical for legacy
/// cards, and add only the v2 voice block when a persona card carries one.
void main() {
  const layers = {
    'p0': {'name': '示例角色', 'role': '示例用途'},
    'p1': {'style': '示例表达风格'},
    'p2': {'mood': '示例情绪'},
  };
  const legacy =
      'P0 核心：name=示例角色；role=示例用途\n'
      'P1 风格：style=示例表达风格\n'
      'P2 情绪：mood=示例情绪';

  PersonaVoiceV2 voice() => PersonaVoiceV2(
    samples: [
      for (var i = 1; i <= 5; i++)
        PersonaVoiceSample.fromJson({'user': '示例问句$i', 'ai': '示例回答$i'}),
    ],
    habits: const ['句尾偶尔带“嗯”', '喜欢用短句'],
    avoid: const ['不说“作为 AI”', '不用列表回答'],
  );

  group('privateAiPersonaPrompt', () {
    test('旧卡（v2 == null）与历史实现逐字节一致', () {
      expect(privateAiPersonaPrompt(layers, null), legacy);
    });

    test('v2 只有 reply、没有 voice 时仍用旧版三行文本', () {
      final v2 = PersonaCardV2(reply: const PersonaReplyV2());
      expect(privateAiPersonaPrompt(layers, v2), legacy);
    });

    test('v2 voice 存在时只拼人格三层 + voice，并用 always 语义', () {
      final text = privateAiPersonaPrompt(
        layers,
        PersonaCardV2(voice: voice()),
      );
      expect(text, isNot(legacy));
      // 中性引擎规则在提示最前，随后是人格三层。
      expect(text, startsWith('你是用户本人的 AI 伙伴。'));
      expect(text, contains('【人格设定】'));
      for (final entry in layers['p0']!.entries) {
        expect(text, contains('- ${entry.key}：${entry.value}'));
      }
      expect(text, contains('【说话习惯】'));
      expect(text, contains('- 句尾偶尔带“嗯”'));
      expect(text, contains('【绝不要说的话】'));
      expect(text, contains('- 不说“作为 AI”'));
      expect(text, contains('【示例对话】'));
      expect(text, contains('你：示例问句1'));
      expect(text, contains('她：示例回答1'));
      expect(text, contains('你：示例问句5'));
      // 直连固定每句都回；不把 judge/预判语义带进提示。
      expect(text, contains('每句都回'));
      expect(text, isNot(contains('自己判断')));
      // 直连不拼 life/proactive（它们由宿主侧驱动）。
      expect(text, isNot(contains('【她的生活】')));
      expect(text, isNot(contains('【主动联系与黏人程度】')));
      // 示例对话在习惯/避免之后，保持共享拼装器顺序。
      expect(
        text.indexOf('【示例对话】'),
        greaterThan(text.indexOf('【绝不要说的话】')),
      );
    });

    test('同一输入重复拼装稳定，可直接落盘复用', () {
      final v2 = PersonaCardV2(voice: voice());
      final first = privateAiPersonaPrompt(layers, v2);
      final second = privateAiPersonaPrompt(layers, v2);
      expect(first, second);
      // 存盘前控制器还有 48 KiB 的 personaText 上限，样例文本远低于它。
      expect(first.codeUnits.length, lessThan(48 * 1024));
    });
  });
}