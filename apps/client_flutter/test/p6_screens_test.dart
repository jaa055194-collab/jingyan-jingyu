import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/agent_schedules_screen.dart';
import 'package:client_flutter/features/companion/visibility_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<({String method, String path})> calls = [];
  bool failReads = false;
  bool failWrites = false;
  bool recallGranted = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method: method, path: path));
    if (failReads) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    if (method == 'POST') {
      if (failWrites) {
        throw const HostRequestException(
          Failure(FailureCode.unavailable, '宿主暂不可用'),
        );
      }
      return const {'ok': true};
    }
    if (path.contains('/visibility/health')) {
      return {
        'available': true,
        'tokenAccounting': 'unavailable',
        'window': 'last_20_messages',
        'recentMessages': 4,
        'recentBytes': 2048,
        'gates': [
          {
            'id': 'auto_memory',
            'state': 'granted',
            'reason': 'enabled',
            'disableHint': 'AI 配置 → 高级配置 → 自动记忆',
          },
        ],
        'unanswered': {
          'available': true,
          'items': [
            {
              'sourceKind': 'owner_rule_greeting',
              'itemId': 'g-1',
              'deliveredCount': 2,
              'unansweredStreak': 2,
              'paused': true,
              'pauseReason': 'two_unanswered',
              'lastDeliveredAt': '2026-01-01T00:00:00.000Z',
              'lastResponseAt': null,
            },
          ],
          'pendingItems': 1,
          'pausedItems': 1,
        },
      };
    }
    if (path.contains('/visibility')) {
      return {
        'available': true,
        'switches': [
          {
            'id': 'direct_chat',
            'state': 'granted',
            'reason': 'grant_enabled',
            'disableHint': 'AI 配置 → 私聊授权',
          },
          {
            'id': 'recall',
            'state': recallGranted ? 'granted' : 'denied',
            'reason': recallGranted ? 'enabled' : 'default_off',
            'disableHint': 'AI 设置 → 召回授权',
          },
        ],
      };
    }
    return {
      'schedules': [
        {
          'scheduleId': 's-1',
          'aiId': 'ai-1',
          'prompt': '每天早上提醒我喝水',
          'dueAt': '2026-01-02T08:00:00.000Z',
          'recurrence': 'daily',
          'enabled': true,
          'deliverToChat': false,
          'allowedToolIds': const <String>[],
          'budgetCaps': const <String, Object?>{},
          'lastStatus': 'succeeded',
        },
      ],
    };
  }
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      home: home,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('visibility shows switches, byte usage and honest gaps',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );

    expect(find.byKey(const Key('visibility-body')), findsOneWidget);
    expect(find.byKey(const Key('visibility-switch-direct_chat')), findsOneWidget);
    expect(find.byKey(const Key('visibility-switch-recall')), findsOneWidget);
    expect(find.textContaining('未接入'), findsWidgets);
    expect(find.byKey(const Key('visibility-unanswered')), findsOneWidget);
    // R3/T3：待回应只作信息展示，不再把未回复呈现为计划状态或自动暂停。
    expect(find.textContaining('待回应计数：1 条（仅信息，不影响计划与停发）'), findsOneWidget);
    expect(find.textContaining('历史/手动暂停 1 条'), findsOneWidget);
    expect(find.textContaining('未回复计数'), findsNothing);
    expect(find.textContaining('已按条暂停'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);
  });

  testWidgets('visibility stays unbound or failed without cached content',
      (tester) async {
    final connection = _FakeConnection()..failReads = true;
    addTearDown(connection.close);
    await _pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(connection),
        aiAccountId: 'ai-1',
      ),
    );
    expect(find.byKey(const Key('visibility-failed')), findsOneWidget);
    expect(find.byKey(const Key('visibility-body')), findsNothing);

    final idle = _FakeConnection();
    addTearDown(idle.close);
    await _pump(tester, const VisibilityScreen());
    expect(find.byKey(const Key('visibility-unbound')), findsOneWidget);
  });

  testWidgets('schedules list reads only and toggles through the host route',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(
      tester,
      AgentSchedulesScreen(
        api: AgentSchedulesApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );

    expect(find.byKey(const Key('agent-schedules-body')), findsOneWidget);
    expect(find.byKey(const Key('agent-schedules-item-s-1')), findsOneWidget);
    expect(find.textContaining('定时投递按各自计划执行'), findsOneWidget);
    expect(find.textContaining('未回复计数'), findsNothing);
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);

    await tester.tap(find.byKey(const Key('agent-schedules-toggle-s-1')));
    await tester.pumpAndSettle();
    expect(connection.calls.any((call) => call.method == 'POST'), isTrue);
  });

  testWidgets('a failing toggle keeps the page read-only and says so',
      (tester) async {
    final connection = _FakeConnection()..failWrites = true;
    addTearDown(connection.close);
    await _pump(
      tester,
      AgentSchedulesScreen(
        api: AgentSchedulesApi(connection),
        aiAccountId: 'ai-1',
      ),
    );
    await tester.tap(find.byKey(const Key('agent-schedules-toggle-s-1')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('agent-schedules-write-unavailable')),
      findsOneWidget,
    );
  });

  testWidgets('the recall layer shows the real state and where to switch it off',
      (tester) async {
    final connection = _FakeConnection()..recallGranted = true;
    addTearDown(connection.close);
    await _pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );

    expect(find.byKey(const Key('visibility-switch-recall')), findsOneWidget);
    expect(find.textContaining('召回：已生效'), findsOneWidget);
    expect(find.textContaining('AI 设置 → 召回授权'), findsOneWidget);
  });

  testWidgets('a locked or switched session clears both pages', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    final session = ValueNotifier<Object?>(Object());
    await _pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(connection),
        aiAccountId: 'ai-1',
        sessionContext: () => session.value,
        sessionChanges: session,
      ),
    );
    expect(find.byKey(const Key('visibility-body')), findsOneWidget);
    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('visibility-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('visibility-body')), findsNothing);
  });
}
