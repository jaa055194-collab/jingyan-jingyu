import 'dart:io';

import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/ui_test.dart' show TestShellModel;

/// R3/N1 Before/After evidence: settings → 通知 gains the 「Agent 通知」 switch.
///
/// Same driver, viewport (390x844, DPR 1), light Material theme, synthetic
/// SettingsScreen model (account-a, no real data), CJK/icon fonts and scroll
/// anchor (「隐藏通知正文」 aligned at 28% of the viewport) on both revisions.
/// BEFORE runs on main@feb3c61 snapshot; AFTER runs on the N1 PR branch.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub --update-goldens \
///     evidence/r3/batch2/N1/settings_notifications_capture_test.dart \
///     --dart-define=CAPTURE_STAGE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
class _CaptureModel extends TestShellModel {
  _CaptureModel() {
    connectedAccountId = 'account-a';
  }
}

void main() {
  testWidgets('settings Agent notification switch before/after', (
    tester,
  ) async {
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
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _CaptureModel();
    addTearDown(model.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: SafeArea(
              child: ListenableBuilder(
                listenable: model,
                builder: (context, child) =>
                    SettingsScreen(model: model, onBack: () {}),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final tile = find.byKey(const Key('settings-agent-notifications'));
    final hideBody = find.text('隐藏通知正文');
    await tester.scrollUntilVisible(hideBody, 160);
    await tester.pumpAndSettle();
    if (stage == 'after') {
      expect(tile, findsOneWidget);
      expect(find.text('Agent 通知'), findsOneWidget);
    } else {
      expect(tile, findsNothing);
      expect(find.text('Agent 通知'), findsNothing);
    }
    // Anchor the shared row at 28% of the viewport so both revisions frame the
    // same 通知 group; the After frame additionally shows the new switch.
    await Scrollable.ensureVisible(
      tester.element(hideBody),
      alignment: 0.28,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('settings-notifications-$stage.png'),
    );
  });
}
