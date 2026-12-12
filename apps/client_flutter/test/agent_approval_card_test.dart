import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_approval_card.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

AgentApprovalRequest _request(AgentToolTier tier) => AgentApprovalRequest(
  approvalId: 'approval-1',
  toolCallId: 'call-1',
  toolName: switch (tier) {
    AgentToolTier.read => 'file.read',
    AgentToolTier.execute => 'bash',
    _ => 'file.write',
  },
  tier: tier,
  argumentsSummary: 'path=note.txt\napi_key=unit-test-secret',
  reason: '需要读取今天的安排',
  expiresAt: DateTime.utc(2026, 12, 11, 10, 2),
);

Future<void> _pump(
  WidgetTester tester,
  AgentApprovalRequest request, {
  void Function(AgentApprovalDecision)? onDecision,
  VoidCallback? onDenyAndStop,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: SingleChildScrollView(
          child: AgentApprovalCard(
            request: request,
            now: DateTime.utc(2026, 12, 11, 10, 1),
            onDecision: onDecision ?? (_) {},
            onDenyAndStop: onDenyAndStop ?? () {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('read approval exposes all four explicit decisions', (
    tester,
  ) async {
    final decisions = <AgentApprovalDecision>[];
    var stopped = false;
    await _pump(
      tester,
      _request(AgentToolTier.read),
      onDecision: decisions.add,
      onDenyAndStop: () => stopped = true,
    );

    expect(find.text('file.read'), findsOneWidget);
    expect(find.text('读取'), findsOneWidget);
    expect(find.textContaining('需要读取今天的安排'), findsOneWidget);
    expect(find.textContaining('已隐藏'), findsOneWidget);
    expect(find.textContaining('unit-test-secret'), findsNothing);
    for (final label in ['允许一次', '本会话允许', '拒绝', '拒绝并停止']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }

    await tester.tap(find.text('本会话允许'));
    expect(decisions, [AgentApprovalDecision.always]);
    await tester.tap(find.text('拒绝并停止'));
    expect(stopped, isTrue);
  });

  for (final tier in [
    AgentToolTier.write,
    AgentToolTier.external,
    AgentToolTier.execute,
  ]) {
    testWidgets('${tier.name} approval never offers session allow', (
      tester,
    ) async {
      await _pump(tester, _request(tier));
      expect(find.text('允许一次'), findsOneWidget);
      expect(find.text('本会话允许'), findsNothing);
      expect(find.text('拒绝'), findsOneWidget);
      expect(find.text('拒绝并停止'), findsOneWidget);
    });
  }

  testWidgets('execute approval renders its tier and can be decided', (
    tester,
  ) async {
    final decisions = <AgentApprovalDecision>[];
    var stopped = false;
    await _pump(
      tester,
      _request(AgentToolTier.execute),
      onDecision: decisions.add,
      onDenyAndStop: () => stopped = true,
    );

    expect(find.text('命令行'), findsOneWidget);
    expect(find.textContaining('写入、外部与命令行'), findsOneWidget);

    await tester.tap(find.text('允许一次'));
    expect(decisions, [AgentApprovalDecision.once]);
    await tester.tap(find.text('拒绝并停止'));
    expect(stopped, isTrue);
  });

  testWidgets('expired approval is denied by timeout and has no actions', (
    tester,
  ) async {
    var called = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: AgentApprovalCard(
            request: _request(AgentToolTier.read),
            now: DateTime.utc(2026, 12, 11, 10, 2),
            onDecision: (_) => called = true,
            onDenyAndStop: () => called = true,
          ),
        ),
      ),
    );

    expect(find.text('已过期，宿主已按超时拒绝；工具未执行。'), findsOneWidget);
    expect(find.textContaining('超时拒绝'), findsOneWidget);
    expect(find.text('允许一次'), findsNothing);
    expect(find.text('本会话允许'), findsNothing);
    expect(find.text('拒绝'), findsNothing);
    expect(find.text('拒绝并停止'), findsNothing);
    expect(called, isFalse);
  });
}
