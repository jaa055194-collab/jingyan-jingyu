import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

final class _ClosedRunApi implements AgentRunsApi {
  @override
  Future<AgentRunState> getRun(String runId) async =>
      AgentRunState(runId: runId, status: AgentRunStatus.completed, lastSeq: 0);

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) =>
      const Stream.empty();

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {}

  @override
  Future<void> cancelRun(String runId) async {}

  @override
  Future<void> steer(String runId, String text) async {}
}

TestShellModel _model({bool group = false}) {
  final model = TestShellModel()
    ..online = true
    ..connectedAccountId = 'alice'
    ..selectedConversationId = group ? 'group-1' : 'direct-ai'
    ..conversations = [
      ShellConversation(
        id: group ? 'group-1' : 'direct-ai',
        title: group ? '群聊' : '小鲸',
        kind: group ? 'group' : 'direct',
      ),
    ]
    ..messages = const [ShellMessage(id: 'm-1', text: '你好')];
  return model;
}

Future<void> _pump(
  WidgetTester tester,
  TestShellModel model,
  AgentRunController controller, {
  bool enabled = true,
}) async {
  await controller.watch('run-1');
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatPane(
          model: model,
          agentRun: controller,
          agentModeEnabled: (_) => enabled,
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('chat is unchanged when the conversation Agent switch is off', (
    tester,
  ) async {
    final controller = AgentRunController(api: _ClosedRunApi());
    addTearDown(controller.dispose);
    await _pump(tester, _model(), controller, enabled: false);
    expect(find.byKey(const Key('agent-run-timeline')), findsNothing);
    expect(find.byKey(const Key('composer')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('private direct chat shows timeline only when enabled', (
    tester,
  ) async {
    final controller = AgentRunController(api: _ClosedRunApi());
    addTearDown(controller.dispose);
    await _pump(tester, _model(), controller);
    expect(find.byKey(const Key('agent-run-timeline')), findsOneWidget);
    expect(find.text('运行已完成'), findsOneWidget);
  });

  testWidgets('group chat never renders the complete-Agent timeline', (
    tester,
  ) async {
    final controller = AgentRunController(api: _ClosedRunApi());
    addTearDown(controller.dispose);
    await _pump(tester, _model(group: true), controller);
    expect(find.byKey(const Key('agent-run-timeline')), findsNothing);
  });
}
