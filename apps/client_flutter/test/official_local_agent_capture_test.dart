// R3/G7 AFTER capture: onboarding with the standalone local-only entry, and the
// standalone local-only Agent page with its missing-model configuration entry.
//
// The BEFORE pair is produced by `official_local_agent_baseline_capture_test.dart`
// in a pristine worktree at `main@8227f63d`. Viewports, themes, model state
// (signed out, no host config) and the capture helper are identical.
//
// Run:
//   flutter test --no-pub test/official_local_agent_capture_test.dart \
//     --dart-define=CAPTURE_MODE=after \
//     --dart-define=CAPTURE_DIR=REPO/apps/client_flutter/evidence/r3/batch2/G7 \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/official_agent/official_agent_host.dart';
import 'package:client_flutter/features/official_agent/official_local_agent_screen.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_runtime_mode.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_screen_test.dart' show FakeOfficialRuntime, fakeRuntimeStatus;
import 'ui_test.dart' show TestShellModel;

const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const String _localOwner = 'local_testdevice';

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

class _AfterModel extends TestShellModel {
  _AfterModel() {
    connectedAccountId = null;
  }

  @override
  OfficialRuntimeMode get officialRuntimeMode => OfficialRuntimeMode.localOnly;

  @override
  bool get officialLocalOnly => true;

  @override
  String? get officialOwnerAccountId => _localOwner;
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
    testWidgets('after: onboarding and standalone page, ${scene.name}', (
      tester,
    ) async {
      tester.view.physicalSize = scene.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final model = _AfterModel();
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
        );
      // A real local material service over an in-memory archive: the After page
      // shows the first-run local profile creation card (no profile yet).
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final service = OfficialLocalAgentService(
        model: model,
        persistence: persistence,
      );
      final controller = OfficialAgentController(
        model: model,
        runtime: runtime,
        bindingProvider: service.resolve,
        bindingListenable: service,
      );
      final host = OfficialAgentHost.injected(
        model,
        controller,
        localAgentService: service,
        modelPersistence: persistence,
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(scene.brightness),
            home: OnboardingScreen(
              model: model,
              localAgentHostBuilder: (_) => host,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('onboarding-local-agent-entry')),
        findsOneWidget,
      );
      await _capture(tester, boundaryKey, 'after/onboarding-${scene.name}.png');

      // Same fixed drag as the Before capture: bottom of the connect form,
      // where the new entry becomes visible on 390x844.
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -1200),
      );
      await tester.pumpAndSettle();
      await _capture(
        tester,
        boundaryKey,
        'after/onboarding-bottom-${scene.name}.png',
      );

      // The entry sits below the connect form on both viewports; scroll it
      // into view before tapping (the onboarding captures above are fixed).
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-local-agent-entry')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('onboarding-local-agent-entry')));
      await tester.pumpAndSettle();

      expect(find.byKey(OfficialLocalAgentScreen.pageKey), findsOneWidget);
      // First run without a local profile: the explicit create action is shown.
      expect(
        find.byKey(OfficialLocalAgentScreen.createProfileKey),
        findsOneWidget,
      );
      // The empty model store produces the typed configuration entry, not a crash.
      expect(find.byKey(OfficialLocalAgentScreen.modelHintKey), findsOneWidget);
      expect(find.byKey(OfficialLocalAgentScreen.modelConfigKey), findsOneWidget);
      await _capture(
        tester,
        boundaryKey,
        'after/local-agent-screen-${scene.name}.png',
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
