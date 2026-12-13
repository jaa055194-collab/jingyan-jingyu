import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_detail_screen.dart';
import 'package:client_flutter/features/agent/agent_run_history_screen.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A read-only history fake. `pending` holds the list request open so the
/// loading state is observable; `error` fails it; `rows` answers it.
final class _FakeHistoryApi implements AgentRunHistoryApi {
  final stream = StreamController<AgentRunEvent>.broadcast();
  final calls = <(int, String?)>[];
  Completer<List<AgentRunSummary>>? pending;
  Object? error;
  List<AgentRunSummary>? rows;
  AgentRunState? state;

  @override
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  }) {
    calls.add((limit, aiId));
    if (pending != null) return pending!.future;
    if (error != null) return Future<List<AgentRunSummary>>.error(error!);
    return Future<List<AgentRunSummary>>.value(
      rows ?? const <AgentRunSummary>[],
    );
  }

  @override
  Future<AgentRunState> getRun(String runId) async =>
      state ??
      AgentRunState(runId: runId, status: AgentRunStatus.completed, lastSeq: 0);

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

final class _FakePolicyApi implements AgentPolicyApi {
  _FakePolicyApi(this.snapshot);

  final AgentPolicySnapshot snapshot;

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async => snapshot;

  @override
  Future<AgentPolicySnapshot> putPolicy(
    String aiId,
    AgentPolicy policy,
  ) async => snapshot;
}

AgentRunSummary _run({
  required String runId,
  AgentRunStatus status = AgentRunStatus.completed,
  int toolsExecuted = 2,
  int minute = 0,
  DateTime? completedAt,
  String? errorCode,
  String? finalMessageId,
}) {
  final two = minute.toString().padLeft(2, '0');
  final completedIso = completedAt?.toUtc().toIso8601String();
  return AgentRunSummary.fromJson({
    'runId': runId,
    'aiId': 'ai-1',
    'conversationId': 'direct-1',
    'status': status.wire,
    'policyRevision': 3,
    'toolsExecuted': toolsExecuted,
    'createdAt': '2026-12-11T10:$two:00Z',
    'updatedAt': '2026-12-11T10:$two:05Z',
    'completedAt': ?completedIso,
    'errorCode': ?errorCode,
    'finalMessageId': ?finalMessageId,
  });
}

