// R3/G5 「重新开启询问续办」 AFTER capture (this branch).
//
// The BEFORE image is captured by `official_agent_resume_baseline_capture_test.dart`
// in an independent worktree checked out at the baseline revision
// `origin/main@ab06e9d8`; this file never produces a "before" image.
//
// Same fixture, same 390x844 light viewport/theme and same runtime state
// (interrupted Agent with a resumable original session), same action (tap the
// 「本机 Agent」 switch) and the same moment: right after that tap. Here the tap
// opens the explicit 「续办上次 Agent 任务？」 prompt and no enable request is
// sent; on the baseline the same tap enables directly and no prompt exists.
//
// Run only for evidence:
//   flutter test test/official_agent_resume_evidence_test.dart --update-goldens --dart-define=G5_CAPTURE=true
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_entry_test.dart' show EntryModel;
import 'official_web_screen_test.dart'
    show FakeOfficialRuntime, ManualScheduler, fakeRuntimeStatus, pumpFrames;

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

class _EvidenceAdvisor {
  OfficialResumeOffer? offer = const OfficialResumeOffer(
    accountId: 'owner-1',
    generation: 7,
    reference: OfficialResumeReference(
      sessionId: 'sess-9',
      slotId: 'slot-1',
      revision: 2,
      authorizationValid: true,
      generation: 7,
    ),
  );

  OfficialResumeAdvisor get advisor => OfficialResumeAdvisor(
    offer: () => offer,
    present: () => true,
    accept: () {
      offer = null;
      return true;
    },
    decline: () async {
      offer = null;
    },
  );
}

class _EvidenceRig {
  _EvidenceRig() : model = EntryModel() {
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
    advisor = _EvidenceAdvisor();
    entry = OfficialAgentController(
      model: model,
      runtime: runtime,
      scheduler: scheduler,
      resumeAdvisor: advisor.advisor,
    );
  }

  final EntryModel model;
  late final FakeOfficialRuntime runtime;
  late final ManualScheduler scheduler;
  late final _EvidenceAdvisor advisor;
  late final OfficialAgentController entry;

  void dispose() {
    scheduler.cancelAll();
    entry.dispose();
  }
}

Future<_EvidenceRig> _pump(WidgetTester tester) async {
  await _loadFont();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final rig = _EvidenceRig();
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
  return rig;
}

void main() {
  const capture = bool.fromEnvironment('G5_CAPTURE');

  testWidgets('after: the same switch tap opens the resume prompt and sends no enable request', (
    tester,
  ) async {
    final rig = await _pump(tester);
    expect(find.byKey(OfficialAgentKeys.sectionSwitch), findsOneWidget);
    expect(find.byKey(OfficialAgentKeys.resumeDialog), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
      'Agent 已中断',
    );
    expect(rig.runtime.setEnabledCalls, isEmpty);

    // Same action as the baseline capture: tap the 「本机 Agent」 switch.
    await tester.tap(find.byKey(OfficialAgentKeys.sectionSwitch));
    await tester.pumpAndSettle();

    expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
    expect(find.text('续办上次 Agent 任务？'), findsOneWidget);
    expect(find.byKey(OfficialAgentKeys.resumeConfirm), findsOneWidget);
    expect(find.byKey(OfficialAgentKeys.resumeDecline), findsOneWidget);
    expect(find.byKey(OfficialAgentKeys.resumeCancel), findsOneWidget);
    // No enable request is sent while the prompt is open.
    expect(rig.runtime.setEnabledCalls, isEmpty);
    expect(tester.takeException(), isNull);

    await expectLater(
      find.byKey(const Key('g5-resume-evidence')),
      matchesGoldenFile(
        '../evidence/r3/g5/after/official-agent-resume-after-390x844-light.png',
      ),
    );
  }, skip: !capture);
}
