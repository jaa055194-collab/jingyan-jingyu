// Evidence capture for R3/M4 PR2: group AI settings + host status UI.
//
// Real production `GroupAiSettingsScreen` + real `GroupAiApi` strict parsing
// driven through a read-only synthetic `HostConnection` (no HTTP, no database,
// no real account). Rendered with `matchesGoldenFile` — these are real Flutter
// widget renders, not mockups and not device screenshots.
//
// AFTER (this branch) writes the `-after.png` files in this directory. The
// BEFORE driver is the same file with only the `loadStats:` argument and the
// stats-only cases removed, run on the baseline worktree; see README.md.
//
// Run from `apps/client_flutter`:
//   flutter test --no-pub --update-goldens `
//     --dart-define=M4_P2_CAPTURE=true `
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf `
//     evidence/r3/batch2/M4/p2/group_ai_settings_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/group_tools/group_ai_settings_screen.dart';
import 'package:client_flutter/net/group_ai_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const String _group = 'group-evidence';
const String _settingsPath =
    '/api/v1/conversations/group-evidence/ai-settings';
const String _statsPath = '/api/v1/conversations/group-evidence/ai-stats';

/// Read-only synthetic host for the two group AI routes.
///
/// [mode] only changes the `ai-stats` body:
/// * `ledger`   — visible cost with model calls, one pending-review row and
///                `costKnown: false` (unknown is never shown as zero);
/// * `ruleOnly` — rule S1 replies only: no model call, no charge;
/// * `hidden`   — caller is not the model ledger principal: `{visible:false}`.
///
/// [statsAvailable] = false simulates an older host without the R3/M4 status
/// route (404), while `ai-settings` keeps working.
class _FixtureHost extends HostConnection {
  _FixtureHost({required this.mode, this.statsAvailable = true})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final String mode;
  final bool statsAvailable;

  static const Map<String, Object?> _settings = {
    'dailyCap': 12,
    'maxPerRound': 1,
    'minIntervalSeconds': 30,
    'autonomousInterjection': true,
    'interjectionGapSeconds': 600,
    'hosting': false,
  };

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    expect(method, 'GET', reason: 'fixture only answers reads');
    if (path == _settingsPath) {
      return Map<String, Object?>.of(_settings);
    }
    if (path == _statsPath) {
      if (!statsAvailable) {
        throw const HostRequestException(
          Failure(FailureCode.notFound, 'not found'),
        );
      }
      return Map<String, Object?>.of(switch (mode) {
        'ruleOnly' => _ruleOnlyStats,
        'hidden' => _hiddenCostStats,
        _ => _ledgerStats,
      });
    }
    throw StateError('unexpected fixture route: $path');
  }
}

const Map<String, Object?> _ledgerStats = {
  'dailyCap': 12,
  'usedToday': 5,
  'remainingToday': 7,
  'budgetDay': '2026-11-13',
  'perAi': [
    {
      'accountId': 'ai-lanjing',
      'usedToday': 3,
      'muted': true,
      'effectiveIntervalSeconds': 45,
      'nextAllowedAt': '2099-01-02T03:04:05.000Z',
    },
    {
      'accountId': 'ai-xiaojing',
      'usedToday': 2,
      'muted': false,
      'effectiveIntervalSeconds': 30,
      'nextAllowedAt': null,
    },
  ],
  'cost': {
    'visible': true,
    'modelCalls': 5,
    'settled': 3,
    'pendingReview': 1,
    'noCharge': 1,
    'costKnown': false,
  },
};

const Map<String, Object?> _ruleOnlyStats = {
  'dailyCap': 12,
  'usedToday': 2,
  'remainingToday': 10,
  'budgetDay': '2026-11-13',
  'perAi': [
    {
      'accountId': 'ai-xiaojing',
      'usedToday': 2,
      'muted': false,
      'effectiveIntervalSeconds': 30,
      'nextAllowedAt': null,
    },
  ],
  'cost': {
    'visible': true,
    'modelCalls': 0,
    'settled': 0,
    'pendingReview': 0,
    'noCharge': 0,
    'costKnown': true,
  },
};

const Map<String, Object?> _hiddenCostStats = {
  'dailyCap': 12,
  'usedToday': 5,
  'remainingToday': 7,
  'budgetDay': '2026-11-13',
  'perAi': [
    {
      'accountId': 'ai-lanjing',
      'usedToday': 3,
      'muted': true,
      'effectiveIntervalSeconds': 45,
      'nextAllowedAt': '2099-01-02T03:04:05.000Z',
    },
    {
      'accountId': 'ai-xiaojing',
      'usedToday': 2,
      'muted': false,
      'effectiveIntervalSeconds': 30,
      'nextAllowedAt': null,
    },
  ],
  'cost': {'visible': false},
};

Future<void> _loadFonts(String fontPath, String iconPath) async {
  expect(fontPath, isNotEmpty);
  expect(iconPath, isNotEmpty);
  for (final (family, path) in [
    ('Roboto', fontPath),
    ('Ahem', fontPath),
    ('FlutterTest', fontPath),
    ('MaterialIcons', iconPath),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

Future<void> _pump(
  WidgetTester tester, {
  required Size size,
  required _FixtureHost host,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final api = GroupAiApi(host);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('group-ai-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: GroupAiSettingsScreen(
          conversationId: _group,
          canEdit: true,
          loadSettings: () => api.readSettings(_group),
          loadStats: () => api.readStats(_group),
          saveSettings: ({required baseline, required draft}) =>
              api.saveSettings(_group, baseline: baseline, draft: draft),
          readMuted: (accountId) => api.readMuted(_group, accountId),
          setMuted: (accountId, {required muted}) =>
              api.setMuted(_group, accountId, muted: muted),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  const capture = bool.fromEnvironment('M4_P2_CAPTURE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  late bool fontsReady;

  setUpAll(() async {
    if (!capture) return;
    await _loadFonts(font, icons);
    fontsReady = true;
  });

  testWidgets('group AI settings + status 390x844 light (ledger cost)', (
    tester,
  ) async {
    expect(fontsReady, isTrue);
    await _pump(
      tester,
      size: const Size(390, 844),
      host: _FixtureHost(mode: 'ledger'),
    );
    expect(find.text('群 AI 状态（宿主）'), findsOneWidget);
    expect(find.text('今日成功发言：5 条 / 每日上限 12 条'), findsOneWidget);
    expect(find.text('今日剩余名额：7 条'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-member-ai-lanjing')), findsOneWidget);
    expect(find.text('已静音'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-unknown')), findsOneWidget);
    await expectLater(
      find.byKey(const Key('group-ai-evidence')),
      matchesGoldenFile('group-ai-status-390x844-after.png'),
    );
  }, skip: !capture);

  testWidgets('group AI settings + status 1280x960 light (ledger cost)', (
    tester,
  ) async {
    expect(fontsReady, isTrue);
    await _pump(
      tester,
      size: const Size(1280, 960),
      host: _FixtureHost(mode: 'ledger'),
    );
    expect(find.text('群 AI 状态（宿主）'), findsOneWidget);
    expect(find.text('模型调用尝试：5 次'), findsOneWidget);
    expect(find.text('费用明细仅模型账本主体可见'), findsNothing);
    await expectLater(
      find.byKey(const Key('group-ai-evidence')),
      matchesGoldenFile('group-ai-status-1280x960-after.png'),
    );
  }, skip: !capture);

  testWidgets('group AI status 390x844 light (rule-only cost)', (
    tester,
  ) async {
    expect(fontsReady, isTrue);
    await _pump(
      tester,
      size: const Size(390, 844),
      host: _FixtureHost(mode: 'ruleOnly'),
    );
    expect(find.text('规则回复不调用模型，无模型费用'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-model-calls')), findsNothing);
    await expectLater(
      find.byKey(const Key('group-ai-evidence')),
      matchesGoldenFile('group-ai-rules-only-390x844-after.png'),
    );
  }, skip: !capture);

  testWidgets('group AI status 390x844 light (cost hidden from non-ledger)', (
    tester,
  ) async {
    expect(fontsReady, isTrue);
    await _pump(
      tester,
      size: const Size(390, 844),
      host: _FixtureHost(mode: 'hidden'),
    );
    expect(find.text('费用明细仅模型账本主体可见'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-model-calls')), findsNothing);
    expect(find.byKey(const Key('group-ai-stats-used')), findsOneWidget);
    await expectLater(
      find.byKey(const Key('group-ai-evidence')),
      matchesGoldenFile('group-ai-cost-hidden-390x844-after.png'),
    );
  }, skip: !capture);

  testWidgets('group AI settings 390x844 light (old host without ai-stats)', (
    tester,
  ) async {
    expect(fontsReady, isTrue);
    await _pump(
      tester,
      size: const Size(390, 844),
      host: _FixtureHost(mode: 'ledger', statsAvailable: false),
    );
    expect(find.text('宿主不支持群 AI 状态查询'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);
    expect(find.byKey(const Key('group-ai-daily-cap')), findsOneWidget);
    await expectLater(
      find.byKey(const Key('group-ai-evidence')),
      matchesGoldenFile('group-ai-old-host-390x844-after.png'),
    );
  }, skip: !capture);
}