Future<void> _pumpHistory(
  WidgetTester tester,
  AgentRunHistoryApi? api, {
  String? aiId,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: AgentRunHistoryScreen(api: api, aiId: aiId),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('shows the loading state until the host page arrives', (
    tester,
  ) async {
    final api = _FakeHistoryApi()..pending = Completer<List<AgentRunSummary>>();
    await _pumpHistory(tester, api);

    expect(find.byKey(const Key('agent-run-history-loading')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-empty')), findsNothing);
    expect(find.byKey(const Key('agent-run-history-error')), findsNothing);

    api.pending!.complete([_run(runId: 'run-1')]);
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-loading')), findsNothing);
    expect(
      find.byKey(const Key('agent-run-history-row-run-1')),
      findsOneWidget,
    );
  });

  testWidgets('shows the empty state for a host page with no runs', (
    tester,
  ) async {
    final api = _FakeHistoryApi()..rows = const <AgentRunSummary>[];
    await _pumpHistory(tester, api);
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-empty')), findsOneWidget);
    expect(find.text('还没有 Agent 运行记录'), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-error')), findsNothing);
  });

  testWidgets('shows the error state and retries through the same API', (
    tester,
  ) async {
    final api = _FakeHistoryApi()..error = StateError('host unavailable');
    await _pumpHistory(tester, api);
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-error')), findsOneWidget);
    expect(find.text('无法读取 Agent 运行历史；请检查连接后重试。'), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-empty')), findsNothing);

    api
      ..error = null
      ..rows = [_run(runId: 'run-1')];
    await tester.tap(find.byKey(const Key('agent-run-history-retry')));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-error')), findsNothing);
    expect(
      find.byKey(const Key('agent-run-history-row-run-1')),
      findsOneWidget,
    );
    expect(api.calls, hasLength(2));
  });

  testWidgets('a failed refresh drops the rows of the earlier read', (
    tester,
  ) async {
    final api = _FakeHistoryApi()..rows = [_run(runId: 'run-1')];
    await _pumpHistory(tester, api);
    await tester.pump();
    expect(
      find.byKey(const Key('agent-run-history-row-run-1')),
      findsOneWidget,
    );

    api.error = StateError('host unavailable');
    await tester.tap(find.byKey(const Key('agent-run-history-refresh')));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-error')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-row-run-1')), findsNothing);
    expect(find.byKey(const Key('agent-run-history-empty')), findsNothing);
  });

  testWidgets('reports a missing host connection instead of an empty list', (
    tester,
  ) async {
    await _pumpHistory(tester, null);
    await tester.pump();

    expect(find.byKey(const Key('agent-run-history-error')), findsOneWidget);
    expect(find.text('未连接到宿主，无法读取 Agent 运行历史。'), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-empty')), findsNothing);
  });

  testWidgets('lists runs newest first with status, time and tool count', (
    tester,
  ) async {
    final api = _FakeHistoryApi()
      ..rows = [
        _run(
          runId: 'run-3',
          status: AgentRunStatus.running,
          toolsExecuted: 0,
          minute: 20,
        ),
        _run(
          runId: 'run-2',
          status: AgentRunStatus.failed,
          toolsExecuted: 4,
          minute: 10,
          errorCode: 'host_restart',
        ),
        _run(runId: 'run-1', toolsExecuted: 1, minute: 0),
      ];
    await _pumpHistory(tester, api, aiId: 'ai-1');
    await tester.pump();

    expect(api.calls.single, (AgentRunSummary.defaultLimit, 'ai-1'));
    expect(find.text('3 条'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('失败'), findsOneWidget);
    expect(find.text('已完成'), findsOneWidget);
    expect(find.textContaining('0 次工具'), findsOneWidget);
    expect(find.textContaining('4 次工具'), findsOneWidget);
    expect(find.text('仅显示当前 AI 的运行记录。'), findsOneWidget);

    // The host already returns newest first; the screen must not reshuffle it.
    final newest = tester.getTopLeft(
      find.byKey(const Key('agent-run-history-row-run-3')),
    );
    final oldest = tester.getTopLeft(
      find.byKey(const Key('agent-run-history-row-run-1')),
    );
    expect(newest.dy, lessThan(oldest.dy));
  });

  testWidgets('opens a finished run as metadata without a live timeline', (
    tester,
  ) async {
    final api = _FakeHistoryApi()
      ..rows = [
        _run(
          runId: 'run-1',
          toolsExecuted: 4,
          completedAt: DateTime.utc(2026, 12, 11, 10, 1),
          finalMessageId: 'msg-1',
        ),
      ];
    await _pumpHistory(tester, api);
    await tester.pump();

    await tester.tap(find.byKey(const Key('agent-run-history-row-run-1')));
    await tester.pump();
    await tester.pump();

    expect(find.byType(AgentRunDetailScreen), findsOneWidget);
    expect(find.text('运行详情'), findsOneWidget);
    expect(find.byKey(const Key('agent-run-detail-status')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-detail-ai')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-detail-tools')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-detail-completed')), findsOneWidget);
    expect(
      find.byKey(const Key('agent-run-detail-final-message')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('agent-run-timeline')), findsNothing);
    expect(find.byKey(const Key('agent-run-detail-note')), findsOneWidget);
    expect(find.textContaining('不显示事件回放'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reuses the live timeline for a run that is still active', (
    tester,
  ) async {
    final api = _FakeHistoryApi()
      ..state = AgentRunState(
        runId: 'run-1',
        status: AgentRunStatus.running,
        lastSeq: 0,
      );
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: AgentRunDetailScreen(
          run: _run(runId: 'run-1', status: AgentRunStatus.running),
          api: api,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-run-timeline')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-detail-note')), findsNothing);
    expect(find.byKey(const Key('agent-run-cancel')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the switch center entry is gated on a host connection', (
    tester,
  ) async {
    final policy = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 1,
        policy: AgentPolicy.initial(),
      ),
    );
    Future<void> pumpCenter(AgentRunHistoryApi? historyApi) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: AgentSwitchCenterScreen(
            api: policy,
            historyApi: historyApi,
            profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    await pumpCenter(null);
    final disabled = tester.widget<ListTile>(
      find.byKey(const Key('agent-run-history-entry')),
    );
    expect(disabled.onTap, isNull);

    final api = _FakeHistoryApi()..rows = [_run(runId: 'run-1')];
    await pumpCenter(api);
    final entry = find.byKey(const Key('agent-run-history-entry'));
    expect(tester.widget<ListTile>(entry).onTap, isNotNull);

    await tester.tap(entry);
    await tester.pump();
    await tester.pump();

    expect(find.byType(AgentRunHistoryScreen), findsOneWidget);
    // The entry narrows the page to the AI selected in the switch center.
    expect(api.calls.single, (AgentRunSummary.defaultLimit, 'ai-1'));
    expect(
      find.byKey(const Key('agent-run-history-row-run-1')),
      findsOneWidget,
    );
  });
}
