import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/features/agent/agent_usage.dart';
import 'package:client_flutter/features/agent/agent_usage_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _bucket({
  String input = '0',
  String output = '0',
  int costMicros = 0,
  int requests = 0,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
}) {
  final inputSum = BigInt.parse(input);
  final outputSum = BigInt.parse(output);
  return {
    'inputTokens': input,
    'outputTokens': output,
    'totalTokens': (inputSum + outputSum).toString(),
    'costMicros': costMicros,
    'requests': requests,
    'unknownUsageRequests': unknownUsageRequests,
    'unsettledCostRows': unsettledCostRows,
  };
}

/// A host-shaped window whose totals are exactly the sum of its buckets.
Map<String, Object?> _payload({
  int days = 7,
  String? aiId,
  String input = '1200',
  String output = '800',
  int costMicros = 4500,
  int requests = 2,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
  int emptyDays = 0,
}) {
  final end = DateTime.utc(2026, 12, 13);
  final buckets = <Map<String, Object?>>[];
  for (var i = days - 1; i >= 0; i--) {
    final day = end.subtract(Duration(days: i));
    final key =
        '${day.year.toString().padLeft(4, '0')}-'
        '${day.month.toString().padLeft(2, '0')}-'
        '${day.day.toString().padLeft(2, '0')}';
    // The oldest [emptyDays] buckets stay recorded but empty, which is how the
    // host projects a day with no Agent row.
    final quiet = i >= days - emptyDays;
    buckets.add({
      'day': key,
      if (aiId != null) 'aiId': aiId,
      ...quiet
          ? _bucket()
          : _bucket(
              input: input,
              output: output,
              costMicros: costMicros,
              requests: requests,
              unknownUsageRequests: unknownUsageRequests,
              unsettledCostRows: unsettledCostRows,
            ),
    });
  }
  final active = days - emptyDays;
  final inputSum = BigInt.parse(input) * BigInt.from(active);
  final outputSum = BigInt.parse(output) * BigInt.from(active);
  return {
    'window': 'agentRolling',
    'basis': 'recordedBudgetDay',
    'windowDays': days,
    'offsetMinutes': 480,
    'startDay': buckets.first['day'],
    'endDay': buckets.last['day'],
    if (aiId != null) 'aiId': aiId,
    'totals': _bucket(
      input: inputSum.toString(),
      output: outputSum.toString(),
      costMicros: costMicros * active,
      requests: requests * active,
      unknownUsageRequests: unknownUsageRequests * active,
      unsettledCostRows: unsettledCostRows * active,
    ),
    'days': buckets,
    'incomplete':
        unknownUsageRequests * active > 0 || unsettledCostRows * active > 0,
  };
}

AgentUsageReport _report({
  int days = 7,
  String? aiId,
  String input = '1200',
  String output = '800',
  int costMicros = 4500,
  int requests = 2,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
  int emptyDays = 0,
}) => AgentUsageReport.fromJson(
  _payload(
    days: days,
    aiId: aiId,
    input: input,
    output: output,
    costMicros: costMicros,
    requests: requests,
    unknownUsageRequests: unknownUsageRequests,
    unsettledCostRows: unsettledCostRows,
    emptyDays: emptyDays,
  ),
  expectedDays: days,
  expectedAiId: aiId,
);

final class _FakeUsageApi implements AgentUsageApi {
  _FakeUsageApi(this.reply);

  /// The outcome of the next read: a report or a thrown object.
  Future<AgentUsageReport> Function(int days, String? aiId) reply;
  final calls = <(int, String?)>[];

  @override
  Future<AgentUsageReport> readUsage({
    int days = defaultAgentUsageDays,
    String? aiId,
  }) {
    calls.add((days, aiId));
    return reply(days, aiId);
  }
}

final class _FakePolicyApi implements AgentPolicyApi {
  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async =>
      AgentPolicySnapshot(
        aiId: aiId,
        revision: 1,
        policy: AgentPolicy.initial(),
      );

  @override
  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy) async =>
      AgentPolicySnapshot(aiId: aiId, revision: 2, policy: policy);
}

