import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/features/ai_config/owner_rule_greeting_card.dart';
import 'package:client_flutter/features/companion/agent_schedules_screen.dart';
import 'package:client_flutter/features/companion/visibility_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:client_flutter/net/owner_rule_greeting_api.dart';
import 'package:client_flutter/net/owner_visibility_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// R3/T3 Before/After evidence: settings next-plan / skip-reason / timezone
/// selection, per-ID personal timers and the removal of reply-waiting
/// (「等回复」) presentation.
///
/// Same driver, viewport (390x844, DPR 1), light app theme, fonts and fixed
/// scenario data on both revisions. BEFORE runs on main@1bb7b3fa.
///
/// The synthetic host returns the legacy settings shape in BOTH stages; the
/// T3 plan-projection fields are only added for the AFTER stage, because the
/// baseline client rejects unknown keys (`StrictJsonObject`). Every other
/// fixture (visibility, agent schedules, persona, quiet window, times) is
/// byte-identical across stages; the baseline client simply ignores the
/// optional schedule fields it does not know.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub --update-goldens \
///     evidence/r3/batch1/T3/t3_settings_capture_test.dart \
///     --dart-define=CAPTURE_STAGE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=`<Flutter SDK>`\bin\cache\artifacts\material_fonts\materialicons-regular.otf
const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';
const _greetingPath = '/api/v1/ai-profiles/profile-a/owner-rule-greeting';
const _globalProactivePath = '/api/v1/accounts/me/owner-model-proactive';
const _globalGreetingPath = '/api/v1/accounts/me/owner-rule-greetings';
const _visibilityPath = '/api/v1/ai-profiles/profile-a/visibility';
const _healthPath = '/api/v1/ai-profiles/profile-a/visibility/health';
const _schedulesPath = '/api/v1/agent-schedules';

/// Fixed scenario: one authorized AI (active, budget ready, L3) with a daily
/// 07:30 plan in Asia/Shanghai and a 23:00–08:00 quiet window. 07:30 falls
/// inside quiet, so T3 must show the nominal local time, the quiet deferral to
/// 08:00, the matching UTC/offset, the 15-minute catch-up deadline and the
/// concrete skip reason.
Map<String, Object?> _modelSettings({
  required bool projected,
  String? timeZoneId = 'Asia/Shanghai',
  int offsetMinutes = 480,
  int localMinute = 450,
}) => {
  'revision': 3,
  'enabled': true,
  'localMinute': localMinute,
  'offsetMinutes': offsetMinutes,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'globalBlocked': false,
  'globalRevision': 1,
  'socialLevel': 'L3',
  'chatRevision': 2,
  'budgetReady': true,
  'lastSentAt': '2026-12-18T23:30:00.000Z',
  'actor': 'self',
  'changedAt': '2026-12-18T01:05:00.000Z',
  'reason': '她把每日时间改到 07:30',
  if (projected) ...{
    'timeZoneId': timeZoneId,
    'zoneRevision': 2,
    'timeZoneSource': timeZoneId == null ? 'legacy_offset' : 'iana',
    'effectiveOffsetMinutes': offsetMinutes,
    'zoneDataVersion': '2026e',
    'catchUpMinutes': 15,
    'nextPlanLocalDay': '2026-12-20',
    'nextPlanSlot': localMinute,
    'nextNominalLocal': '2026-12-20 07:30',
    'nextNominalAtUtc': '2026-12-19T23:30:00.000Z',
    'nextDueLocal': '2026-12-20 08:00',
    'nextDueUtc': '2026-12-20T00:00:00.000Z',
    'nextCatchUpUntilUtc': '2026-12-20T00:15:00.000Z',
    'nextDeferredByQuiet': true,
    'pendingState': 'scheduled',
    'pendingReason': null,
    'lastAttemptAt': '2026-12-18T23:30:00.000Z',
    'lastSkipReason': 'expired',
    'lastSkipDetail': 'validity_elapsed',
    'lastSkipAt': '2026-12-18T23:45:00.000Z',
    'asOf': '2026-12-19T13:00:00.000Z',
  },
};

