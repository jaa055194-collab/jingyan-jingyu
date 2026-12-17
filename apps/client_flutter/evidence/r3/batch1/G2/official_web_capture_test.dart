// Opt-in real Flutter capture of the R3/G2 official web shell (After).
//
// Rasterizes the real widgets with the supplied Windows CJK + MaterialIcons
// fonts (same harness as evidence/agent/agent_ui_capture_test.dart). The
// official DSH page itself is NOT rendered here: the WebView is represented by
// an injected fake surface that says so on screen ("官方 DSH 界面（注入占位）" /
// "测试替身：不代表真实官方页面"). Without the capture defines this test is
// skipped and stays out of the normal suite.
//
// Example (repeat per CAPTURE_MODE; see README.md):
// flutter test --no-pub evidence/r3/batch1/G2/official_web_capture_test.dart \
//   --dart-define=CAPTURE_MODE=overlay-ready \
//   --dart-define=CAPTURE_DIR=evidence/r3/batch1/G2 \
//   --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
//   --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/official_web_entry_test.dart' show EntryModel, EntryRig;
import '../../../../test/official_web_screen_test.dart'
    show
        FakeOfficialWebSurface,
        FakeSurfaceHost,
        ScreenRig,
        fakeRuntimeStatus,
        officialExpectation,
        pumpFrames,
        pumpUntilPhase;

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
  // Real rasterization and PNG encoding happen outside the fake-async zone.
  final data = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.0);
    return image.toByteData(format: ui.ImageByteFormat.png);
  });
  final file = File('$_directory/$relative');
  if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
  file.writeAsBytesSync(data!.buffer.asUint8List());
}

EntryModel _evidenceModel() => EntryModel(account: 'owner-1')
  ..aiAccounts = const <ShellOwnedAi>[
    ShellOwnedAi(accountId: 'ai-account-a', displayName: '小鲸', disabled: false),
    ShellOwnedAi(accountId: 'ai-account-b', displayName: '小汐', disabled: false),
  ]
  ..directStates.addAll(<String, ShellOwnAiDirectState>{
    'ai-account-a': const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.ready,
      profileId: 'profile-a',
      revision: 1,
      enabled: true,
      conversationId: 'conv-a',
    ),
    'ai-account-b': const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.ready,
      profileId: 'profile-b',
      revision: 1,
      enabled: true,
      conversationId: 'conv-b',
    ),
  });

/// Settings page + overlay layer stacked exactly like the shell root stack.
Widget _settingsHost(EntryRig rig) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _captureTheme(),
    themeAnimationDuration: Duration.zero,
    home: Builder(
      builder: (BuildContext context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: Scaffold(
          body: ListenableBuilder(
            listenable: rig.entry,
            builder: (BuildContext context, Widget? _) {
              final Widget? overlay = rig.entry.buildOverlay(context);
              return Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  SettingsScreen(
                    model: rig.model,
                    onBack: () {},
                    officialAgent: rig.entry,
                  ),
                  if (overlay != null) Positioned.fill(child: overlay),
                ],
              );
            },
          ),
        ),
      ),
    ),
  ),
);

/// The full-screen shell over the fake (placeholder) page surface.
Widget _overlayHost(
  OfficialWebController controller,
  List<FakeOfficialWebSurface> surfaces, {
  void Function(FakeOfficialWebSurface surface)? configure,
  VoidCallback? onCloseAgent,
}) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _captureTheme(),
    themeAnimationDuration: Duration.zero,
    home: Builder(
      builder: (BuildContext context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: OfficialWebScreen(
          controller: controller,
          onCloseAgent: onCloseAgent,
          surfaceBuilder:
              (
                BuildContext context,
                ValueChanged<OfficialWebSurface> onSurfaceCreated,
              ) => FakeSurfaceHost(
                onSurfaceCreated: onSurfaceCreated,
                onCreated: surfaces.add,
                configure: configure,
              ),
        ),
      ),
    ),
  ),
);