Future<void> _pumpUsage(
  WidgetTester tester,
  AgentUsageApi? api, {
  String? aiId,
  String? aiLabel,
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: AgentUsageScreen(api: api, aiId: aiId, aiLabel: aiLabel),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('shows a loading state while the host read is pending', (
    tester,
  ) async {
    final pending = Completer<AgentUsageReport>();
    final api = _FakeUsageApi((days, aiId) => pending.future);

    await _pumpUsage(tester, api);

    expect(find.byKey(const Key('agent-usage-loading')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-total-costMicros')), findsNothing);
    expect(api.calls, [(defaultAgentUsageDays, null)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed read shows an honest error and retry recovers', (
    tester,
  ) async {
    var attempt = 0;
    final api = _FakeUsageApi((days, aiId) async {
      attempt++;
      if (attempt == 1) {
        throw const HostRequestException(
          Failure(FailureCode.unavailable, 'unavailable'),
        );
      }
      return _report(days: days);
    });

    await _pumpUsage(tester, api);
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-error')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-total-costMicros')), findsNothing);
    // The failure never turns into a fake zero.
    expect(find.textContaining('0 micros'), findsNothing);

    await tester.tap(find.byKey(const Key('agent-usage-retry')));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-error')), findsNothing);
    expect(find.byKey(const Key('agent-usage-window-summary')), findsOneWidget);
    expect(api.calls, hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unparseable answer never renders numbers', (tester) async {
    final api = _FakeUsageApi((days, aiId) async =>
        throw const FormatException('Agent usage response invalid'));

    await _pumpUsage(tester, api);
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-error')), findsOneWidget);
    expect(find.textContaining('无法解析'), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-total-requests')), findsNothing);
  });

  testWidgets('an empty window is reported as empty, not as zero cost', (
    tester,
  ) async {
    final api = _FakeUsageApi(
      (days, aiId) async => _report(days: days, requests: 0, input: '0',
          output: '0', costMicros: 0, emptyDays: days),
    );

    await _pumpUsage(tester, api);
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-empty')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-total-costMicros')), findsNothing);
    expect(find.byKey(const Key('agent-usage-day-2026-12-13')), findsNothing);
  });

  testWidgets('a populated window shows totals in micros and each day', (
    tester,
  ) async {
    final api = _FakeUsageApi((days, aiId) async => _report(days: days));

    await _pumpUsage(tester, api, aiId: 'ai-1', aiLabel: '小鲸');
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-window-summary')), findsOneWidget);
    expect(find.textContaining('2026-12-07'), findsWidgets);
    expect(find.textContaining('2026-12-13'), findsWidgets);
    expect(find.textContaining('小鲸'), findsOneWidget);

    // Token counters stay exact strings, grouped for reading only.
    final input = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const Key('agent-usage-total-inputTokens')),
        matching: find.byKey(const Key('agent-usage-value')),
      ),
    );
    expect(input.data, '8,400');

    final cost = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const Key('agent-usage-total-costMicros')),
        matching: find.byKey(const Key('agent-usage-value')),
      ),
    );
    // The unit is stated; no currency or exchange rate is invented.
    expect(cost.data, '31,500 micros');
    expect(find.text('已结算成本（micros）'), findsOneWidget);
    expect(find.textContaining('不做'), findsWidgets);

    expect(find.byKey(const Key('agent-usage-day-2026-12-07')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-day-2026-12-13')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-incomplete')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an incomplete window states the unresolved counts', (
    tester,
  ) async {
    final api = _FakeUsageApi(
      (days, aiId) async => _report(
        days: days,
        unknownUsageRequests: 1,
        unsettledCostRows: 2,
      ),
    );

    await _pumpUsage(tester, api);
    await tester.pump();

    final banner = find.byKey(const Key('agent-usage-incomplete'));
    expect(banner, findsOneWidget);
    expect(
      find.descendant(of: banner, matching: find.textContaining('数据不完整')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: banner, matching: find.textContaining('7 次请求')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: banner, matching: find.textContaining('14 条成本')),
      findsOneWidget,
    );
    // The day rows carry the same evidence, not just the window banner.
    final day = find.byKey(const Key('agent-usage-day-2026-12-13'));
    expect(day, findsOneWidget);
    expect(
      find.descendant(of: day, matching: find.textContaining('未知用量 1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: day, matching: find.textContaining('未结算成本 2')),
      findsOneWidget,
    );
  });

  testWidgets('choosing another window re-reads that window length', (
    tester,
  ) async {
    final api = _FakeUsageApi((days, aiId) async => _report(days: days));

    await _pumpUsage(tester, api, aiId: 'ai-1');
    await tester.pump();
    expect(api.calls, [(7, 'ai-1')]);

    await tester.tap(find.byKey(const Key('agent-usage-window-30')));
    await tester.pump();
    await tester.pump();

    expect(api.calls, [(7, 'ai-1'), (30, 'ai-1')]);
    expect(find.byKey(const Key('agent-usage-day-2026-11-14')), findsOneWidget);
  });

  testWidgets('a disconnected host keeps the entry inert', (tester) async {
    await _pumpUsage(tester, null);
    await tester.pump();

    expect(find.byKey(const Key('agent-usage-error')), findsOneWidget);
    expect(find.byKey(const Key('agent-usage-retry')), findsOneWidget);
  });

  testWidgets('the switch center opens the panel for the selected AI', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _FakeUsageApi((days, aiId) async => _report(days: days, aiId: aiId));

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: AgentSwitchCenterScreen(
          api: _FakePolicyApi(),
          usageApi: api,
          profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final entry = find.byKey(const Key('agent-usage-entry'));
    expect(entry, findsOneWidget);
    expect(tester.widget<ListTile>(entry).enabled, isTrue);

    await tester.tap(entry);
    await tester.pump();
    await tester.pump();

    expect(find.byType(AgentUsageScreen), findsOneWidget);
    expect(api.calls, [(defaultAgentUsageDays, 'ai-1')]);
  });

  testWidgets('the switch center entry is disabled without a host', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: const AgentSwitchCenterScreen(
          api: null,
          profiles: [AgentAiOption(id: 'ai-1', label: '小鲸')],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final entry = find.byKey(const Key('agent-usage-entry'));
    expect(entry, findsOneWidget);
    expect(tester.widget<ListTile>(entry).enabled, isFalse);
    expect(find.byType(AgentUsageScreen), findsNothing);
  });
}
