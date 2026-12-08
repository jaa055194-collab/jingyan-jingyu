import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';
const _historyPath =
    '/api/v1/ai-profiles/profile-a/owner-model-proactive/history';
const _revertPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive/revert';

Map<String, Object?> settingsJson({
  int revision = 3,
  bool enabled = false,
  int localMinute = 540,
  int? offsetMinutes,
  String? actor = 'owner',
  String? changedAt = '2026-11-30T02:00:00.000Z',
  String? reason = '主人调整为每天一次',
}) => {
  'revision': revision,
  'enabled': enabled,
  'localMinute': localMinute,
  'offsetMinutes': offsetMinutes,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'globalBlocked': false,
  'globalRevision': 0,
  'socialLevel': 'L3',
  'chatRevision': 1,
  'budgetReady': true,
  'lastSentAt': null,
  'actor': actor,
  'changedAt': changedAt,
  'reason': reason,
};

Map<String, Object?> historyRow({
  required int revision,
  required String actor,
  required int local,
  required int interval,
  required String reason,
}) => {
  'revision': revision,
  'actor': actor,
  'changedAt': '2026-11-30T0$revision:00:00.000Z',
  'reason': reason,
  'before': {
    'enabled': true,
    'localMinute': local + 30,
    'quietStartMinute': 1380,
    'quietEndMinute': 480,
    'intervalMinutes': interval + 60,
  },
  'after': {
    'enabled': true,
    'localMinute': local,
    'quietStartMinute': 1380,
    'quietEndMinute': 480,
    'intervalMinutes': interval,
  },
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://proactive-ui.invalid'), 'synthetic');

  Map<String, Object?> settings = settingsJson();
  final writes = <(String method, String path, Map<String, Object?>? body)>[];
  int historyReads = 0;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    writes.add((method, path, body));
    expect(retryAuthentication, isFalse);
    if (path == _settingsPath && method == 'GET') return settings;
    if (path == _historyPath && method == 'GET') {
      historyReads++;
      return {
        'items': [
          historyRow(
            revision: 1,
            actor: 'self',
            local: 600,
            interval: 1440,
            reason: '她觉得白天太忙，改到十点',
          ),
          historyRow(
            revision: 2,
            actor: 'owner',
            local: 555,
            interval: 720,
            reason: '主人调整频率',
          ),
        ],
      };
    }
    if (path == _revertPath && method == 'POST') {
      settings = settingsJson(
        revision: 4,
        localMinute: 600,
        actor: 'owner',
        reason: '一键改回版本 1',
      );
      return settings;
    }
    throw HostRequestException(
      const Failure(FailureCode.invalidArgument, 'synthetic'),
    );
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

Future<void> _pump(WidgetTester tester, _FakeConnection host) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: OwnerModelProactiveCard(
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

void main() {
  late _FakeConnection host;
  setUp(() {
    host = _FakeConnection();
  });
  tearDown(() async {
    await host.close();
  });

  testWidgets('shows who changed the settings, when and why', (t) async {
    await _pump(t, host);
    await _tap(t, 'owner-model-proactive-read');
    expect(find.textContaining('最近变更：主人'), findsOneWidget);
    expect(find.textContaining('理由：主人调整为每天一次'), findsOneWidget);
  });

  testWidgets('reads history and reverts a version after confirmation', (
    t,
  ) async {
    await _pump(t, host);
    await _tap(t, 'owner-model-proactive-read');
    await _tap(t, 'owner-model-proactive-history-read');
    expect(host.historyReads, 1);
    expect(find.textContaining('版本 1 · 她自己'), findsOneWidget);
    expect(find.textContaining('版本 2 · 主人'), findsOneWidget);
    expect(find.textContaining('理由：她觉得白天太忙'), findsOneWidget);
    expect(find.textContaining('旧值：启用：是 · 每日 10:30'), findsOneWidget);
    expect(find.textContaining('新值：启用：是 · 每日 10:00'), findsOneWidget);

    await _tap(t, 'owner-model-proactive-revert-1');
    expect(find.text('确认改回版本 1？'), findsOneWidget);
    expect(host.writes.where((write) => write.$1 == 'POST'), isEmpty);
    await _tap(t, 'owner-model-proactive-revert-confirm');
    // The revert POST is followed by a fresh settings GET; find the write.
    final revert = host.writes.where((write) => write.$1 == 'POST').last;
    expect(revert.$2, _revertPath);
    expect(revert.$3, {'targetRevision': 1, 'expectedRevision': 3});
    expect(find.textContaining('已改回版本 1'), findsOneWidget);
  });

  testWidgets('old host without source fields stays readable', (t) async {
    host.settings = settingsJson(
      actor: null,
      changedAt: null,
      reason: null,
    );
    await _pump(t, host);
    await _tap(t, 'owner-model-proactive-read');
    expect(find.textContaining('旧宿主未记录来源'), findsOneWidget);
  });
}
