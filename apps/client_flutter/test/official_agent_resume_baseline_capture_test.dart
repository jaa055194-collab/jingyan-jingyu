// R3/G5 resume-prompt BEFORE capture: baseline revision origin/main@ab06e9d8 only.
//
// This file uses baseline APIs only (no G5 advisor, no G5-only test files), so it
// compiles on the baseline commit. It reproduces the same fixture, 390x844 light
// viewport/theme and runtime state as the AFTER capture, performs the same action
// (tap the Agent switch) and captures the moment right after that tap. On the
// baseline the switch really enables the Agent and no resume prompt exists.
//
// It refuses to run outside the baseline revision, so it can never overwrite the
// committed before image from a later branch.
//
//   cd <baseline worktree>/apps/client_flutter
//   flutter test test/official_agent_resume_baseline_capture_test.dart \
//     --update-goldens --dart-define=G5_BASELINE_CAPTURE=true
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_entry_test.dart' show EntryModel;
import 'official_web_screen_test.dart'
    show FakeOfficialRuntime, ManualScheduler, fakeRuntimeStatus, pumpFrames;

const String _baselineShortSha = 'ab06e9d8';

Future<bool> _onBaselineRevision() async {
  try {
    final result = await Process.run('git', <String>[
      'rev-parse',
      '--short',
      'HEAD',
    ], workingDirectory: Directory.current.path);
    return result.stdout.toString().trim().startsWith(_baselineShortSha);
  } catch (_) {
    return false;
  }
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final bytes = font.readAsBytesSync();
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
        ))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

class _BaselineRig {
  _BaselineRig() : model = EntryModel() {
    runtime = FakeOfficialRuntime();
    runtime.emit(
      fakeRuntimeStatus(
        phase: 'interrupted',
        account: 'owner-1',
        generation: 7,
        error: const OfficialRuntimeError(
          code: 'interrupted',
          message: '上次运行已停止；重新开启会使用新的运行代次',
        ),
      ),
    );
    scheduler = ManualScheduler();
    // Baseline constructor only: no resume advisor exists at this revision.
    entry = OfficialAgentController(
      model: model,
      runtime: runtime,
      scheduler: scheduler,
    );
  }

  final EntryModel model;
  late final FakeOfficialRuntime runtime;
  late final ManualScheduler scheduler;
  late final OfficialAgentController entry;

  void dispose() {
    scheduler.cancelAll();
    entry.dispose();
  }
}

Future<void> main() async {
  const capture = bool.fromEnvironment('G5_BASELINE_CAPTURE');
  final runBaseline = capture && await _onBaselineRevision();

  testWidgets(
    'before (baseline ab06e9d8): tapping the switch enables directly, no resume prompt',
    (WidgetTester tester) async {
      await _loadFont();
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final rig = _BaselineRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      await tester.pumpWidget(
        RepaintBoundary(
          key: const Key('g5-resume-evidence'),
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _evidenceTheme(),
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
        ),
      );
      await pumpFrames(tester, count: 4);
      expect(
        tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
        'Agent 已中断',
      );
      expect(rig.runtime.setEnabledCalls, isEmpty);

      // Same action as the after capture: tap the Agent switch.
      await tester.tap(find.byKey(OfficialAgentKeys.sectionSwitch));
      await tester.pumpAndSettle();

      // Baseline behaviour: the enable request is really sent and no resume
      // prompt exists at this revision.
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
      expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
      expect(find.text('续办上次 Agent 任务？'), findsNothing);
      expect(find.text('续办上次任务'), findsNothing);
      expect(find.text('开始新任务'), findsNothing);
      expect(tester.takeException(), isNull);

      await expectLater(
        find.byKey(const Key('g5-resume-evidence')),
        matchesGoldenFile(
          '../evidence/r3/g5/before/official-agent-resume-before-390x844-light.png',
        ),
      );
    },
    skip: !runBaseline,
  );
}