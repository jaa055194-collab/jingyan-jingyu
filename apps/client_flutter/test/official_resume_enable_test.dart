// R3/G5 「重新开启询问续办」 — settings switch / retry must go through an
// explicit resume confirmation or cancel before any enable request.
//
// Real OfficialAgentController + settings page + fake runtime: the resume
// advisor stands in for the runtime's gate and records the explicit second
// confirmation; only the switch/retry taps and the dialog actions can trigger
// enable, never the mere presence of an offer.
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_entry_test.dart'
    show EntryModel, entrySettingsAppFor, tapSetting, usePhoneViewport;
import 'official_web_screen_test.dart'
    show
        FakeOfficialRuntime,
        FakeSurfaceHost,
        ManualScheduler,
        fakeRuntimeStatus,
        pumpFrames;

class _FakeAdvisor {
  _FakeAdvisor({this.resumable = true, bool offered = true})
    : offered = offered {
    if (offered) {
      offer = OfficialResumeOffer(
        accountId: 'owner-1',
        generation: 7,
        reference: OfficialResumeReference(
          sessionId: resumable ? 'sess-9' : null,
          slotId: resumable ? 'slot-1' : null,
          revision: 2,
          authorizationValid: resumable,
          generation: 7,
        ),
      );
    }
  }

  final bool resumable;
  final bool offered;
  OfficialResumeOffer? offer;
  int presentCalls = 0;
  int acceptCalls = 0;
  int declineCalls = 0;
  bool acceptSucceeds = true;

  OfficialResumeAdvisor get advisor => OfficialResumeAdvisor(
    offer: () => offer,
    present: () {
      presentCalls++;
      return offer != null;
    },
    accept: () {
      acceptCalls++;
      if (!acceptSucceeds) return false;
      offer = null;
      return true;
    },
    decline: () async {
      declineCalls++;
      offer = null;
    },
  );
}

class _ResumeRig {
  _ResumeRig({
    _FakeAdvisor? advisor,
    OfficialRuntimeStatus? status,
    bool withAi = false,
  }) : model = _model(withAi: withAi),
       advisor = advisor ?? _FakeAdvisor() {
    runtime = FakeOfficialRuntime();
    runtime.emit(
      status ??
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
    entry = OfficialAgentController(
      model: model,
      runtime: runtime,
      scheduler: scheduler,
      resumeAdvisor: this.advisor.advisor,
      surfaceBuilder: (
        BuildContext context,
        ValueChanged<OfficialWebSurface> onCreated,
      ) => FakeSurfaceHost(onSurfaceCreated: onCreated, onCreated: (_) {}),
    );
  }

  final EntryModel model;
  final _FakeAdvisor advisor;
  late final FakeOfficialRuntime runtime;
  late final ManualScheduler scheduler;
  late final OfficialAgentController entry;

  static EntryModel _model({required bool withAi}) {
    final EntryModel model = EntryModel();
    if (withAi) {
      model.aiAccounts = const <ShellOwnedAi>[
        ShellOwnedAi(
          accountId: 'ai-account-a',
          displayName: '小鲸',
          disabled: false,
        ),
      ];
      model.directStates['ai-account-a'] = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-a',
        revision: 1,
        enabled: true,
        conversationId: 'conv-a',
      );
    }
    return model;
  }

  void dispose() {
    scheduler.cancelAll();
    entry.dispose();
  }
}

Future<_ResumeRig> _pump(WidgetTester tester, _ResumeRig rig) async {
  usePhoneViewport(tester);
  addTearDown(() async {
    rig.dispose();
    await rig.runtime.close();
  });
  await rig.entry.initialize();
  await tester.pumpWidget(entrySettingsAppFor(rig.model, rig.entry));
  await pumpFrames(tester, count: 3);
  return rig;
}

