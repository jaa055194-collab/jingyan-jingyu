import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After headless evidence for the P1 dead-end repair. This is evidence
/// tooling, not a normal test: without its --dart-define values it skips, so an
/// ordinary `flutter test` run stays green. It renders the real widgets against a
/// synthetic host boundary and plays no audio.
///
/// Run with:
///   flutter test --no-pub test/p1_deadend_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=apps/client_flutter/evidence/p1-deadends \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=FLUTTER_ROOT/bin/cache/artifacts/material_fonts/materialicons-regular.otf
///
/// before = optional callback null (text-only dead end, baseline behavior);
/// after  = callback injected (the new "go configure" action). Same 390x844/DPR1
/// light theme and same synthetic budget-outage / unbound-image fixture.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _captureFontFamily = 'CaptureCJK';
const _boundary = Key('p1-capture-boundary');

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _captureTheme() {
  final theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
  );
}

Future<void> _capture(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  // Flutter's real rasterization and PNG encoding happen outside the test's
  // fake-async zone; without runAsync this evidence tool can wait forever.
  final data = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.0);
    return image.toByteData(format: ui.ImageByteFormat.png);
  });
  final dir = Directory(_directory);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  File('${dir.path}/$_mode-$name.png')
      .writeAsBytesSync(data!.buffer.asUint8List());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty || _cjk.isEmpty || _icons.isEmpty) {
    test('p1 dead-end evidence capture (opt-in)', () {}, skip: true);
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('proactive budget dead-end', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final host = _ProactiveHost();
    addTearDown(host.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: _captureTheme(),
        home: Scaffold(
          body: RepaintBoundary(
            key: _boundary,
            child: SingleChildScrollView(
              child: OwnerModelProactiveCard(
                api: OwnerModelProactiveApi(host),
                profileId: 'profile-a',
                aiLabel: '主动示例 A',
                isCurrent: () => true,
                canContactHost: () => true,
                onOpenModelAccess: _mode == 'after' ? () {} : null,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('owner-model-proactive-read')));
    await tester.pumpAndSettle();
    await _capture(tester, 'proactive-budget');
    await tester.drag(
      find.byKey(const Key('owner-model-proactive-card')),
      const Offset(0, -5000),
    );
    await tester.pumpAndSettle();
    await _capture(tester, 'proactive-cta');
  });
}

class _ProactiveHost extends HostConnection {
  _ProactiveHost() : super(Uri.parse('http://proactive.invalid'), 'synthetic');
  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path == '/api/v1/accounts/me/owner-model-proactive') {
      return {'revision': 0, 'blocked': false};
    }
    return {
      'revision': 0,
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
      'budgetReady': false,
      if (_mode == 'after') 'budgetBlockReason': 'b3NotConfigured',
      'lastSentAt': null,
    };
  }
}
