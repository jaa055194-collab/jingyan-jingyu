// R3/U1 official web shell accessibility tests: 200% text in the top bar plus
// the mask stage live region.
//
// The acceptance proven here is WCAG 1.4.4 (Resize Text) at 200%. With the
// user's text scaler at 2.0 the top bar must
//   (a) actually reach 2.0x — no clamp below 2.0 — for 返回鲸言, the bound AI
//       name and the real Agent running state, and
//   (b) keep those three controls fully inside the bar, with >=48dp targets
//       that still hit-test, at narrow phone widths (360dp / 390dp).
// The mask stage text must additionally sit in a Semantics live region so a
// screen reader announces opening -> loading -> locating.
//
// These tests reuse the fakes from official_web_screen_test.dart so the real
// controller readiness path is exercised; no platform channel or network.
import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_screen_test.dart'
    show
        FakeOfficialWebSurface,
        FakeSurfaceHost,
        ScreenRig,
        officialExpectation,
        pumpFrames,
        pumpUntilPhase;

/// Builds the shell at [size] with the user's text scaler at [textScale] and
/// drives it to the ready phase (top bar visible, mask gone).
Future<ScreenRig> pumpScaledShell(
  WidgetTester tester,
  Size size,
  double textScale,
) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final ScreenRig rig = ScreenRig();
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });

  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('u1-official-capture'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        themeAnimationDuration: Duration.zero,
        home: Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: TextScaler.linear(textScale),
            ),
            child: OfficialWebScreen(
              controller: rig.controller,
              surfaceBuilder:
                  (
                    BuildContext context,
                    ValueChanged<OfficialWebSurface> onCreated,
                  ) => FakeSurfaceHost(
                    onSurfaceCreated: onCreated,
                    onCreated: rig.surfaces.add,
                  ),
            ),
          ),
        ),
      ),
    ),
  );
  final Future<void> opened = rig.controller.open(
    officialExpectation(runtimeGeneration: 7),
  );
  await tester.pump();
  await opened;
  await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
  await pumpFrames(tester, count: 8);
  return rig;
}