void main() {
  testWidgets(
    'without a real resume offer the switch enables directly (pre-G5 behaviour)',
    (tester) async {
      final rig = await _pump(
        tester,
        _ResumeRig(advisor: _FakeAdvisor(offered: false)),
      );

      await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
      await pumpFrames(tester, count: 6);

      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsNothing);
      expect(rig.advisor.presentCalls, 0);
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
      expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
    },
  );

  testWidgets(
    'an existing offer alone neither opens the dialog nor sends an enable request',
    (tester) async {
      final rig = await _pump(tester, _ResumeRig(withAi: true));

      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsNothing);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(rig.entry.resumeOffer, isNotNull);
    },
  );

  testWidgets(
    'cancelling the resume prompt sends no enable request and no confirmation',
    (tester) async {
      final rig = await _pump(tester, _ResumeRig());

      await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
      await tester.pumpAndSettle();

      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
      expect(find.byKey(OfficialAgentKeys.resumeConfirm), findsOneWidget);
      expect(find.byKey(OfficialAgentKeys.resumeDecline), findsOneWidget);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(rig.advisor.presentCalls, 1);
      expect(rig.advisor.acceptCalls, 0);

      await tapSetting(tester, OfficialAgentKeys.resumeCancel);
      await tester.pumpAndSettle();

      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsNothing);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(rig.advisor.acceptCalls, 0);
      expect(rig.advisor.declineCalls, 0);
      expect(rig.entry.enabled, isFalse);
    },
  );

  testWidgets(
    '「续办上次任务」 is the explicit second confirmation and only then enables',
    (tester) async {
      final rig = await _pump(tester, _ResumeRig(withAi: true));

      await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
      await tester.pumpAndSettle();
      expect(rig.runtime.setEnabledCalls, isEmpty);

      await tapSetting(tester, OfficialAgentKeys.resumeConfirm);
      await tester.pumpAndSettle();

      expect(rig.advisor.presentCalls, 1);
      expect(rig.advisor.acceptCalls, 1);
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsNothing);
    },
  );

  testWidgets('「开始新任务」 declines the resume and enables a fresh generation', (
    tester,
  ) async {
    final rig = await _pump(tester, _ResumeRig(withAi: true));

    await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
    await tester.pumpAndSettle();
    await tapSetting(tester, OfficialAgentKeys.resumeDecline);
    await pumpFrames(tester, count: 6);

    expect(rig.advisor.acceptCalls, 0);
    expect(rig.advisor.declineCalls, 1);
    expect(rig.runtime.setEnabledCalls, hasLength(1));
    expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
  });

  testWidgets('a non-resumable offer only offers 开始新任务, never a fake resume', (
    tester,
  ) async {
    final rig = await _pump(
      tester,
      _ResumeRig(advisor: _FakeAdvisor(resumable: false), withAi: true),
    );

    await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
    await tester.pumpAndSettle();

    expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
    expect(find.byKey(OfficialAgentKeys.resumeConfirm), findsNothing);
    expect(find.byKey(OfficialAgentKeys.resumeDecline), findsOneWidget);
    expect(find.textContaining('无法续办'), findsOneWidget);

    await tapSetting(tester, OfficialAgentKeys.resumeDecline);
    await pumpFrames(tester, count: 6);

    expect(rig.advisor.acceptCalls, 0);
    expect(rig.advisor.declineCalls, 1);
    expect(rig.runtime.setEnabledCalls, hasLength(1));
    expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
  });

  testWidgets(
    'a refused second confirmation never enables and shows an honest error',
    (tester) async {
      final advisor = _FakeAdvisor()..acceptSucceeds = false;
      final rig = await _pump(
        tester,
        _ResumeRig(advisor: advisor, withAi: true),
      );

      await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
      await tester.pumpAndSettle();
      await tapSetting(tester, OfficialAgentKeys.resumeConfirm);
      await pumpFrames(tester, count: 4);

      expect(advisor.acceptCalls, 1);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(find.byKey(OfficialAgentKeys.error), findsOneWidget);
      expect(find.textContaining('未能确认续办'), findsOneWidget);
    },
  );

  for (final phase in ['failed', 'interrupted']) {
    testWidgets('retry of a desired $phase run honours resume and cancel', (
      tester,
    ) async {
      final rig = await _pump(
        tester,
        _ResumeRig(
          withAi: true,
          status: fakeRuntimeStatus(
            phase: phase,
            desiredEnabled: true,
            account: 'owner-1',
            generation: 7,
          ),
        ),
      );

      // A status refresh without a user-facing confirmation cannot resume work.
      await rig.entry.retry();
      await pumpFrames(tester, count: 3);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(rig.advisor.presentCalls, 0);

      await tapSetting(tester, OfficialAgentKeys.retry);
      await tester.pumpAndSettle();
      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
      expect(rig.advisor.presentCalls, 1);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      await tapSetting(tester, OfficialAgentKeys.resumeCancel);
      await tester.pumpAndSettle();
      expect(rig.advisor.acceptCalls, 0);
      expect(rig.advisor.declineCalls, 0);
      expect(rig.runtime.setEnabledCalls, isEmpty);

      await tapSetting(tester, OfficialAgentKeys.retry);
      await tester.pumpAndSettle();
      expect(rig.advisor.presentCalls, 2);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      await tapSetting(tester, OfficialAgentKeys.resumeConfirm);
      await tester.pumpAndSettle();
      expect(rig.advisor.acceptCalls, 1);
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
      expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
      expect(rig.entry.runtimeStatus!.activeGeneration, 8);
    });
  }

  testWidgets('chat launch still needs confirmation and does not open home', (
    tester,
  ) async {
    final rig = await _pump(tester, _ResumeRig(withAi: true));
    final context = tester.element(find.byKey(OfficialAgentKeys.sectionSwitch));
    final request = rig.entry.requestEnable(context, openWhenReady: false);
    await tester.pumpAndSettle();
    expect(rig.runtime.setEnabledCalls, isEmpty);
    expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
    await tapSetting(tester, OfficialAgentKeys.resumeConfirm);
    await tester.pumpAndSettle();
    await request;
    expect(rig.advisor.acceptCalls, 1);
    expect(rig.runtime.setEnabledCalls, hasLength(1));
    expect(rig.entry.running, isTrue);
    expect(rig.entry.overlayPresent, isFalse);
    expect(rig.runtime.openTargets, isEmpty);
  });

  testWidgets('a retry prompt cannot enable a newly selected account', (
    tester,
  ) async {
    final rig = await _pump(
      tester,
      _ResumeRig(
        withAi: true,
        status: fakeRuntimeStatus(
          phase: 'failed',
          desiredEnabled: true,
          account: 'owner-1',
          generation: 7,
        ),
      ),
    );
    await tapSetting(tester, OfficialAgentKeys.retry);
    await tester.pumpAndSettle();
    expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
    rig.model.switchAccount('owner-2');
    await tester.pumpAndSettle();
    await tapSetting(tester, OfficialAgentKeys.resumeDecline);
    await tester.pumpAndSettle();
    expect(rig.advisor.declineCalls, 0);
    expect(rig.advisor.acceptCalls, 0);
    expect(rig.runtime.setEnabledCalls, isEmpty);
  });

  testWidgets(
    'the retry row asks the resume prompt before restarting an interrupted Agent',
    (tester) async {
      final rig = await _pump(
        tester,
        _ResumeRig(
          withAi: true,
          status: fakeRuntimeStatus(
            phase: 'interrupted',
            desiredEnabled: false,
            account: 'owner-1',
            generation: 7,
            error: const OfficialRuntimeError(
              code: 'interrupted',
              message: '上次运行已停止；重新开启会使用新的运行代次',
            ),
          ),
        ),
      );

      expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);
      await tapSetting(tester, OfficialAgentKeys.retry);
      await tester.pumpAndSettle();

      expect(find.byKey(OfficialAgentKeys.resumeDialog), findsOneWidget);
      expect(rig.runtime.setEnabledCalls, isEmpty);
      expect(rig.advisor.acceptCalls, 0);

      await tapSetting(tester, OfficialAgentKeys.resumeConfirm);
      await tester.pumpAndSettle();

      expect(rig.advisor.acceptCalls, 1);
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
    },
  );
}
