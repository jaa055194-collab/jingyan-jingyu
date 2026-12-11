import 'package:client_flutter/features/plugins/agent_tool_confirmation_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('逐次确认弹层只显示工具名，取消与允许都有明确结果', (tester) async {
    bool? decision;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                decision = await showAgentToolConfirmation(
                  context,
                  'agent.echo',
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('允许调用工具？'), findsOneWidget);
    expect(find.textContaining('agent.echo'), findsOneWidget);
    expect(find.textContaining('仅本次'), findsOneWidget);
    expect(find.byKey(const Key('agent-tool-confirm-allow')), findsOneWidget);
    expect(find.byKey(const Key('agent-tool-confirm-deny')), findsOneWidget);

    await tester.tap(find.byKey(const Key('agent-tool-confirm-deny')));
    await tester.pumpAndSettle();
    expect(decision, isFalse);

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('agent-tool-confirm-allow')));
    await tester.pumpAndSettle();
    expect(decision, isTrue);
  });
}
