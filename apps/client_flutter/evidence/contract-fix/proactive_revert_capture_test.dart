import 'dart:io';

import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for the proactive revert receipt contract fix.
///
/// The fake host returns the REAL revert receipt shape (host
/// owner_model_proactive.dart:633-644): a history-style record with only the
/// schedule fields. On the baseline revision the client parses that receipt as
/// the full settings DTO, fails, and shows 「提交结果未知」 even though the
/// revert succeeded; on the fixed revision the receipt is validated and the
/// fresh GET shows 「已改回版本 1」. Same driver, viewport, theme and fonts.
const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';
const _historyPath =
    '/api/v1/ai-profiles/profile-a/owner-model-proactive/history';
const _revertPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive/revert';

Map<String, Object?> settingsJson({int revision = 3}) => {
  'revision': revision,
  'enabled': false,
  'localMinute': 540,
  'offsetMinutes': null,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'globalBlocked': false,
  'globalRevision': 0,
  'socialLevel': 'L3',
  'chatRevision': 1,
  'budgetReady': true,
  'lastSentAt': null,
  'actor': 'owner',
  'changedAt': '2026-11-30T02:00:00.000Z',
  'reason': '主人调整为每天一次',
};

/// The real host revert receipt: schedule fields only.
Map<String, Object?> revertReceipt(int revision) => {
  'revision': revision,
  'localMinute': 540,
  'offsetMinutes': null,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'dailyLimit': 3,
  'actor': 'owner',
  'changedAt': '2026-11-30T03:00:00.000Z',
  'reason': '回滚到版本 1',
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
      settings = settingsJson(revision: 4);
      return revertReceipt(4);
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

void main() {
  testWidgets('proactive revert receipt before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final host = _FakeConnection();
    addTearDown(host.close);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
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
      ),
    );
    await tester.pumpAndSettle();

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('proactive-revert-$stage-$name.png'),
      );
    }

    await _tap(tester, 'owner-model-proactive-read');
    await _tap(tester, 'owner-model-proactive-history-read');
    await capture('history');
    await _tap(tester, 'owner-model-proactive-revert-1');
    expect(find.text('确认改回版本 1？'), findsOneWidget);
    await _tap(tester, 'owner-model-proactive-revert-confirm');
    await capture('reverted');
  });
}
