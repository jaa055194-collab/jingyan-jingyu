import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/features/agent/agent_usage.dart';
import 'package:client_flutter/features/agent/agent_usage_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// After harness for the P4-c2 Agent usage & cost panel.
///
///   flutter test --no-pub --update-goldens \
///     evidence/agent-cost-panel/after_usage_panel_capture_test.dart \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
///
/// Every golden is a real rasterization of a 390x844, DPR 1 viewport under
/// `buildAppTheme(Brightness.light)`; no screenshot is drawn by hand.
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Map<String, Object?> _bucket({
  String input = '0',
  String output = '0',
  int costMicros = 0,
  int requests = 0,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
}) => {
  'inputTokens': input,
  'outputTokens': output,
  'totalTokens': (BigInt.parse(input) + BigInt.parse(output)).toString(),
  'costMicros': costMicros,
  'requests': requests,
  'unknownUsageRequests': unknownUsageRequests,
  'unsettledCostRows': unsettledCostRows,
};

/// A host-shaped window: 7 ascending recorded budget days, 2 of them quiet,
/// whose totals are exactly the sum of the buckets.
Map<String, Object?> _payload({
  String? aiId,
  int unknownUsageRequests = 0,
  int unsettledCostRows = 0,
}) {
  const days = 7;
  const end = '2026-12-13';
  final dates = <String>[
    for (var i = days - 1; i >= 0; i--)
      DateTime.utc(2026, 12, 13)
          .subtract(Duration(days: i))
          .toIso8601String()
          .substring(0, 10),
  ];
  final buckets = <Map<String, Object?>>[
    for (var i = 0; i < dates.length; i++)
      {
        'day': dates[i],
        if (aiId != null) 'aiId': aiId,
        ...(i < 2
            ? _bucket()
            : _bucket(
                input: '18400',
                output: '6200',
                costMicros: 31500,
                requests: 6,
                unknownUsageRequests: unknownUsageRequests,
                unsettledCostRows: unsettledCostRows,
              )),
      },
  ];
  final active = days - 2;
  return {
    'window': 'agentRolling',
    'basis': 'recordedBudgetDay',
    'windowDays': days,
    'offsetMinutes': 480,
    'startDay': dates.first,
    'endDay': end,
    if (aiId != null) 'aiId': aiId,
    'totals': _bucket(
      input: (BigInt.from(18400) * BigInt.from(active)).toString(),
      output: (BigInt.from(6200) * BigInt.from(active)).toString(),
      costMicros: 31500 * active,
      requests: 6 * active,
      unknownUsageRequests: unknownUsageRequests * active,
      unsettledCostRows: unsettledCostRows * active,
    ),
    'days': buckets,
    'incomplete':
        unknownUsageRequests * active > 0 || unsettledCostRows * active > 0,
  };
}

final class _CaptureUsageApi implements AgentUsageApi {
  _CaptureUsageApi(this.reply);

  final AgentUsageReport Function(int days, String? aiId) reply;

  @override
  Future<AgentUsageReport> readUsage({
    int days = defaultAgentUsageDays,
    String? aiId,
  }) async => reply(days, aiId);
}

final class _CapturePolicyApi implements AgentPolicyApi {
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

Future<void> _loadFonts() async {
  final cjkBytes = await File(_cjk).readAsBytes();
  final iconBytes = await File(_icons).readAsBytes();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'),
    // buildAppTheme pins the chip label to its own text theme, so the capture
    // font has to be applied there too or the window chips rasterize as tofu.
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_cjk.isEmpty || _icons.isEmpty || !File(_cjk).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }

  setUpAll(_loadFonts);

  Future<void> pumpPanel(
    WidgetTester tester, {
    required Key boundary,
    required AgentUsageApi api,
    String? aiId,
    String? aiLabel,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: AgentUsageScreen(api: api, aiId: aiId, aiLabel: aiLabel),
        ),
      ),
    );
    await _settle(tester);
  }

  testWidgets('after: switch center with the usage entry 390x844 light', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('agent-cost-panel-after-switch-center'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: AgentSwitchCenterScreen(
            api: _CapturePolicyApi(),
            usageApi: _CaptureUsageApi(
              (days, aiId) => AgentUsageReport.fromJson(
                _payload(aiId: aiId),
                expectedDays: days,
                expectedAiId: aiId,
              ),
            ),
            profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
          ),
        ),
      ),
    );
    await _settle(tester);
    await expectLater(
      find.byKey(const Key('agent-cost-panel-after-switch-center')),
      matchesGoldenFile('../agent-cost-panel/after/switch-center.png'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('after: usage window, totals and micros 390x844 light', (
    tester,
  ) async {
    const boundary = Key('agent-cost-panel-after-window');
    await pumpPanel(
      tester,
      boundary: boundary,
      api: _CaptureUsageApi(
        (days, aiId) => AgentUsageReport.fromJson(
          _payload(aiId: aiId),
          expectedDays: days,
          expectedAiId: aiId,
        ),
      ),
      aiId: 'ai-1',
      aiLabel: '小鲸',
    );
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('../agent-cost-panel/after/usage-panel.png'),
    );
    expect(tester.takeException(), isNull);

    // The per-day list is reached by scrolling, so it gets its own raster.
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -420),
    );
    await _settle(tester);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('../agent-cost-panel/after/usage-panel-days.png'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('after: an incomplete window says so 390x844 light', (
    tester,
  ) async {
    const boundary = Key('agent-cost-panel-after-incomplete');
    await pumpPanel(
      tester,
      boundary: boundary,
      api: _CaptureUsageApi(
        (days, aiId) => AgentUsageReport.fromJson(
          _payload(aiId: aiId, unknownUsageRequests: 1, unsettledCostRows: 2),
          expectedDays: days,
          expectedAiId: aiId,
        ),
      ),
      aiId: 'ai-1',
      aiLabel: '小鲸',
    );
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile(
        '../agent-cost-panel/after/usage-panel-incomplete.png',
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
