import 'dart:io';

import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

/// Before/After evidence for the settings logout entry (P0-2).
///
/// The same driver runs on the baseline revision (Before: the settings page has
/// no way to sign out) and on the fixed revision (After: the account card is
/// followed by a logout entry with a confirmation dialog). The overlay is kept
/// inside the capture boundary by wrapping MaterialApp itself.
class _LogoutModel extends TestShellModel {
  _LogoutModel() {
    connectedAccountId = 'account-a';
  }
}

void main() {
  testWidgets('settings logout entry before/after', (tester) async {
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

    final model = _LogoutModel();
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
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

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('settings-logout-$stage-$name.png'),
      );
    }

    // The logout group sits directly below the account card; bring the area
    // into view with a fixed drag so both revisions frame the same region.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -120));
    await tester.pumpAndSettle();
    await capture('entry');

    if (stage != 'after') return;

    // After only: open the confirmation dialog and capture it.
    await tester.tap(find.byKey(const Key('settings-logout')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-logout-confirm')), findsOneWidget);
    await capture('dialog');
  });
}
