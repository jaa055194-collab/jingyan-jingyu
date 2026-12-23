// Evidence capture for R3/A3: the ordinary Settings → 通用 entry to "我的附件".
//
// Runs unchanged on BEFORE (main@92a01526: no ordinary attachment entry; the
// read-only 「附件列表」 lived only in developer tools) and AFTER (this PR:
// 「我的附件」 tile above 开机自启动). Both stages scroll to the same anchor
// (开机自启动) so the viewport shows the same section. Uses the real
// `SettingsScreen` with a plain `TestShellModel` (no runtime, no network).
//
// From `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=CAPTURE_STAGE=before|after \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/A3/capture/settings_entry_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../test/ui_test.dart' show TestShellModel;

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

void main() {
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  testWidgets('settings entry 390x844 light', (tester) async {
    expect(stage, anyOf('before', 'after'));
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final model = TestShellModel();
    addTearDown(model.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('settings-entry-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (BuildContext context, Widget? _) =>
                  SettingsScreen(model: model, onBack: () {}),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Same anchor on both revisions: the row right after the new entry.
    final anchor = find.text('开机自启动');
    await tester.scrollUntilVisible(
      anchor,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('settings-entry-evidence')),
      matchesGoldenFile('settings-entry-390x844-$stage.png'),
    );
  });
}
