import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'capture_support.dart';

/// Before/After evidence for the Settings entry only.
///
/// This file must also compile on the baseline revision, so it deliberately
/// does not import ModelHubScreen. The After assertion proves navigation via
/// the public tab key; the richer page captures live in the page driver.
void main() {
  testWidgets('model-hub settings entry before/after', (tester) async {
    expect(captureStage, anyOf('before', 'after'));
    await loadCaptureFonts();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final shell = CaptureShell();
    addTearDown(shell.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          debugShowCheckedModeBanner: false,
          home: DeveloperSettingsScreen(model: shell),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final afterEntry = find.byKey(const Key('open-model-hub'));
    final baselineEntry = find.byKey(const Key('open-ai-config-write'));
    final target = captureStage == 'after' ? afterEntry : baselineEntry;
    await tester.scrollUntilVisible(
      target,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    if (captureStage == 'before') {
      expect(afterEntry, findsNothing);
    } else {
      expect(afterEntry, findsOneWidget);
    }
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('model-hub-entry-$captureStage.png'),
    );

    if (captureStage == 'after') {
      await tester.tap(afterEntry);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('model-hub-tab-overview')), findsOneWidget);
    }
  });
}
