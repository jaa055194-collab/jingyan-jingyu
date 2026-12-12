import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/agent/agent_run_timeline.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _TimelineApi implements AgentRunsApi {
  final stream = StreamController<AgentRunEvent>.broadcast();
  final commands = <String>[];
  var status = AgentRunStatus.running;
  int? queuePosition;

  @override
  Future<AgentRunState> getRun(String runId) async => AgentRunState(
    runId: runId,
    status: status,
    lastSeq: 0,
    queuePosition: queuePosition,
  );

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) =>
      stream.stream;

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {
    commands.add('approval:$approvalId:${decision.name}');
  }

  @override
  Future<void> cancelRun(String runId) async {
    commands.add('cancel:$runId');
  }

  @override
  Future<void> steer(String runId, String text) async {
    commands.add('steer:$runId:$text');
  }
}

AgentRunEvent _event(
  int seq,
  String type, {
  String? text,
  String? toolCallId,
  String? toolName,
  AgentToolTier? tier,
  String? argumentsSummary,
  String? approvalId,
}) => AgentRunEvent.fromJson({
  'seq': seq,
  'type': type,
  'runId': 'run-1',
  'at': '2026-12-11T10:00:00Z',
  'text': ?text,
  'toolCallId': ?toolCallId,
  'toolName': ?toolName,
  'tier': ?tier?.name,
  'argumentsSummary': ?argumentsSummary,
  'reason': '保存今天安排',
  'approvalId': ?approvalId,
  'expiresAt': '2026-12-11T10:02:00Z',
});

void main() {
  testWidgets('timeline renders live steps, approval, cancel and steering', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _TimelineApi();
    addTearDown(api.stream.close);
    final controller = AgentRunController(
      api: api,
      clock: () => DateTime.utc(2026, 12, 11, 10, 1),
    );
    addTearDown(controller.dispose);
    await controller.watch('run-1');
    api.stream
      ..add(_event(1, 'run_started'))
      ..add(_event(2, 'text_delta', text: '我在'))
      ..add(_event(3, 'text_delta', text: '整理'))
      ..add(
        _event(
          4,
          'tool_requested',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
          argumentsSummary: 'path=schedule.txt',
        ),
      )
      ..add(
        _event(
          5,
          'tool_running',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
        ),
      )
      ..add(
        _event(
          6,
          'approval_requested',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
          argumentsSummary: 'path=schedule.txt',
          approvalId: 'approval-1',
        ),
      );
    await tester.pump();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(body: AgentRunTimeline(controller: controller)),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-run-timeline')), findsOneWidget);
    expect(find.text('模型回复'), findsOneWidget);
    expect(find.text('我在整理'), findsOneWidget);
    expect(find.text('工具运行中'), findsOneWidget);
    expect(find.text('file.write'), findsWidgets);
    expect(find.text('需要批准工具调用'), findsOneWidget);
    expect(find.text('本会话允许'), findsNothing);
    final approvalRect = tester.getRect(
      find.byKey(const Key('agent-approval-approval-1')),
    );
    final steeringRect = tester.getRect(
      find.byKey(const Key('agent-run-steering-input')),
    );
    expect(
      approvalRect.bottom,
      lessThanOrEqualTo(steeringRect.top),
      reason: 'the approval card must not be clipped behind the steering bar',
    );

    await tester.tap(find.byKey(const Key('agent-run-cancel')));
    await tester.pump();
    expect(api.commands, contains('cancel:run-1'));

    await tester.enterText(
      find.byKey(const Key('agent-run-steering-input')),
      '优先只读',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('agent-run-steering-send')));
    await tester.pump();
    expect(api.commands, contains('steer:run-1:优先只读'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('queued run shows its 1-based queue position and then starts', (
    tester,
  ) async {
    final api = _TimelineApi()
      ..status = AgentRunStatus.queued
      ..queuePosition = 2;
    addTearDown(api.stream.close);
    final controller = AgentRunController(
      api: api,
      clock: () => DateTime.utc(2026, 12, 11, 10, 1),
    );
    addTearDown(controller.dispose);
    await controller.watch('run-1');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(body: AgentRunTimeline(controller: controller)),
      ),
    );
    await tester.pump();

    expect(find.text('任务正在排队中（第 2 位）'), findsOneWidget);
    // The owner can still cancel a queued run through the existing path.
    expect(find.byKey(const Key('agent-run-cancel')), findsOneWidget);

    api.stream.add(
      AgentRunEvent.fromJson({
        'seq': 1,
        'type': 'run_started',
        'runId': 'run-1',
        'at': '2026-12-11T10:00:01Z',
      }),
    );
    // The broadcast stream delivers asynchronously: let the controller apply
    // the event and the timeline rebuild before asserting the new status.
    await tester.pump();
    await tester.pump();
    expect(find.text('任务正在排队中（第 2 位）'), findsNothing);
    expect(find.text('运行中'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('completed run hides cancel and disables steering', (
    tester,
  ) async {
    final api = _TimelineApi()..status = AgentRunStatus.completed;
    addTearDown(api.stream.close);
    final controller = AgentRunController(
      api: api,
      clock: () => DateTime.utc(2026, 12, 11, 10, 1),
    );
    addTearDown(controller.dispose);
    await controller.watch('run-1');

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(body: AgentRunTimeline(controller: controller)),
      ),
    );
    await tester.pump();

    expect(find.text('运行已完成'), findsOneWidget);
    expect(find.byKey(const Key('agent-run-cancel')), findsNothing);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('agent-run-steering-input')))
          .enabled,
      isFalse,
    );
  });
}