/// 纽约春季切夏令时：相邻两日 08:00 只隔 23 小时，AI 级 24 小时冷却会挡第二条。
Map<String, Object?> _cooldownSettings({required bool projected}) => {
  ..._modelSettings(
    projected: false,
    timeZoneId: 'America/New_York',
    offsetMinutes: -300,
    localMinute: 480,
  ),
  if (projected) ...{
    'timeZoneId': 'America/New_York',
    'zoneRevision': 2,
    'timeZoneSource': 'iana',
    'effectiveOffsetMinutes': -240,
    'zoneDataVersion': '2026e',
    'catchUpMinutes': 15,
    'nextPlanLocalDay': '2026-03-09',
    'nextPlanSlot': 480,
    'nextNominalLocal': '2026-03-09 08:00',
    'nextNominalAtUtc': '2026-03-09T12:00:00.000Z',
    'nextDueLocal': '2026-03-09 08:00',
    'nextDueUtc': '2026-03-09T12:00:00.000Z',
    'nextCatchUpUntilUtc': '2026-03-09T12:15:00.000Z',
    'nextDeferredByQuiet': false,
    'pendingState': 'blocked',
    'pendingReason': 'quota_ai_cooldown',
    'lastAttemptAt': '2026-03-08T12:00:00.000Z',
    'lastSkipReason': 'quota',
    'lastSkipDetail': 'quota_ai_cooldown',
    'lastSkipAt': '2026-03-08T12:00:00.000Z',
    'asOf': '2026-03-09T11:50:00.000Z',
  },
};

Map<String, Object?> _greetingSettings({required bool projected}) => {
  'revision': 2,
  'enabled': true,
  'localMinute': 450,
  'offsetMinutes': 480,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'globalBlocked': false,
  'globalRevision': 1,
  'socialLevel': 'L3',
  'chatRevision': 2,
  'budgetReady': true,
  'lastSentAt': null,
  if (projected) ...{
    'timeZoneId': 'Asia/Shanghai',
    'zoneRevision': 2,
    'timeZoneSource': 'iana',
    'effectiveOffsetMinutes': 480,
    'zoneDataVersion': '2026e',
    'catchUpMinutes': 15,
    'nextPlanLocalDay': '2026-12-20',
    'nextPlanSlot': 450,
    'nextNominalLocal': '2026-12-20 07:30',
    'nextNominalAtUtc': '2026-12-19T23:30:00.000Z',
    'nextDueLocal': '2026-12-20 08:00',
    'nextDueUtc': '2026-12-20T00:00:00.000Z',
    'nextCatchUpUntilUtc': '2026-12-20T00:15:00.000Z',
    'nextDeferredByQuiet': true,
    'pendingState': 'scheduled',
    'pendingReason': null,
    'lastAttemptAt': null,
    'lastSkipReason': null,
    'lastSkipDetail': null,
    'lastSkipAt': null,
    'asOf': '2026-12-19T13:00:00.000Z',
  },
};

Map<String, Object?> _global({int revision = 1, bool blocked = false}) => {
  'revision': revision,
  'blocked': blocked,
};

Map<String, Object?> _switches() => {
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
      'state': 'denied',
      'reason': 'default_off',
      'disableHint': 'AI 设置 → 召回授权',
    },
  ],
};

Map<String, Object?> _health() => {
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
        'itemId': 'greeting-1',
        'deliveredCount': 2,
        'unansweredStreak': 2,
        'paused': true,
        'pauseReason': 'two_unanswered',
        'lastDeliveredAt': '2026-12-18T00:00:00.000Z',
        'lastResponseAt': null,
      },
    ],
    'pendingItems': 1,
    'pausedItems': 1,
  },
};

