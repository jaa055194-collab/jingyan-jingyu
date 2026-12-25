// R3/G7 BEFORE capture: onboarding without the standalone local-only entry.
//
// This file is copied unchanged into the pristine baseline worktree checked out
// at `main@8227f63d` and run there with the same dart-defines as the AFTER
// capture, so the Before/After pair differs only by the shipped UI. It uses
// only pre-existing APIs (no `officialLocalOnly`, no OfficialAgentHost).
//
// Run:
//   flutter test --no-pub test/official_local_agent_baseline_capture_test.dart \
//     --dart-define=CAPTURE_MODE=before \
//     --dart-define=CAPTURE_DIR=REPO/apps/client_flutter/evidence/r3/batch2/G7 \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

class _BaselineModel extends TestShellModel {
  _BaselineModel() {
    connectedAccountId = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  if (_directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  setUpAll(_loadFonts);

  for (final scene in const <({Size size, Brightness brightness, String name})>[
    (size: Size(390, 844), brightness: Brightness.light, name: '390x844-light'),
    (size: Size(1280, 960), brightness: Brightness.dark, name: '1280x960-dark'),
  ]) {
    testWidgets('before: onboarding, ${scene.name}', (tester) async {
      tester.view.physicalSize = scene.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final model = _BaselineModel();
      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(scene.brightness),
            home: OnboardingScreen(model: model),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // The baseline has no standalone local-only entry at all.
      expect(
        find.byKey(const Key('onboarding-local-agent-entry')),
        findsNothing,
      );
      expect(find.text('连接宿主'), findsOneWidget);
      await _capture(tester, boundaryKey, 'before/onboarding-${scene.name}.png');

      // Scroll to the bottom of the connect form: on 390x844 the standalone
      // entry is below the fold, so the bottom-aligned pair is where the
      // Before/After difference is visible (same fixed drag on both trees).
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -1200),
      );
      await tester.pumpAndSettle();
      await _capture(
        tester,
        boundaryKey,
        'before/onboarding-bottom-${scene.name}.png',
      );
    });
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String name,
) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  late ByteData bytes;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    image.dispose();
  });
  final directory = Directory(_directory);
  directory.createSync(recursive: true);
  final file = File('${directory.path}${Platform.pathSeparator}$name');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes.buffer.asUint8List());
  expect(file.existsSync(), isTrue);
  expect(bytes.lengthInBytes, greaterThan(0));
}
