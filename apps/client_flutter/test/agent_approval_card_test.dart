import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_approval_card.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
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

  testWidgets('write approval shows the payload verbatim above the summary', (
    tester,
  ) async {
    final (_, _, request) = await _wireApproval(
      tester,
      toolName: 'send_message',
      preview: 'osmanthus secret body',
    );
    await _pump(tester, request);

    expect(find.text('即将发送的正文'), findsOneWidget);
    expect(find.text('osmanthus secret body'), findsOneWidget);
    // The existing body-free summary box stays exactly where it was.
    expect(find.text('参数摘要（已限长并脱敏）'), findsOneWidget);
    expect(find.textContaining('[provided]'), findsOneWidget);
  });

  testWidgets('each write tool carries its own preview label', (tester) async {
    for (final entry in const [
      ('send_message', '即将发送的正文'),
      ('create_scheduled_message', '即将发送的正文'),
      ('write_memory', '即将记住的内容'),
      ('publish_moment', '即将发布的动态'),
    ]) {
      final (_, _, request) = await _wireApproval(
        tester,
        toolName: entry.$1,
        preview: 'osmanthus secret body',
      );
      await _pump(tester, request);
      expect(find.text(entry.$2), findsOneWidget, reason: entry.$1);
      expect(find.text('osmanthus secret body'), findsOneWidget);
    }
  });

  testWidgets('a read-tier approval never shows a preview', (tester) async {
    final (_, _, request) = await _wireApproval(
      tester,
      toolName: 'read_messages',
      tier: 'read',
      preview: 'osmanthus secret body',
    );
    await _pump(tester, request);

    expect(find.text('osmanthus secret body'), findsNothing);
    expect(find.text('即将发送的正文'), findsNothing);
  });

  testWidgets('a truncated preview shows the truncation note', (tester) async {
    final (_, _, request) = await _wireApproval(
      tester,
      toolName: 'create_scheduled_message',
      preview: 'osmanthus secret body',
      previewTruncated: true,
    );
    await _pump(tester, request);

    expect(find.text('即将发送的正文'), findsOneWidget);
    expect(find.textContaining('截断'), findsOneWidget);
  });

  testWidgets('the preview survives approval_resolved', (tester) async {
    final (api, controller, _) = await _wireApproval(
      tester,
      toolName: 'send_message',
      preview: 'osmanthus secret body',
    );
    api.stream.add(
      AgentRunEvent.fromJson({
        'seq': 2,
        'type': 'approval_resolved',
        'runId': 'run-1',
        'at': '2026-12-11T10:00:30Z',
        'approvalId': 'approval-1',
        'callId': 'call-1',
        'decision': 'once',
        'reason': 'user',
      }),
    );
    await tester.pump();
    await tester.pump();
    await _pump(tester, controller.approvals.single);

    expect(find.text('已处理：允许一次'), findsOneWidget);
    expect(find.text('osmanthus secret body'), findsOneWidget);
    expect(find.text('即将发送的正文'), findsOneWidget);
  });

  testWidgets('a malformed preview drops the preview and keeps the card', (
    tester,
  ) async {
    final (api, controller, request) = await _wireApproval(
      tester,
      toolName: 'send_message',
      preview: 42,
      previewTruncated: 'yes',
    );
    await _pump(tester, request);

    expect(controller.approvals, hasLength(1));
    expect(find.text('即将发送的正文'), findsNothing);
    // The stream keeps working after the malformed payload.
    api.stream.add(
      AgentRunEvent.fromJson({
        'seq': 2,
        'type': 'text_delta',
        'runId': 'run-1',
        'at': '2026-12-11T10:00:05Z',
        'delta': 'after',
      }),
    );
    await tester.pump();
    expect(controller.entries, isNotEmpty);
  });
}

final class _PreviewApi implements AgentRunsApi {
  final stream = StreamController<AgentRunEvent>.broadcast();

  @override
  Future<AgentRunState> getRun(String runId) async =>
      AgentRunState(runId: runId, status: AgentRunStatus.running, lastSeq: 0);

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) =>
      stream.stream;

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

/// Drives the real parser and controller with one host-shaped
/// approval_requested event, so the card renders exactly what the wire carried.
Future<(_PreviewApi, AgentRunController, AgentApprovalRequest)> _wireApproval(
  WidgetTester tester, {
  required String toolName,
  String tier = 'write',
  Object? preview,
  Object? previewTruncated = false,
  String summary = '{"conversationId":"conv-1","text":"[provided]"}',
}) async {
  final api = _PreviewApi();
  final controller = AgentRunController(
    api: api,
    clock: () => DateTime.utc(2026, 12, 11, 10, 1),
  );
  addTearDown(controller.dispose);
  addTearDown(api.stream.close);
  await controller.watch('run-1');
  api.stream.add(
    AgentRunEvent.fromJson({
      'seq': 1,
      'type': 'approval_requested',
      'runId': 'run-1',
      'at': '2026-12-11T10:00:04Z',
      'approvalId': 'approval-1',
      'callId': 'call-1',
      'toolName': toolName,
      'tier': tier,
      'argumentsSummary': summary,
      'expiresAt': '2026-12-11T10:02:00Z',
      'preview': ?preview,
      'previewTruncated': ?previewTruncated,
    }),
  );
  await tester.pump();
  await tester.pump();
  return (api, controller, controller.approvals.single);
}
