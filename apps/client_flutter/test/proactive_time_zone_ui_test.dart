import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/features/ai_config/owner_rule_greeting_card.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:client_flutter/net/owner_rule_greeting_api.dart';
import 'package:client_flutter/net/time_zones_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';
const _greetingPath = '/api/v1/ai-profiles/profile-a/owner-rule-greeting';

Map<String, Object?> _modelSettings({bool projected = true}) => {
  'revision': 3,
  'enabled': true,
  'localMinute': 450,
  'offsetMinutes': 480,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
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

Map<String, Object?> _greetingSettings({bool projected = true}) => {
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
    'nextNominalLocal': '2026-12-20 07:30',
    'nextNominalAtUtc': '2026-12-19T23:30:00.000Z',
    'nextDueLocal': '2026-12-20 08:00',
    'nextDueUtc': '2026-12-20T00:00:00.000Z',
    'nextCatchUpUntilUtc': '2026-12-20T00:15:00.000Z',
    'nextDeferredByQuiet': true,
    'pendingState': 'scheduled',
    'asOf': '2026-12-19T13:00:00.000Z',
  },
};

class _ZoneConnection extends HostConnection {
  _ZoneConnection({
    required this.settings,
    required this.path,
    this.catalog,
    this.rejectTimeZoneWrites = false,
  }) : super(Uri.parse('http://t3-zone.invalid'), 'synthetic');

