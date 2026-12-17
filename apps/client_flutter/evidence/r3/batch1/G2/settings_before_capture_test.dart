// Opt-in real Flutter capture of the BASELINE settings page (R3/G2 Before).
//
// The Before image must be produced with the baseline `settings_screen.dart`
// restored from git (see README.md); this test never passes the new
// `officialAgent` member, so it compiles against the baseline file too.
// Without the capture defines it is skipped and stays out of normal suites.
//
// Example:
// flutter test --no-pub evidence/r3/batch1/G2/settings_before_capture_test.dart \
//   --dart-define=CAPTURE_MODE=settings-before \
//   --dart-define=CAPTURE_DIR=evidence/r3/batch1/G2 \
//   --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
//   --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/ui_test.dart' show TestShellModel;

const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _captureFontFamily = 'CaptureCJK';
const _boundary = Key('official-web-evidence-boundary');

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
  final dialog = theme.dialogTheme;
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
    dialogTheme: dialog.copyWith(
      titleTextStyle: dialog.titleTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
      contentTextStyle: dialog.contentTextStyle?.copyWith(
        fontFamily: _captureFontFamily,
      ),
    ),
  );
}

Future<void> _capture(WidgetTester tester, String relative) async {
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  final data = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.0);
    return image.toByteData(format: ui.ImageByteFormat.png);
  });
  final file = File('$_directory/$relative');
  if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
  file.writeAsBytesSync(data!.buffer.asUint8List());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode != 'settings-before' ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty) {
    test('settings before capture (opt-in)', () {}, skip: true);
    return;
  }
  setUpAll(_loadFonts);

  testWidgets('capture baseline settings', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // Same shell model/account as the After capture so only the page differs.
    final model = TestShellModel()..connectedAccountId = 'owner-1';
    await tester.pumpWidget(
      RepaintBoundary(
        key: _boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _captureTheme(),
          home: Scaffold(body: SettingsScreen(model: model, onBack: () {})),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // The baseline predates the R3/G2 「本机 Agent」 section.
    expect(find.text('本机 Agent'), findsNothing);
    await _capture(tester, 'before/settings-390x844-light.png');
  });
}
