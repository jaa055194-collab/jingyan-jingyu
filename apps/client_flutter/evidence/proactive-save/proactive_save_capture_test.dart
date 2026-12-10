import 'dart:io';

import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for the proactive-contact settings save fix.
///
/// Scenario mirrors the owner's report: the AI is unauthorized, the B3 budget
/// is temporarily unavailable and the interval was edited to 144. On the
/// baseline revision (5862d61) the only write action 「复核并授权」 is disabled by
/// the budget gate and no other save path exists, so the edited schedule can
/// never be persisted. On the fixed revision 「保存设置（保持未授权）」 opens a
/// confirmation and writes the schedule with enabled=false (host CAS only).
/// Same driver, viewport (390x844), light Material 3 theme, fonts and scroll
/// anchoring on both revisions; run with --update-goldens, see README.md.
const _ai = 'profile-a';
const _settingsPath = '/api/v1/ai-profiles/profile-a/owner-model-proactive';

Map<String, Object?> settingsJson({int revision = 0}) => {
  'revision': revision,
  'enabled': false,
  'localMinute': 540,
  'offsetMinutes': 480,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'globalBlocked': false,
  'globalRevision': 0,
  'socialLevel': 'L4',
  'chatRevision': 1,
  'budgetReady': false,
  'lastSentAt': null,
};

class _FakeConnection extends HostConnection {
  _FakeConnection()
    : super(Uri.parse('http://proactive-save.invalid'), 'synthetic');

  Map<String, Object?> settings = settingsJson();
  final writes = <(String method, String path, Map<String, Object?>? body)>[];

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
    expect(path, _settingsPath);
    if (method == 'GET') return settings;
    expect(method, 'PUT');
    expect(body!['expectedRevision'], settings['revision']);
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

Future<void> _enter(WidgetTester tester, String id, String text) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, text);
  await tester.pump();
}

void main() {
  testWidgets('proactive settings save before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    expect(font, isNotEmpty);
    expect(icons, isNotEmpty);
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
    tester.view.physicalSize = const Size(390, 1000);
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
          debugShowCheckedModeBanner: false,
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
        matchesGoldenFile('proactive-save-$stage-$name.png'),
      );
    }

    await _tap(tester, 'owner-model-proactive-read');
    await _enter(tester, 'owner-model-proactive-interval', '144');
    // Frame the whole card identically on both revisions: status, budget gate,
    // edited interval and the action row all fit the 390x1000 viewport.
    final scrollable = find
        .descendant(of: find.byKey(boundary), matching: find.byType(Scrollable))
        .first;
    tester.state<ScrollableState>(scrollable).position.jumpTo(0);
    await tester.pumpAndSettle();
    if (stage == 'before') {
      expect(_key('owner-model-proactive-save'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(_key('owner-model-proactive-review'))
            .onPressed,
        isNull,
      );
    } else {
      expect(_key('owner-model-proactive-save'), findsOneWidget);
    }
    await capture('draft');

    if (stage == 'after') {
      await _tap(tester, 'owner-model-proactive-save');
      expect(find.text('确认保存主动联系设置'), findsOneWidget);
      await tester.ensureVisible(_key('owner-model-proactive-save-confirm'));
      await tester.pumpAndSettle();
      await capture('confirm');
      await _tap(tester, 'owner-model-proactive-save-confirm');
      expect(host.writes.last.$3!['enabled'], false);
      expect(host.writes.last.$3!['intervalMinutes'], 144);
      await tester.ensureVisible(_key('owner-model-proactive-state'));
      await tester.pumpAndSettle();
      await capture('saved');
    } else {
      // The disabled enable button cannot open any confirmation.
      await _tap(tester, 'owner-model-proactive-review');
      expect(_key('owner-model-proactive-confirm'), findsNothing);
      expect(host.writes.where((w) => w.$1 == 'PUT'), isEmpty);
    }
  });
}