Map<String, Object?> _schedules() => {
  'schedules': [
    {
      'scheduleId': 's-1',
      'aiId': _ai,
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
      'aiId': _ai,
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

class _ScenarioConnection extends HostConnection {
  _ScenarioConnection({
    required this.settings,
    required this.path,
  }) : super(Uri.parse('http://t3-settings.invalid'), 'synthetic');

  Map<String, Object?> settings;
  final String path;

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
    expect(retryAuthentication, isFalse);
    if (path == this.path) return settings;
    if (path == _settingsPath) return _modelSettings(projected: false);
    if (path == _greetingPath) return _greetingSettings(projected: false);
    if (path == _globalProactivePath || path == _globalGreetingPath) {
      return _global();
    }
    if (path == _healthPath) return _health();
    if (path == _visibilityPath) return _switches();
    if (path == _schedulesPath || path.startsWith('$_schedulesPath?')) {
      return _schedules();
    }
    throw StateError('unexpected read in T3 capture: $method $path');
  }
}

Future<void> _loadFonts() async {
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(font, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  final fontBytes = File(font).readAsBytesSync();
  final iconBytes = File(icons).readAsBytesSync();
  for (final family in ['Roboto', 'Ahem', 'FlutterTest']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(fontBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    // Chip 标签不走 textTheme；测试环境默认字体是 Ahem 方块，这里与正文统一。
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
  );
}

void _viewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _scrollTo(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

/// 卡顶帧：读完后卡片会自行锚定滚动，两个阶段都回到卡片顶部再截，保证同框。
Future<void> _scrollTop(WidgetTester tester, GlobalKey boundary) async {
  final scrollable = find
      .descendant(of: find.byKey(boundary), matching: find.byType(Scrollable))
      .first;
  tester.state<ScrollableState>(scrollable).position.jumpTo(0);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const after = stage == 'after';

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('$stage/$name.png'),
    );
  }

  Future<GlobalKey> pump(WidgetTester tester, Widget home) async {
    await _loadFonts();
    _viewport(tester);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: home,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return boundary;
  }

  Widget modelCard(_ScenarioConnection host) => Scaffold(
    body: SingleChildScrollView(
      child: OwnerModelProactiveCard(
        api: OwnerModelProactiveApi(host),
        profileId: _ai,
        aiLabel: '主动示例 A',
        isCurrent: () => true,
        canContactHost: () => true,
      ),
    ),
  );

  testWidgets('T3 model proactive settings', (tester) async {
    expect(stage, anyOf('before', 'after'));
    final host = _ScenarioConnection(
      settings: _modelSettings(projected: after),
      path: _settingsPath,
    );
    addTearDown(host.close);
    final boundary = await pump(tester, modelCard(host));
    await _tap(tester, 'owner-model-proactive-read');
    expect(find.text('已授权模型主动联系'), findsOneWidget);
    await _scrollTop(tester, boundary);
    await capture(tester, boundary, 'model-settings');

    // Timezone editor area: the IANA field on AFTER, the legacy offset field
    // on BEFORE (same position in the form).
    await _scrollTo(
      tester,
      after
          ? 'owner-model-proactive-timezone'
          : 'owner-model-proactive-offset',
    );
    await capture(tester, boundary, 'model-timezone');
  });

  testWidgets('T3 model proactive cross-DST cooldown', (tester) async {
    expect(stage, anyOf('before', 'after'));
    final host = _ScenarioConnection(
      settings: _cooldownSettings(projected: after),
      path: _settingsPath,
    );
    addTearDown(host.close);
    final boundary = await pump(tester, modelCard(host));
    await _tap(tester, 'owner-model-proactive-read');
    expect(find.text('已授权模型主动联系'), findsOneWidget);
    await _scrollTop(tester, boundary);
    await capture(tester, boundary, 'model-cooldown');
  });

  testWidgets('T3 rule greeting settings', (tester) async {
    expect(stage, anyOf('before', 'after'));
    final host = _ScenarioConnection(
      settings: _greetingSettings(projected: after),
      path: _greetingPath,
    );
    addTearDown(host.close);
    final boundary = await pump(
      tester,
      Scaffold(
        body: SingleChildScrollView(
          child: OwnerRuleGreetingCard(
            api: OwnerRuleGreetingApi(host),
            profileId: _ai,
            aiLabel: '主动示例 A',
            isCurrent: () => true,
            canContactHost: () => true,
          ),
        ),
      ),
    );
    await _tap(tester, 'owner-rule-greeting-read');
    expect(find.text('已授权规则问候'), findsOneWidget);
    await _scrollTop(tester, boundary);
    await capture(tester, boundary, 'rule-settings');

    await _scrollTo(
      tester,
      after ? 'owner-rule-greeting-timezone' : 'owner-rule-greeting-offset',
    );
    await capture(tester, boundary, 'rule-timezone');
  });

  testWidgets('T3 visibility health', (tester) async {
    expect(stage, anyOf('before', 'after'));
    final host = _ScenarioConnection(
      settings: _modelSettings(projected: false),
      path: _settingsPath,
    );
    addTearDown(host.close);
    final boundary = await pump(
      tester,
      VisibilityScreen(
        api: OwnerVisibilityApi(host),
        aiAccountId: _ai,
        aiDisplayName: '主动示例 A',
      ),
    );
    expect(_key('visibility-body'), findsOneWidget);
    await capture(tester, boundary, 'visibility');
  });

  testWidgets('T3 agent schedules', (tester) async {
    expect(stage, anyOf('before', 'after'));
    final host = _ScenarioConnection(
      settings: _modelSettings(projected: false),
      path: _settingsPath,
    );
    addTearDown(host.close);
    final boundary = await pump(
      tester,
      AgentSchedulesScreen(
        api: AgentSchedulesApi(host),
        aiAccountId: _ai,
        aiDisplayName: '主动示例 A',
      ),
    );
    expect(_key('agent-schedules-body'), findsOneWidget);
    await capture(tester, boundary, 'agent-schedules');
  });
}