/// The effective text scale the bar's content actually lays out with. This is
/// the user's scaler after anything the shell wrapped it in, so a
/// `MediaQuery.withClampedTextScaling(maxScaleFactor: 1.2)` shows up here as
/// 1.2 — i.e. the bar cannot reach 200%.
double _effectiveScale(WidgetTester tester, Finder finder) {
  final BuildContext context = tester.element(finder);
  return MediaQuery.textScalerOf(context).scale(100) / 100;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('official web screen top bar at 200% text', () {
    testWidgets('390x844: the bar reaches 200% instead of clamping below it', (
      WidgetTester tester,
    ) async {
      await pumpScaledShell(tester, const Size(390, 844), 2.0);

      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.returnToJingyan)),
        greaterThanOrEqualTo(2.0),
        reason:
            '返回鲸言 must honour the user\'s 200% text; a clamp below 2.0 '
            'fails WCAG 1.4.4 acceptance',
      );
      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.aiName)),
        greaterThanOrEqualTo(2.0),
        reason: 'the bound AI name must honour the user\'s 200% text',
      );
      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.agentStatus)),
        greaterThanOrEqualTo(2.0),
        reason:
            'the real Agent running state must honour the user\'s 200% text',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('360x780: the bar reaches 200% instead of clamping below it', (
      WidgetTester tester,
    ) async {
      await pumpScaledShell(tester, const Size(360, 780), 2.0);

      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.returnToJingyan)),
        greaterThanOrEqualTo(2.0),
        reason: '返回鲸言 must honour the user\'s 200% text on a 360dp phone',
      );
      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.aiName)),
        greaterThanOrEqualTo(2.0),
        reason: 'the bound AI name must honour the user\'s 200% text on a 360dp phone',
      );
      expect(
        _effectiveScale(tester, find.byKey(OfficialWebKeys.agentStatus)),
        greaterThanOrEqualTo(2.0),
        reason: 'the Agent state must honour the user\'s 200% text on a 360dp phone',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('390x844: 200% text is not clipped and stays actionable', (
      WidgetTester tester,
    ) async {
      await pumpScaledShell(tester, const Size(390, 844), 2.0);
      expectBarReadableAndActionable(tester);
    });

    testWidgets('360x780: 200% text is not clipped and stays actionable', (
      WidgetTester tester,
    ) async {
      await pumpScaledShell(tester, const Size(360, 780), 2.0);
      expectBarReadableAndActionable(tester);
    });

    testWidgets('normal text keeps the original left/right bar alignment', (
      WidgetTester tester,
    ) async {
      await pumpScaledShell(tester, const Size(390, 844), 1.0);
      final bar = find.ancestor(
        of: find.byKey(OfficialWebKeys.returnToJingyan),
        matching: find.byType(SafeArea),
      );
      final barRect = tester.getRect(bar);
      final returnRect = tester.getRect(
        find.byKey(OfficialWebKeys.returnToJingyan),
      );
      final statusRect = tester.getRect(
        find.byKey(OfficialWebKeys.agentStatus),
      );
      expect(returnRect.left - barRect.left, lessThan(8));
      expect((barRect.right - 12 - statusRect.right).abs(), lessThan(2));
    });

    testWidgets(
      'U1 capture: official shell top bar at 200% text',
      skip:
          !const bool.fromEnvironment('U1_CAPTURE') ||
          !const {
            'before',
            'after',
          }.contains(const String.fromEnvironment('CAPTURE_STAGE')),
      (WidgetTester tester) async {
        const stage = String.fromEnvironment('CAPTURE_STAGE');
        const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
        const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
        expect(cjk, isNotEmpty);
        expect(icons, isNotEmpty);
        for (final (family, path) in [
          ('Roboto', cjk),
          ('Ahem', cjk),
          ('FlutterTest', cjk),
          ('MaterialIcons', icons),
        ]) {
          final bytes = File(path).readAsBytesSync();
          await (FontLoader(
            family,
          )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
        }
        await pumpScaledShell(tester, const Size(390, 844), 2.0);
        final scale = _effectiveScale(
          tester,
          find.byKey(OfficialWebKeys.returnToJingyan),
        );
        expect(
          scale,
          stage == 'before' ? lessThan(2.0) : greaterThanOrEqualTo(2.0),
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(const Key('u1-official-capture')),
          matchesGoldenFile(
            '../evidence/r3/batch2/U1/capture/$stage-official-shell-topbar-390x844-2x.png',
          ),
        );
      },
    );
  });

  group('official web screen mask stage live region', () {
    /// Manual surface attach: the test decides when the page appears, so each
    /// mask stage (opening / loading / locating) can be observed.
    Future<
      ({
        ScreenRig rig,
        ValueChanged<OfficialWebSurface> attach,
        FakeOfficialWebSurface surface,
      })
    >
    pumpMaskedShell(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final ScreenRig rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      ValueChanged<OfficialWebSurface>? attach;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          themeAnimationDuration: Duration.zero,
          home: Builder(
            builder: (BuildContext context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: OfficialWebScreen(
                controller: rig.controller,
                surfaceBuilder:
                    (
                      BuildContext context,
                      ValueChanged<OfficialWebSurface> onCreated,
                    ) {
                      attach = onCreated;
                      return ColoredBox(
                        key: const ValueKey<String>('manual-surface'),
                        color: JyPalette.of(context).canvas,
                      );
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      unawaited(rig.controller.open(officialExpectation(runtimeGeneration: 7)));
      await tester.pump();

      final FakeOfficialWebSurface surface = FakeOfficialWebSurface()
        ..autoFinishLoads = false
        ..answerProbes = false;
      return (rig: rig, attach: attach!, surface: surface);
    }

    /// The stage text node must be a live region container so each stage change
    /// is announced by a screen reader without moving focus.
    void expectMaskStageIsLiveRegion(WidgetTester tester) {
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);
      final Finder liveRegion = find.ancestor(
        of: find.byKey(OfficialWebKeys.maskStage),
        matching: find.byWidgetPredicate(
          (Widget widget) =>
              widget is Semantics &&
              widget.container == true &&
              (widget.properties.liveRegion ?? false),
        ),
      );
      expect(
        liveRegion,
        findsOneWidget,
        reason:
            'the mask stage text needs Semantics(container: true, '
            'liveRegion: true) so stage changes are announced',
      );
    }

    testWidgets('opening stage text is announced through a live region', (
      WidgetTester tester,
    ) async {
      final SemanticsHandle handle = tester.ensureSemantics();
      final MaskedShell shell = await pumpMaskedShell(tester);

      expect(shell.rig.controller.state.phase, OfficialWebPhase.opening);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在打开官方界面',
      );
      expectMaskStageIsLiveRegion(tester);
      expect(tester.takeException(), isNull);
      handle.dispose();
    });

    testWidgets('loading stage text is announced through a live region', (
      WidgetTester tester,
    ) async {
      final SemanticsHandle handle = tester.ensureSemantics();
      final MaskedShell shell = await pumpMaskedShell(tester);
      shell.rig.surfaces.add(shell.surface);
      shell.attach(shell.surface);
      await pumpFrames(tester, count: 4);

      expect(shell.rig.controller.state.phase, OfficialWebPhase.loading);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在加载官方界面',
      );
      expectMaskStageIsLiveRegion(tester);
      expect(tester.takeException(), isNull);
      handle.dispose();
    });

    testWidgets('locating stage text is announced through a live region', (
      WidgetTester tester,
    ) async {
      final SemanticsHandle handle = tester.ensureSemantics();
      final MaskedShell shell = await pumpMaskedShell(tester);
      shell.rig.surfaces.add(shell.surface);
      shell.attach(shell.surface);
      shell.surface.finishLoad();
      await pumpFrames(tester, count: 4);

      expect(shell.rig.controller.state.phase, OfficialWebPhase.locating);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在定位会话并校验就绪',
      );
      expectMaskStageIsLiveRegion(tester);
      expect(tester.takeException(), isNull);
      handle.dispose();
    });
  });
}