Future<void> _captureSettings(
  WidgetTester tester, {
  required bool returned,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  final EntryRig rig = EntryRig(model: _evidenceModel());
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await rig.entry.initialize();
  await tester.pumpWidget(_settingsHost(rig));
  await pumpFrames(tester, count: 4);
  if (returned) {
    // Enable → auto-open → ready page → 返回鲸言 → running entry with task
    // counts and 「进入官方界面」 / 「关闭 Agent」.
    await rig.entry.setEnabled(true);
    await pumpFrames(tester, count: 4);
    await pumpUntilPhase(tester, rig.entry.controller, OfficialWebPhase.ready);
    await pumpFrames(tester, count: 10);
    rig.surface.draft = '草稿保留在页面内';
    await rig.entry.controller.returnToJingyan();
    await pumpFrames(tester, count: 6);
    rig.runtime.emit(
      fakeRuntimeStatus(
        phase: 'running',
        account: 'owner-1',
        generation: 4,
        runningTasks: 2,
        pendingApprovals: 1,
        queuedTasks: 3,
      ),
    );
    await pumpFrames(tester, count: 4);
    await _capture(tester, 'after/settings-returned-390x844-light.png');
    return;
  }
  await _capture(tester, 'after/settings-390x844-light.png');
}

Future<void> _captureOverlayReady(
  WidgetTester tester,
  Size size,
  String relative,
) async {
  tester.view.physicalSize = size;
  final ScreenRig rig = ScreenRig();
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await tester.pumpWidget(_overlayHost(rig.controller, rig.surfaces));
  final Future<void> opened = rig.controller.open(
    officialExpectation(runtimeGeneration: 7),
  );
  await tester.pump();
  await opened;
  await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
  await pumpFrames(tester, count: 10);
  expect(find.byKey(OfficialWebKeys.mask), findsNothing);
  expect(find.byKey(OfficialWebKeys.aiName), findsOneWidget);
  await _capture(tester, relative);
}

Future<void> _captureOverlayMask(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  final ScreenRig rig = ScreenRig();
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await tester.pumpWidget(
    _overlayHost(
      rig.controller,
      rig.surfaces,
      configure: (FakeOfficialWebSurface surface) {
        surface.autoFinishLoads = false;
        surface.answerProbes = false;
      },
    ),
  );
  final Future<void> opened = rig.controller.open(
    officialExpectation(runtimeGeneration: 7),
  );
  await tester.pump();
  await opened;
  await pumpFrames(tester, count: 4);
  rig.surface.finishLoad();
  await pumpFrames(tester, count: 6);
  expect(rig.controller.state.phase, OfficialWebPhase.locating);
  expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);
  expect(find.byKey(OfficialWebKeys.maskStage), findsOneWidget);
  await _capture(tester, 'after/overlay-mask-390x844-light.png');
}

Future<void> _captureOverlayRetry(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  final ScreenRig rig = ScreenRig();
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await tester.pumpWidget(
    _overlayHost(
      rig.controller,
      rig.surfaces,
      configure: (FakeOfficialWebSurface surface) {
        surface.openSessionSupported = false;
        surface.goBridgeSupported = false;
      },
    ),
  );
  final Future<void> opened = rig.controller.open(
    officialExpectation(
      sessionId: 'session-g2-evidence',
      runtimeGeneration: 7,
    ),
  );
  await tester.pump();
  await opened;
  await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.retry);
  await pumpFrames(tester, count: 8);
  expect(find.byKey(OfficialWebKeys.retryPage), findsOneWidget);
  await _capture(tester, 'after/overlay-retry-390x844-light.png');
}

Future<void> _captureOverlayFailed(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  final ScreenRig rig = ScreenRig(phase: 'off', generation: 7);
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await tester.pumpWidget(
    _overlayHost(rig.controller, rig.surfaces, onCloseAgent: () {}),
  );
  await rig.controller.open(officialExpectation(runtimeGeneration: 7));
  await pumpFrames(tester, count: 8);
  expect(rig.controller.state.phase, OfficialWebPhase.loadFailed);
  expect(find.byKey(OfficialWebKeys.failedPage), findsOneWidget);
  await _capture(tester, 'after/overlay-failed-390x844-light.png');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty || _cjk.isEmpty || _icons.isEmpty) {
    test('official web UI evidence capture (opt-in)', () {}, skip: true);
    return;
  }
  setUpAll(_loadFonts);

  testWidgets('capture official web UI ($_mode)', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    switch (_mode) {
      case 'settings-after':
        await _captureSettings(tester, returned: false);
      case 'settings-returned':
        await _captureSettings(tester, returned: true);
      case 'overlay-ready':
        await _captureOverlayReady(
          tester,
          const Size(390, 844),
          'after/overlay-ready-390x844-light.png',
        );
      case 'overlay-landscape':
        await _captureOverlayReady(
          tester,
          const Size(844, 390),
          'after/overlay-ready-844x390-light.png',
        );
      case 'overlay-mask':
        await _captureOverlayMask(tester);
      case 'overlay-retry':
        await _captureOverlayRetry(tester);
      case 'overlay-failed':
        await _captureOverlayFailed(tester);
      default:
        fail('unknown CAPTURE_MODE: $_mode');
    }
  });
}
