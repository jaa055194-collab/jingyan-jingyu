import 'package:client_flutter/features/companion/agent_schedules_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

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
          'scheduleId': 's-1',
          'aiId': 'ai-1',
          'prompt': '每天早上提醒我喝水',
          'dueAt': '2026-12-20T00:00:00.000Z',
          'recurrence': 'daily',
          'enabled': true,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': 'succeeded',
          'nextDueUtc': '2026-12-20T00:00:00.000Z',
          'nextDueLocal': '2026-12-20 08:00',
          'pendingState': 'scheduled',
          'lastSkipReason': null,
        },
        {
          'scheduleId': 's-2',
          'aiId': 'ai-1',
          'prompt': '每周整理本周约定',
          'dueAt': '2026-12-21T01:00:00.000Z',
          'recurrence': 'weekly',
          'enabled': false,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': null,
          'nextDueUtc': null,
          'nextDueLocal': null,
          'pendingState': 'disabled',
          'lastSkipReason': 'plan_disabled',
        },
      ],
    };
  }
}

void main() {
  testWidgets('T3 逐 scheduleId 展示下次计划、待处理状态与跳过原因', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: AgentSchedulesScreen(
          api: AgentSchedulesApi(connection),
          aiAccountId: 'ai-1',
          aiDisplayName: '小鲸',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('agent-retirement-banner')), findsOneWidget);
    expect(find.text('宿主 Agent 已退役，由本机 DSH 执行；历史仅只读'), findsOneWidget);
    expect(find.byKey(const Key('agent-schedules-item-s-1')), findsOneWidget);
    expect(find.byKey(const Key('agent-schedules-toggle-s-1')), findsNothing);
    expect(find.byKey(const Key('agent-schedules-toggle-s-2')), findsNothing);
    expect(find.byKey(const Key('agent-schedules-next-s-1')), findsOneWidget);
    expect(
      find.text('下次计划：2026-12-20 08:00（UTC 2026-12-20T00:00:00.000Z）'),
      findsOneWidget,
    );
    expect(find.text('待处理状态：已排程'), findsOneWidget);
    // 宿主没给时不显示推断值。
    expect(find.byKey(const Key('agent-schedules-skip-s-1')), findsNothing);

    expect(find.byKey(const Key('agent-schedules-next-s-2')), findsNothing);
    expect(find.text('待处理状态：计划已停用'), findsOneWidget);
    expect(find.text('上次跳过：计划已停用'), findsOneWidget);
  });
}
