import 'dart:convert';

import 'package:client_flutter/features/ai_config/persona_card_import.dart';
import 'package:client_flutter/features/ai_config/persona_v2_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> sample(int index) => {
  'user': '用户第 $index 句',
  'ai': '她第 $index 句',
};

Map<String, Object?> v2Json({String policy = 'judge'}) => {
  'version': 2,
  'voice': {
    'samples': [for (var i = 0; i < 5; i++) sample(i)],
    'habits': ['句尾常带“嗯”'],
    'avoid': ['作为一个 AI'],
  },
  'life': {
    'routine': '07:30–08:30 起床',
    'hobbies': [
      {'name': '养多肉', 'unit': '株'},
    ],
    'places': ['楼下的咖啡馆'],
    'small_things': ['楼下的猫又来了'],
  },
  'proactive': {
    'closeness': 3,
    'remember_when': ['下雨天'],
  },
  'reply': {'policy': policy, 'force_after_skips': true},
};

Map<String, Object?> legacyJson() => {
  'format': personaCardFormat,
  'p0': {'name': 'Nora'},
  'p1': {'style': 'warm'},
  'p2': {'mood': 'calm'},
};

String v2OnlyJson() => jsonEncode({'v2': v2Json()});

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pump(
  WidgetTester tester, {
  String? initialJson,
  Future<String?> Function()? load,
  Future<void> Function(String json)? save,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: PersonaV2Card(
            initialJson: initialJson ?? (load == null ? v2OnlyJson() : null),
            load: load,
            save: save,
            aiLabel: '示例 A',
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows v2 fields and saves the edited card after confirmation', (
    tester,
  ) async {
    String? saved;
    await _pump(tester, save: (json) async => saved = json);
    expect(find.textContaining('v2 示例 5 段'), findsWidgets);
    expect(find.byKey(const Key('persona-v2-sample-0-user')), findsOneWidget);
    expect(
      tester.widget<TextField>(_key('persona-v2-habits')).controller!.text,
      '句尾常带“嗯”',
    );
    expect(
      tester.widget<TextField>(_key('persona-v2-hobbies')).controller!.text,
      '养多肉=株',
    );

    await tester.enterText(_key('persona-v2-sample-0-user'), '改过的第一句');
    await tester.pump();
    await _tap(tester, 'persona-v2-save');
    expect(find.text('确认保存人格卡 v2？旧版三层会原样保留。'), findsOneWidget);
    expect(saved, isNull);
    await _tap(tester, 'persona-v2-confirm');
    expect(saved, isNotNull);
    final decoded = jsonDecode(saved!) as Map<String, Object?>;
    final v2 = decoded['v2']! as Map<String, Object?>;
    final samples = (v2['voice']! as Map<String, Object?>)['samples']! as List;
    expect((samples.first as Map)['user'], '改过的第一句');
    expect(find.textContaining('人格卡 v2 已提交保存'), findsOneWidget);
  });

  testWidgets('imports v2 JSON and keeps old card import working', (
    tester,
  ) async {
    await _pump(tester);
    await _tap(tester, 'persona-v2-import');
    await tester.enterText(_key('persona-v2-json-input'), v2OnlyJson());
    await _tap(tester, 'persona-v2-import-apply');
    expect(find.textContaining('已导入'), findsOneWidget);

    await _tap(tester, 'persona-v2-import');
    await tester.enterText(
      _key('persona-v2-json-input'),
      jsonEncode(legacyJson()),
    );
    await _tap(tester, 'persona-v2-import-apply');
    expect(find.textContaining('旧版人格卡，无 v2'), findsOneWidget);
    expect(find.byKey(const Key('persona-v2-enable')), findsOneWidget);
  });

  testWidgets('old card can enable v2 editing without being rewritten', (
    tester,
  ) async {
    await _pump(tester, initialJson: jsonEncode(legacyJson()));
    expect(find.textContaining('旧版三层'), findsWidgets);
    expect(find.byKey(const Key('persona-v2-sample-0-user')), findsNothing);
    await _tap(tester, 'persona-v2-enable');
    expect(find.byKey(const Key('persona-v2-sample-0-user')), findsNothing);
    await _tap(tester, 'persona-v2-sample-add');
    expect(find.byKey(const Key('persona-v2-sample-0-user')), findsOneWidget);
  });

  testWidgets('invalid JSON import reports a Chinese error without content', (
    tester,
  ) async {
    await _pump(tester);
    await _tap(tester, 'persona-v2-import');
    await tester.enterText(
      _key('persona-v2-json-input'),
      '{"v2":{"version":2,"voice":{"samples":[]}}} secret-sentinel',
    );
    await _tap(tester, 'persona-v2-import-apply');
    expect(find.textContaining('导入失败'), findsOneWidget);
    final error = tester.widget<Text>(_key('persona-v2-error'));
    expect(error.data, isNot(contains('secret-sentinel')));
  });

  testWidgets('without a save callback it only generates JSON', (tester) async {
    await _pump(tester);
    await _tap(tester, 'persona-v2-save');
    expect(find.textContaining('确认生成完整 JSON'), findsOneWidget);
    await _tap(tester, 'persona-v2-confirm');
    expect(find.textContaining('宿主保存接口未接入'), findsOneWidget);
    expect(_key('persona-v2-json-input'), findsOneWidget);
  });

  testWidgets('sample count outside 5-20 blocks save with a clear reason', (
    tester,
  ) async {
    await _pump(
      tester,
      initialJson: jsonEncode({
        'v2': {
          'version': 2,
          'reply': {'policy': 'judge', 'force_after_skips': true},
        },
      }),
    );
    expect(find.textContaining('示例对话'), findsWidgets);
    await _tap(tester, 'persona-v2-save');
    await _tap(tester, 'persona-v2-confirm');
    expect(find.textContaining('示例对话需 5–20 段'), findsOneWidget);
  });

  testWidgets('host card with multi-line legacy values loads, not fails', (
    tester,
  ) async {
    // The host accepts line breaks in layer values; the card must read such a
    // stored persona instead of reporting "读取失败".
    final hostCard = jsonEncode({
      'p0': {'name': '米粒'},
      'p1': {'style': '短句'},
      'p2': {'mood': '今天有点累\n想早点睡'},
      'v2': v2Json(),
    });
    await _pump(tester, load: () async => hostCard);
    expect(find.byKey(const Key('persona-v2-error')), findsNothing);
    expect(find.textContaining('已读取人格卡'), findsOneWidget);
    expect(find.textContaining('旧版三层 P0 1 项'), findsWidgets);
    expect(find.byKey(const Key('persona-v2-sample-0-user')), findsOneWidget);

    await _tap(tester, 'persona-v2-json');
    expect(
      tester.widget<TextField>(_key('persona-v2-json-input')).controller!.text,
      contains('想早点睡'),
    );
  });

  testWidgets('host read failure still shows the honest error', (tester) async {
    await _pump(tester, load: () async => throw StateError('offline'));
    expect(
      find.textContaining('人格卡读取失败或响应无法验证'),
      findsOneWidget,
    );
  });
}