  Map<String, Object?> settings;
  final String path;
  final Map<String, Object?>? catalog;
  final bool rejectTimeZoneWrites;
  final writes = <Map<String, Object?>>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path == TimeZonesApi.path) {
      final value = catalog;
      if (value == null) {
        throw const HostRequestException(
          Failure(FailureCode.notFound, 'synthetic'),
        );
      }
      return value;
    }
    expect(path, this.path);
    if (method == 'GET') return settings;
    expect(method, 'PUT');
    writes.add(Map<String, Object?>.of(body!));
    if (body.containsKey('timeZoneId')) {
      if (rejectTimeZoneWrites) {
        throw const HostRequestException(
          Failure(FailureCode.invalidArgument, 'synthetic'),
        );
      }
      final zone = body['timeZoneId'];
      settings = {
        ...settings,
        'timeZoneId': zone,
        'timeZoneSource': zone == null ? 'legacy_offset' : 'iana',
      };
    }
    for (final key in [
      'enabled',
      'localMinute',
      'offsetMinutes',
      'quietStartMinute',
      'quietEndMinute',
      'intervalMinutes',
    ]) {
      settings[key] = body[key];
    }
    settings['revision'] = (settings['revision']! as int) + 1;
    return settings;
  }
}

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pumpModel(WidgetTester tester, _ZoneConnection host) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: OwnerModelProactiveCard(
            // 每个假宿主一份独立状态：避免同一位置复用上一个卡片的 State。
            key: ValueKey(host),
            api: OwnerModelProactiveApi(host),
            profileId: _ai,
            aiLabel: '主动示例 A',
            isCurrent: () => true,
            canContactHost: () => true,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpGreeting(WidgetTester tester, _ZoneConnection host) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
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
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('模型主动：新宿主展示下次计划/静默顺延/补发截止并可写入 IANA 时区', (
    tester,
  ) async {
    final host = _ZoneConnection(
      settings: _modelSettings(),
      path: _settingsPath,
    );
    addTearDown(host.close);
    await _pumpModel(tester, host);
    await _tap(tester, 'owner-model-proactive-read');

    expect(_key('owner-model-proactive-timezone'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(_key('owner-model-proactive-timezone'))
          .controller!
          .text,
      'Asia/Shanghai',
    );
    expect(
      find.text('下次计划（本地名义时刻）：2026-12-20 07:30（Asia/Shanghai）'),
      findsOneWidget,
    );
    expect(find.textContaining('名义时刻对应 UTC：2026-12-19T23:30:00.000Z'), findsOneWidget);
    expect(find.textContaining('静默顺延：名义时刻落在静默窗内'), findsOneWidget);
    expect(find.textContaining('15 分钟内可补发'), findsWidgets);
    expect(find.text('待处理状态：已排程'), findsOneWidget);
    expect(_key('owner-model-proactive-zone-migration'), findsNothing);

    await _tap(tester, 'owner-model-proactive-zone-chip-America/New_York');
    await _tap(tester, 'owner-model-proactive-review');
    expect(find.textContaining('America/New_York（IANA）'), findsOneWidget);
    expect(host.writes, isEmpty);
    await _tap(tester, 'owner-model-proactive-confirm');
    expect(host.writes.single['timeZoneId'], 'America/New_York');
    expect(host.writes.single['enabled'], isTrue);
    expect(
      tester
          .widget<TextField>(_key('owner-model-proactive-timezone'))
          .controller!
          .text,
      'America/New_York',
    );
  });

  testWidgets('模型主动：旧宿主 400 时回退到只提交偏移并如实说明', (tester) async {
    final host = _ZoneConnection(
      settings: _modelSettings(projected: false),
      path: _settingsPath,
      rejectTimeZoneWrites: true,
    );
    addTearDown(host.close);
    await _pumpModel(tester, host);
    await _tap(tester, 'owner-model-proactive-read');

    // 旧宿主没有投影：只显示固定偏移来源与显式降级。
    expect(find.textContaining('仅固定偏移 UTC+08:00'), findsOneWidget);
    expect(find.textContaining('宿主未提供'), findsOneWidget);
    expect(_key('owner-model-proactive-zone-migration'), findsOneWidget);

    await _tap(tester, 'owner-model-proactive-zone-chip-Asia/Tokyo');
    await _tap(tester, 'owner-model-proactive-review');
    await _tap(tester, 'owner-model-proactive-confirm');

    expect(host.writes, hasLength(2));
    expect(host.writes.first['timeZoneId'], 'Asia/Tokyo');
    expect(host.writes.last.containsKey('timeZoneId'), isFalse);
    expect(find.text('当前宿主不支持 IANA 时区，已保留固定偏移；时区选择未生效。'), findsOneWidget);
  });

  testWidgets('模型主动：仅 IANA（偏移留空）可复核，两者皆缺不可复核', (tester) async {
    final host = _ZoneConnection(
      settings: _modelSettings(),
      path: _settingsPath,
    );
    addTearDown(host.close);
    await _pumpModel(tester, host);
    await _tap(tester, 'owner-model-proactive-read');

    await tester.ensureVisible(_key('owner-model-proactive-offset'));
    await tester.enterText(_key('owner-model-proactive-offset'), '');
    await tester.pump();
    // 已存 IANA 仍可用：草稿有效。
    expect(
      tester.widget<FilledButton>(_key('owner-model-proactive-review')).onPressed,
      isNotNull,
    );

    await tester.enterText(_key('owner-model-proactive-timezone'), '');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('owner-model-proactive-review')).onPressed,
      isNull,
    );

    await tester.enterText(_key('owner-model-proactive-timezone'), 'Not A Zone');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('owner-model-proactive-review')).onPressed,
      isNull,
    );
    expect(find.textContaining('请输入合法 IANA 时区名'), findsOneWidget);
  });

  testWidgets('模型主动：宿主时区列表按需读取、筛选并回填；不可用时提示回退', (
    tester,
  ) async {
    final withCatalog = _ZoneConnection(
      settings: _modelSettings(),
      path: _settingsPath,
      catalog: {
        'dataVersion': '2026e',
        'ids': ['UTC', 'Asia/Shanghai', 'America/New_York'],
      },
    );
    addTearDown(withCatalog.close);
    await _pumpModel(tester, withCatalog);
    await _tap(tester, 'owner-model-proactive-read');
    await _tap(tester, 'owner-model-proactive-zone-catalog');
    expect(_key('owner-model-proactive-zone-dialog'), findsOneWidget);
    await tester.enterText(_key('owner-model-proactive-zone-filter'), 'New_York');
    await tester.pumpAndSettle();
    expect(_key('owner-model-proactive-zone-option-America/New_York'), findsOneWidget);
    expect(_key('owner-model-proactive-zone-option-Asia/Shanghai'), findsNothing);
    await _tap(tester, 'owner-model-proactive-zone-option-America/New_York');
    expect(
      tester
          .widget<TextField>(_key('owner-model-proactive-timezone'))
          .controller!
          .text,
      'America/New_York',
    );

    final withoutCatalog = _ZoneConnection(
      settings: _modelSettings(),
      path: _settingsPath,
    );
    addTearDown(withoutCatalog.close);
    await _pumpModel(tester, withoutCatalog);
    await _tap(tester, 'owner-model-proactive-read');
    await _tap(tester, 'owner-model-proactive-zone-catalog');
    expect(_key('owner-model-proactive-zone-catalog-problem'), findsOneWidget);
    expect(_key('owner-model-proactive-zone-dialog'), findsNothing);
  });

  testWidgets('规则问候：展示投影并可写入 IANA 时区', (tester) async {
    final host = _ZoneConnection(
      settings: _greetingSettings(),
      path: _greetingPath,
    );
    addTearDown(host.close);
    await _pumpGreeting(tester, host);
    await _tap(tester, 'owner-rule-greeting-read');

    expect(
      find.text('下次计划（本地名义时刻）：2026-12-20 07:30（Asia/Shanghai）'),
      findsOneWidget,
    );
    expect(find.textContaining('静默顺延：名义时刻落在静默窗内'), findsOneWidget);
    await _tap(tester, 'owner-rule-greeting-zone-chip-America/New_York');
    await _tap(tester, 'owner-rule-greeting-review');
    expect(find.textContaining('America/New_York（IANA）'), findsOneWidget);
    await _tap(tester, 'owner-rule-greeting-confirm');
    expect(host.writes.single['timeZoneId'], 'America/New_York');
  });
}
