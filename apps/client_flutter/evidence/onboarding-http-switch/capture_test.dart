import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

/// Headless Before/After capture for the login-page HTTP switch.
///
/// Run from apps/client_flutter:
///   flutter test --no-pub evidence/onboarding-http-switch/capture_test.dart \
///     --dart-define=CAPTURE_PATH=`absolute PNG path` \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=`flutter SDK`/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf
void main() {
  testWidgets('login page HTTP switch captures', (tester) async {
    const output = String.fromEnvironment('CAPTURE_PATH');
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const cjkFont = String.fromEnvironment(
      'CAPTURE_CJK_FONT',
      defaultValue: 'C:/Windows/Fonts/simhei.ttf',
    );
    const iconFont = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    expect(iconFont, isNotEmpty);

    for (final (family, path) in [
      ('Roboto', cjkFont),
      ('Ahem', cjkFont),
      ('MaterialIcons', iconFont),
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

    final model = TestShellModel()..onboarded = false;
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(home: OnboardingScreen(model: model)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('host-address')),
      'http://203.0.113.10:8787',
    );
    if (mode == 'after') {
      final switchFinder = find.byKey(const Key('http-scheme-switch'));
      await tester.ensureVisible(switchFinder);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(find.text('使用 HTTP（明文）'), findsOneWidget);
    }
    await tester.pumpAndSettle();

    final painter =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = await tester.runAsync(() async {
      final pixels = await painter.toImage();
      try {
        expect((pixels.width, pixels.height), (390, 844));
        return await pixels.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        pixels.dispose();
      }
    });
    expect(png, isNotNull);
    await tester.runAsync(
      () => File(output).writeAsBytes(png!.buffer.asUint8List()),
    );
    debugDefaultTargetPlatformOverride = null;
  });
}
