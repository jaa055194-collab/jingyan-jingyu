import 'dart:async';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_chat_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Host double for the owner-scoped run history and event stream. It records
/// the cursor the client subscribes with, because that is what decides whether
/// an approval requested before the chat was opened is ever replayed.
class _Host implements AgentRunHistoryApi {
  final requests = <(String, Object?)>[];
  final cursors = <int>[];
  List<AgentRunSummary> history = const [];
  AgentRunState state = const AgentRunState(
    runId: 'run-1',
    status: AgentRunStatus.awaitingApproval,
    lastSeq: 3,
  );
  final controllers = <StreamController<AgentRunEvent>>[];
  final decisions = <(String, String, AgentApprovalDecision)>[];

  @override
  Future<AgentRunState> getRun(String runId) async {
    requests.add(('getRun', runId));
    return state;
  }

  @override
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  }) async {
    requests.add(('listRuns', aiId));
    return history;
  }

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) {
    cursors.add(after);
    final controller = StreamController<AgentRunEvent>();
    controllers.add(controller);
    return controller.stream;
  }

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {
    decisions.add((runId, approvalId, decision));
  }

  @override
  Future<void> cancelRun(String runId) async => requests.add(('cancel', runId));

  @override
  Future<void> steer(String runId, String text) async =>
      requests.add(('steer', text));
}

AgentRunSummary _summary({
  required String runId,
  required String conversationId,
  String status = 'awaiting_approval',
  String createdAt = '2026-01-02T02:00:00.000Z',
}) => AgentRunSummary.fromJson({
  'runId': runId,
  'aiId': 'profile-1',
  'conversationId': conversationId,
  'status': status,
  'policyRevision': 1,
  'toolsExecuted': 0,
  'createdAt': createdAt,
  'updatedAt': createdAt,
});

AgentRunEvent _approvalRequested({required int seq, String runId = 'run-1'}) =>
    AgentRunEvent.fromJson({
      'runId': runId,
      'seq': seq,
      'at': '2026-01-02T02:00:00.000Z',
      'type': 'approval_requested',
      'approvalId': 'approval-1',
      'toolCallId': 'tool-1',
      'toolName': 'write_memory',
      'tier': 'write',
      'argumentsSummary': 'summary',
      'reason': 'needs owner',
      'expiresAt': '2026-01-02T03:00:00.000Z',
      'preview': 'payload',
    });

void main() {
  test(
    'attaches only the newest active run of this exact conversation',
    () async {
      final host = _Host()
        ..history = [
          _summary(runId: 'run-other', conversationId: 'chat-other'),
          _summary(
            runId: 'run-1',
            conversationId: 'chat-owner',
            createdAt: '2026-01-02T01:00:00.000Z',
          ),
          _summary(
            runId: 'run-old',
            conversationId: 'chat-owner',
            createdAt: '2026-01-02T00:00:00.000Z',
          ),
        ];
      final controller = AgentChatRunController(
        api: host,
        conversationId: 'chat-owner',
        sessionValid: () => true,
        refreshInterval: const Duration(milliseconds: 10),
      );
      addTearDown(controller.dispose);
      controller.start();

      await _waitFor(() => controller.runId == 'run-1');
      expect(controller.runId, 'run-1');
      // The run of another conversation and the older run are never opened.
      expect(host.requests.where((r) => r.$1 == 'getRun').map((r) => r.$2), [
        'run-1',
      ]);
    },
  );

  test('replays an approval requested before the chat was opened', () async {
    final host = _Host()
      ..history = [_summary(runId: 'run-1', conversationId: 'chat-owner')];
    final controller = AgentChatRunController(
      api: host,
      conversationId: 'chat-owner',
      sessionValid: () => true,
      refreshInterval: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    controller.start();

    await _waitFor(() => host.cursors.isNotEmpty);
    // The host snapshot is already at seq 3; subscribing from its cursor would
    // skip the approval the owner still has to answer.
    expect(host.cursors.single, 0);
    host.controllers.single.add(_approvalRequested(seq: 1));
    await _waitFor(() => controller.approvals.isNotEmpty);
    expect(controller.approvals.single.approvalId, 'approval-1');
    expect(controller.approvals.single.isResolved, isFalse);

    await controller.decide('approval-1', AgentApprovalDecision.once);
    expect(host.decisions, [
      ('run-1', 'approval-1', AgentApprovalDecision.once),
    ]);
  });

  test('a terminal run is never attached to the chat', () async {
    final host = _Host()
      ..history = [
        _summary(
          runId: 'run-1',
          conversationId: 'chat-owner',
          status: 'completed',
        ),
      ];
    final controller = AgentChatRunController(
      api: host,
      conversationId: 'chat-owner',
      sessionValid: () => true,
      refreshInterval: const Duration(milliseconds: 10),
    );
    addTearDown(controller.dispose);
    controller.start();

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(controller.hasRun, isFalse);
    expect(host.requests.where((r) => r.$1 == 'getRun'), isEmpty);
  });

  test('a run that starts while the chat is open is picked up', () async {
    final host = _Host();
    final controller = AgentChatRunController(
      api: host,
      conversationId: 'chat-owner',
      sessionValid: () => true,
      refreshInterval: const Duration(milliseconds: 10),
    );
    addTearDown(controller.dispose);
    controller.start();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(controller.hasRun, isFalse);

    host.history = [_summary(runId: 'run-1', conversationId: 'chat-owner')];
    await _waitFor(() => controller.runId == 'run-1');
    expect(controller.hasRun, isTrue);
  });

  test('a session that no longer owns the chat stops discovery', () async {
    final host = _Host();
    var owned = true;
    final controller = AgentChatRunController(
      api: host,
      conversationId: 'chat-owner',
      sessionValid: () => owned,
      refreshInterval: const Duration(milliseconds: 10),
    );
    addTearDown(controller.dispose);
    controller.start();
    owned = false;
    final reads = host.requests.where((r) => r.$1 == 'listRuns').length;
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(host.requests.where((r) => r.$1 == 'listRuns').length, reads);
    expect(controller.hasRun, isFalse);
  });
}

Future<void> _waitFor(bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition was not reached in time');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
