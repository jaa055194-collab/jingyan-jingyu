import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_detail_screen.dart';
import 'package:client_flutter/features/agent/agent_run_history_screen.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/features/companion/agent_schedules_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _retiredMessage = '宿主 Agent 已退役，由本机 DSH 执行；历史仅只读';

final class _HistoryApi implements AgentRunHistoryApi {
  var detailReads = 0;

  @override
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  }) async => [_run];

  @override
  Future<AgentRunState> getRun(String runId) async {
    detailReads++;
    return AgentRunState(
      runId: runId,
      status: AgentRunStatus.running,
      lastSeq: 0,
    );
  }
}

final _run = AgentRunSummary.fromJson(const {
  'runId': 'run-1',
  'aiId': 'ai-1',
  'conversationId': 'direct-1',
  'status': 'running',
  'policyRevision': 3,
  'toolsExecuted': 0,
  'createdAt': '2026-12-11T10:00:00Z',
  'updatedAt': '2026-12-11T10:00:05Z',
});

final class _ScheduleConnection extends HostConnection {
  _ScheduleConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    expect(method, 'GET');
    return {
      'schedules': [
        {
          'scheduleId': 'schedule-1',
          'aiId': 'ai-1',
          'prompt': '历史计划',
          'dueAt': '2026-12-20T00:00:00.000Z',
          'recurrence': 'daily',
          'enabled': true,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': 'succeeded',
          'nextDueUtc': null,
          'nextDueLocal': null,
          'pendingState': null,
          'lastSkipReason': null,
        },
      ],
    };
  }
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(theme: buildAppTheme(Brightness.light), home: home),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('run history explains retirement and stays read-only', (
    tester,
  ) async {
    await _pump(tester, AgentRunHistoryScreen(api: _HistoryApi()));

    expect(find.text(_retiredMessage), findsOneWidget);
    expect(find.byKey(const Key('agent-run-cancel')), findsNothing);
    expect(find.byKey(const Key('agent-run-steering-input')), findsNothing);
  });

  testWidgets('active run detail has no subscription or run controls', (
    tester,
  ) async {
    final api = _HistoryApi();
    await _pump(tester, AgentRunDetailScreen(run: _run));

    expect(find.text(_retiredMessage), findsOneWidget);
    expect(find.byKey(const Key('agent-run-timeline')), findsNothing);
    expect(find.byKey(const Key('agent-run-cancel')), findsNothing);
    expect(find.byKey(const Key('agent-run-steering-input')), findsNothing);
    expect(api.detailReads, isZero);
  });

  testWidgets('schedule history explains retirement and has no enable toggle', (
    tester,
  ) async {
    final connection = _ScheduleConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      AgentSchedulesScreen(
        api: AgentSchedulesApi(connection),
        aiAccountId: 'ai-1',
      ),
    );

    expect(find.text(_retiredMessage), findsOneWidget);
    expect(
      find.byKey(const Key('agent-schedules-toggle-schedule-1')),
      findsNothing,
    );
  });

  testWidgets(
    'switch center keeps history entries but removes policy editing',
    (tester) async {
      await _pump(
        tester,
        const AgentSwitchCenterScreen(
          profiles: [AgentAiOption(id: 'ai-1', label: '小鲸')],
        ),
      );

      expect(find.text(_retiredMessage), findsOneWidget);
      expect(find.byKey(const Key('agent-run-history-entry')), findsOneWidget);
      expect(find.byKey(const Key('agent-usage-entry')), findsOneWidget);
      expect(find.byKey(const Key('agent-master-switch')), findsNothing);
      expect(find.byKey(const Key('agent-policy-save')), findsNothing);
      expect(find.byKey(const Key('agent-budget-maxSteps')), findsNothing);
    },
  );
}
