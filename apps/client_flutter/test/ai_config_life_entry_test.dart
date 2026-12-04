import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pump(
  WidgetTester tester, {
  void Function(String profileId, String aiLabel)? onOpenLife,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AiConfigEditor(
        ownedAiAccountIds: const ['ai-one'],
        resolveProfileId: (_) async => 'profile-a',
        onOpenLife: onOpenLife,
      ),
    ),
  );
  // 解析档案是异步的；固定 pump 避免依赖常驻动画是否结束。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  testWidgets('life entry opens with the resolved profile id and label', (
    tester,
  ) async {
    (String, String)? opened;
    await _pump(
      tester,
      onOpenLife: (profileId, aiLabel) => opened = (profileId, aiLabel),
    );
    final entry = find.byKey(const Key('open-ai-life'));
    // The entry may now sit below the initial lazy viewport; reveal it first.
    await tester.scrollUntilVisible(
      entry,
      240,
      scrollable: find.byType(Scrollable).first,
    );
    expect(entry, findsOneWidget);
    await tester.ensureVisible(entry);
    await tester.pump();
    expect(find.text('她的生活'), findsOneWidget);
    await tester.tap(entry);
    await tester.pump();
    expect(opened, ('profile-a', 'profile-a'));
  });

  testWidgets('life entry stays hidden without an injected callback', (
    tester,
  ) async {
    await _pump(tester);
    expect(find.byKey(const Key('open-ai-life')), findsNothing);
  });
}
