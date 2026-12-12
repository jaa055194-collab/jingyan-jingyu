import 'dart:async';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeRunsApi implements AgentRunsApi {
  final requests = <String>[];
  final cursors = <int>[];
  final decisionBodies = <AgentApprovalDecision>[];
  final streams = <StreamController<AgentRunEvent>>[];
  var state = const AgentRunState(
    runId: 'run-1',
    status: AgentRunStatus.running,
    lastSeq: 7,
  );

  @override
  Future<AgentRunState> getRun(String runId) async {
    requests.add('get:$runId');
    return state;
  }

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) {
    cursors.add(after);
    final stream = StreamController<AgentRunEvent>();
    streams.add(stream);
    return stream.stream;
  }

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {
    requests.add('approval:$runId:$approvalId');
    decisionBodies.add(decision);
  }

  @override
  Future<void> cancelRun(String runId) async {
    requests.add('cancel:$runId');
  }

  @override
  Future<void> steer(String runId, String text) async {
    requests.add('steer:$runId:$text');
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
  String? resultSummary,
  String? approvalId,
  AgentApprovalDecision? decision,
  bool? ok,
  int? position,
}) => AgentRunEvent.fromJson({
  'seq': seq,
  'type': type,
  'runId': 'run-1',
  'at': '2026-12-11T10:00:${(seq % 60).toString().padLeft(2, '0')}Z',
  'text': ?text,
  'toolCallId': ?toolCallId,
  'toolName': ?toolName,
  'tier': ?tier?.name,
  'argumentsSummary': ?argumentsSummary,
  'resultSummary': ?resultSummary,
  'reason': '测试审批',
  'approvalId': ?approvalId,
  'expiresAt': '2026-12-11T10:02:00Z',
  'decision': ?decision?.name,
  'ok': ?ok,
  'position': ?position,
});

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  test(
    'events form a streaming model, tool, approval and terminal timeline',
    () async {
      final api = _FakeRunsApi();
      final controller = AgentRunController(api: api);
      addTearDown(controller.dispose);
      await controller.watch('run-1');
      final stream = api.streams.single;

      stream.add(_event(8, 'run_started'));
      stream.add(_event(9, 'text_delta', text: '我'));
      stream.add(_event(10, 'text_delta', text: '在看'));
      stream.add(
        _event(
          11,
          'tool_requested',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
          argumentsSummary: 'path=note.txt',
        ),
      );
      stream.add(
        _event(
          12,
          'approval_requested',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
          argumentsSummary: 'path=note.txt',
          approvalId: 'approval-1',
        ),
      );
      stream.add(
        _event(
          13,
          'approval_resolved',
          approvalId: 'approval-1',
          decision: AgentApprovalDecision.once,
        ),
      );
      stream.add(
        _event(
          14,
          'tool_running',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
        ),
      );
      stream.add(
        _event(
          15,
          'tool_result',
          toolCallId: 'call-1',
          toolName: 'file.write',
          tier: AgentToolTier.write,
          resultSummary: '已保存',
          ok: true,
        ),
      );
      api.state = const AgentRunState(
        runId: 'run-1',
        status: AgentRunStatus.completed,
        lastSeq: 16,
      );
      stream.add(_event(16, 'run_completed'));
      await _flush();

      expect(controller.cursor, 16);
      expect(controller.state?.status, AgentRunStatus.completed);
      expect(
        controller.approvals.single.resolvedDecision,
        AgentApprovalDecision.once,
      );
      expect(controller.entries.any((entry) => entry.body == '我在看'), isTrue);
      expect(
        controller.entries.any(
          (entry) => entry.toolName == 'file.write' && entry.body == '已保存',
        ),
        isTrue,
      );
      expect(controller.entries.last.kind, AgentTimelineEntryKind.terminal);
    },
  );

  test(
    'disconnect reconnects from the applied cursor and dispose never cancels',
    () async {
      final api = _FakeRunsApi();
      final controller = AgentRunController(
        api: api,
        reconnectDelay: Duration.zero,
      );
      await controller.watch('run-1');
      expect(api.cursors, [7]);
      api.streams[0].add(_event(8, 'text_delta', text: '第一段'));
      await _flush();
      await api.streams[0].close();
      await _flush();
      await _flush();

      expect(api.cursors, [7, 8]);
      expect(
        api.requests.where((request) => request.startsWith('cancel:')),
        isEmpty,
      );
      controller.dispose();
      expect(
        api.requests.where((request) => request.startsWith('cancel:')),
        isEmpty,
      );
    },
  );

  test(
    'queued state and run_queued event carry the 1-based queue position',
    () async {
      final api = _FakeRunsApi();
      api.state = AgentRunState.fromJson(const {
        'runId': 'run-1',
        'status': 'queued',
        'lastSeq': 7,
        'queuePosition': 2,
      });
      final controller = AgentRunController(api: api);
      addTearDown(controller.dispose);
      await controller.watch('run-1');

      expect(controller.state?.status, AgentRunStatus.queued);
      expect(controller.state?.queuePosition, 2);
      // A queued run is not terminal: the client must keep the event stream
      // open so the positions and the eventual start are observed.
      expect(api.cursors, [7]);
      final stream = api.streams.single;

      stream.add(_event(8, 'run_queued', position: 1));
      await _flush();
      expect(controller.state?.status, AgentRunStatus.queued);
      expect(controller.state?.queuePosition, 1);

      stream.add(_event(9, 'run_started'));
      await _flush();
      expect(controller.state?.status, AgentRunStatus.running);
      expect(controller.state?.queuePosition, isNull);
    },
  );

  test(
    'approval, steering and deny-and-stop use explicit host commands',
    () async {
      final api = _FakeRunsApi();
      final controller = AgentRunController(api: api);
      addTearDown(controller.dispose);
      await controller.watch('run-1');

      await controller.decide('approval-1', AgentApprovalDecision.once);
      await controller.steer('先只读取');
      await controller.denyAndStop('approval-2');

      expect(api.decisionBodies, [
        AgentApprovalDecision.once,
        AgentApprovalDecision.deny,
      ]);
      expect(api.requests, contains('steer:run-1:先只读取'));
      expect(
        api.requests.where((request) => request == 'cancel:run-1'),
        hasLength(1),
      );
    },
  );

  test('an exec-tier approval event creates a decidable approval', () async {
    final api = _FakeRunsApi();
    final controller = AgentRunController(api: api);
    addTearDown(controller.dispose);
    await controller.watch('run-1');
    final stream = api.streams.single;

    stream.add(
      AgentRunEvent.fromJson(const {
        'seq': 8,
        'type': 'approval_requested',
        'runId': 'run-1',
        'at': '2026-12-11T10:00:08Z',
        'toolCallId': 'call-1',
        'toolName': 'bash',
        'tier': 'exec',
        'argumentsSummary': 'echo ok',
        'reason': '需要批准',
        'approvalId': 'approval-1',
        'expiresAt': '2026-12-11T10:02:00Z',
      }),
    );
    stream.add(
      AgentRunEvent.fromJson(const {
        'seq': 9,
        'type': 'approval_requested',
        'runId': 'run-1',
        'at': '2026-12-11T10:00:09Z',
        'toolCallId': 'call-2',
        'toolName': 'mcp__weather__get_forecast',
        'tier': 'future-tier',
        'argumentsSummary': 'city=X',
        'reason': '需要批准',
        'approvalId': 'approval-2',
        'expiresAt': '2026-12-11T10:02:00Z',
      }),
    );
    await _flush();

    // The stream stays alive and both approvals are actionable.
    expect(controller.cursor, 9);
    expect(controller.approvals, hasLength(2));
    final bash = controller.approvals.firstWhere(
      (approval) => approval.approvalId == 'approval-1',
    );
    final mcp = controller.approvals.firstWhere(
      (approval) => approval.approvalId == 'approval-2',
    );
    expect(bash.tier, AgentToolTier.execute);
    expect(mcp.tier, AgentToolTier.execute);
    expect(bash.offersSessionAllow, isFalse);
    expect(bash.toolName, 'bash');
    expect(mcp.toolName, 'mcp__weather__get_forecast');
  });
}