/// The masked-shell result of [pumpMaskedShell].
typedef MaskedShell = ({
  ScreenRig rig,
  ValueChanged<OfficialWebSurface> attach,
  FakeOfficialWebSurface surface,
});

/// Proves the bar renders genuinely doubled text (not a silently capped size)
/// and keeps every control inside it, tappable at 200%.
void expectBarReadableAndActionable(WidgetTester tester) {
  final Finder bar = find.ancestor(
    of: find.byKey(OfficialWebKeys.returnToJingyan),
    matching: find.byType(SafeArea),
  );
  expect(bar, findsOneWidget);
  final Rect barRect = tester.getRect(bar);
  final Size screenSize = tester.getSize(find.byKey(OfficialWebKeys.screen));

  for (final MapEntry<String, Finder> entry in <String, Finder>{
    '返回鲸言': find.byKey(OfficialWebKeys.returnToJingyan),
    'AI name': find.byKey(OfficialWebKeys.aiName),
    'Agent state': find.byKey(OfficialWebKeys.agentStatus),
  }.entries) {
    expect(entry.value, findsOneWidget, reason: '${entry.key} missing');
    final Rect rect = tester.getRect(entry.value);
    expect(
      rect.top,
      greaterThanOrEqualTo(barRect.top - 0.01),
      reason: '${entry.key} is clipped above the top bar',
    );
    expect(
      rect.bottom,
      lessThanOrEqualTo(barRect.bottom + 0.01),
      reason: '${entry.key} is clipped below the top bar',
    );
    expect(
      rect.left,
      greaterThanOrEqualTo(-0.01),
      reason: '${entry.key} is pushed off the left edge',
    );
    expect(
      rect.right,
      lessThanOrEqualTo(screenSize.width + 0.01),
      reason: '${entry.key} is pushed off the right edge',
    );
    expect(
      entry.value.hitTestable(),
      findsOneWidget,
      reason: '${entry.key} must stay tappable at 200% text',
    );
  }

  final Size returnSize = tester.getSize(
    find.byKey(OfficialWebKeys.returnToJingyan),
  );
  expect(
    returnSize.height,
    greaterThanOrEqualTo(48),
    reason: 'the return control must keep a 48dp touch target at 200% text',
  );
  expect(returnSize.width, greaterThanOrEqualTo(48));
  expect(
    tester
        .widget<ButtonStyleButton>(find.byKey(OfficialWebKeys.returnToJingyan))
        .onPressed,
    isNotNull,
    reason: '返回鲸言 must stay enabled at 200% text',
  );
  expect(find.text('返回鲸言'), findsOneWidget);
  expect(find.text('Agent 运行中'), findsOneWidget);
  expect(tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data, '小鲸');
  expect(tester.takeException(), isNull);
}
