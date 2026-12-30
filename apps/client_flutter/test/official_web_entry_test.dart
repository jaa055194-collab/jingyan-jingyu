// R3/G2 「本机 Agent」 entry, overlay host and shell-wiring tests.
//
// Fake runtime + fake page surface + manual scheduler only: no platform
// channel or network. The overlay host rendered here mirrors the shell's root
// Stack (the real WhaleChatApp wiring is covered by the shell test at the end).
import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_agent_binding_channel.dart';
import 'package:client_flutter/features/official_agent/official_agent_material_sync.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_runtime_client.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_screen_test.dart'
    show
        FakeOfficialRuntime,
        FakeOfficialWebSurface,
        FakeSurfaceHost,
        ManualScheduler,
        fakeRuntimeStatus,
        pumpFrames,
        pumpUntilPhase;
import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

// ---------------------------------------------------------------------------
// Model + fixtures
// ---------------------------------------------------------------------------

/// UI-only shell model with controllable account, own AIs and selection.
class EntryModel extends TestShellModel {
  EntryModel({String? account = 'owner-1'}) {
    connectedAccountId = account;
  }

  List<ShellOwnedAi> aiAccounts = const <ShellOwnedAi>[];
  final Map<String, ShellOwnAiDirectState> directStates =
      <String, ShellOwnAiDirectState>{};
  String? stickyConversation;
  String? stickyAiAccount;

  @override
  bool reduceMotion = true;

  @override
  List<ShellOwnedAi> get ownAiAccounts => aiAccounts;

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      directStates[aiAccountId] ?? const ShellOwnAiDirectState();

  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == stickyConversation ? stickyAiAccount : null;

  void selectConversationForTest(String? id) {
    selectedConversationId = id;
    notifyListeners();
  }

  void switchAccount(String? account) {
    connectedAccountId = account;
    notifyListeners();
  }

  void setDirectState(String aiAccount, ShellOwnAiDirectState state) {
    directStates[aiAccount] = state;
    notifyListeners();
  }
}

const ShellOwnedAi _aiA = ShellOwnedAi(
  accountId: 'ai-account-a',
  displayName: '小鲸',
  disabled: false,
);
const ShellOwnedAi _aiB = ShellOwnedAi(
  accountId: 'ai-account-b',
  displayName: '小汐',
  disabled: false,
);

Map<String, ShellOwnAiDirectState> _directStates() =>
    <String, ShellOwnAiDirectState>{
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
    };

EntryModel _modelWithAis() => EntryModel()
  ..aiAccounts = const <ShellOwnedAi>[_aiA, _aiB]
  ..directStates.addAll(_directStates());

// ---------------------------------------------------------------------------
// Rig + harness
// ---------------------------------------------------------------------------

class EntryRig {
  EntryRig({
    EntryModel? model,
    FakeOfficialRuntime? runtime,
    String account = 'owner-1',
    this.sessionId,
    this.bindingProvider,
    this.bindingPublisher,
    this.bindingRevoker,
    this.sessionTargetResolver,
    bool seedInitialStatus = true,
  }) : model = model ?? _modelWithAis(),
       runtime = runtime ?? FakeOfficialRuntime() {
    if (seedInitialStatus) {
      this.runtime.emit(
        fakeRuntimeStatus(phase: 'off', account: account, generation: 3),
      );
    }
    scheduler = ManualScheduler();
    entry = OfficialAgentController(
      model: this.model,
      runtime: this.runtime,
      scheduler: scheduler,
      sessionId: sessionId,
      bindingProvider: bindingProvider,
      bindingPublisher: bindingPublisher,
      bindingRevoker: bindingRevoker,
      sessionTargetResolver: sessionTargetResolver,
      surfaceBuilder:
          (BuildContext context, ValueChanged<OfficialWebSurface> onCreated) =>
              FakeSurfaceHost(
                onSurfaceCreated: onCreated,
                onCreated: surfaces.add,
              ),
    );
  }

  final EntryModel model;
  final FakeOfficialRuntime runtime;
  late final ManualScheduler scheduler;
  final String? sessionId;
  final OfficialAgentBindingProvider? bindingProvider;
  final OfficialAgentBindingPublisher? bindingPublisher;
  final OfficialAgentBindingRevoker? bindingRevoker;
  final OfficialSessionTargetResolver? sessionTargetResolver;
  late final OfficialAgentController entry;
  final List<FakeOfficialWebSurface> surfaces = <FakeOfficialWebSurface>[];

  FakeOfficialWebSurface get surface => surfaces.last;

  void dispose() {
    scheduler.cancelAll();
    entry.dispose();
  }
}

/// Settings page with the overlay layer stacked exactly like the shell does.
Widget entrySettingsApp(EntryRig rig) =>
    entrySettingsAppFor(rig.model, rig.entry);

/// Same stack for a controller assembled outside [EntryRig] (G3a integration).
Widget entrySettingsAppFor(
  EntryModel model,
  OfficialAgentController entry, {
  PluginController? plugins,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(Brightness.light),
  darkTheme: buildAppTheme(Brightness.dark),
  home: Builder(
    builder: (BuildContext context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: Scaffold(
        body: ListenableBuilder(
          listenable: entry,
          builder: (BuildContext context, Widget? _) {
            final Widget? overlay = entry.buildOverlay(context);
            return Stack(
              fit: StackFit.expand,
              children: <Widget>[
                SettingsScreen(
                  model: model,
                  onBack: () {},
                  plugins: plugins,
                  officialAgent: entry,
                ),
                if (overlay != null) Positioned.fill(child: overlay),
              ],
            );
          },
        ),
      ),
    ),
  ),
);

Future<void> waitOverlayReady(WidgetTester tester, EntryRig rig) async {
  await pumpUntilPhase(tester, rig.entry.controller, OfficialWebPhase.ready);
  await pumpFrames(tester, count: 8);
}

Future<void> toggleOn(WidgetTester tester, EntryRig rig) async {
  await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
  await pumpFrames(tester, count: 4);
}

/// Taps a 「本机 Agent」 control. The section sits near the top of the
/// settings page, so at the phone viewport every control is on screen.
Future<void> tapSetting(WidgetTester tester, Key key) async {
  await tester.tap(find.byKey(key));
}

void usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('official Agent entry', () {
    testWidgets(
      'toggle on auto-opens the enabled generation; return, repeated running events and re-enter keep the page',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        // Section + honest default state.
        expect(find.byKey(OfficialAgentKeys.section), findsOneWidget);
        expect(
          find.text('本机 Agent'),
          findsWidgets,
          reason: 'section header + switch title',
        );
        expect(find.text('官方 DSH 界面'), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.sectionSwitch), findsOneWidget);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '未开启',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);
        expect(find.byKey(OfficialAgentKeys.close), findsNothing);
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);
        // This official entry does not rely on the removed legacy plugin switch.
        expect(find.text('Agent 能力'), findsNothing);

        // 1) Enable: the runtime walks starting → running for generation 4 and
        //    the entry opens the overlay for exactly that intent.
        await toggleOn(tester, rig);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
        expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
        await waitOverlayReady(tester, rig);

        expect(rig.entry.running, isTrue);
        expect(rig.entry.enabled, isTrue);
        expect(rig.entry.runtimeStatus!.phase, OfficialRuntimePhase.running);
        expect(rig.entry.runtimeStatus!.activeGeneration, 4);
        expect(rig.runtime.openTargets, <String?>[null]);

        // Binding placeholders (G3a not yet available): signed-in account, the
        // selected/first enabled own AI, auth generation 0, the enabled
        // runtime generation, home target (null session) and boundary 0.
        final OfficialUiExpectation exp = rig.entry.pageExpectation!;
        expect(exp.accountId, 'owner-1');
        expect(exp.aiId, 'profile-a');
        expect(exp.aiName, '小鲸');
        expect(exp.authGeneration, 0);
        expect(exp.runtimeGeneration, 4);
        expect(exp.sessionId, isNull);
        expect(exp.expectedBoundary, 0);

        // Overlay visible, AI name from the binding, top bar for the running
        // Agent, one surface loaded once.
        expect(rig.entry.overlayPresent, isTrue);
        expect(rig.entry.overlayVisible, isTrue);
        expect(find.byKey(OfficialWebKeys.screen), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        expect(
          find.descendant(
            of: find.byKey(OfficialWebKeys.screen),
            matching: find.text('Agent 运行中'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
        expect(rig.surfaces, hasLength(1));
        expect(rig.surface.loads, hasLength(1));
        rig.surface.draft = '草稿保留测试';

        // 2) Return to 鲸言: page kept offstage, settings visible again.
        await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        await pumpFrames(tester, count: 6);
        expect(rig.entry.pageReturned, isTrue);
        expect(
          rig.entry.overlayPresent,
          isTrue,
          reason: 'the WebView is kept mounted for the draft',
        );
        expect(rig.entry.overlayVisible, isFalse);
        expect(
          tester
              .widget<Offstage>(find.byKey(OfficialAgentKeys.overlay))
              .offstage,
          isTrue,
        );
        expect(rig.surface.pauses, 1);
        expect(rig.surface.disposes, 0);
        expect(rig.surface.loads, hasLength(1));
        expect(rig.surface.draft, '草稿保留测试');
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          'Agent 运行中',
        );
        expect(find.text('进入官方界面'), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.open), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.close), findsOneWidget);
        expect(find.text('关闭 Agent'), findsOneWidget);

        // Running status with task counts, then a duplicate running event: the
        // entry must stay on the 鲸言 page and never re-open by itself.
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
        await pumpFrames(tester, count: 3);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.taskSummary)).data,
          '运行中 2 · 待审批 1 · 排队 3',
        );
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 4,
          ),
        );
        await pumpFrames(tester, count: 6);
        expect(rig.entry.pageReturned, isTrue);
        expect(rig.entry.overlayVisible, isFalse);
        expect(
          tester
              .widget<Offstage>(find.byKey(OfficialAgentKeys.overlay))
              .offstage,
          isTrue,
        );
        expect(
          rig.runtime.openTargets,
          hasLength(1),
          reason: 'only the user-initiated enable auto-opened',
        );
        expect(rig.surface.loads, hasLength(1));

        // 3) Manual 「进入官方界面」: re-enters the kept page (resume + verify),
        //    no reload, no dispose, draft intact.
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.surface.resumes, 1);
        expect(
          rig.surface.loads,
          hasLength(1),
          reason: 'no reload on re-entry',
        );
        expect(rig.surface.disposes, 0);
        expect(rig.surface.draft, '草稿保留测试');
        expect(
          rig.surfaces,
          hasLength(1),
          reason: 'same WebView, same surface',
        );
        expect(
          rig.runtime.openTargets,
          hasLength(2),
          reason: 're-entry asks the runtime for the route once',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a stop that has not settled never auto-opens, even when a running event follows',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        // G1's pitfall: a disable/racing enable can return `enabled: true`
        // while the phase is still `stopping`.
        rig.runtime.enableLandsInStopping = true;
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.stopping, isTrue);
        expect(rig.entry.overlayPresent, isFalse);
        expect(
          rig.runtime.openTargets,
          isEmpty,
          reason: 'stopping is never auto-opened',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '正在停止…',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);

        // The abandoned enable intent must not be claimed by a later running
        // event for the same generation.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 4,
          ),
        );
        await pumpFrames(tester, count: 6);
        expect(rig.entry.running, isTrue);
        expect(rig.entry.overlayPresent, isFalse);
        expect(
          rig.runtime.openTargets,
          isEmpty,
          reason: 'no auto-open without the proven enable intent',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          'Agent 运行中',
        );
        expect(
          find.byKey(OfficialAgentKeys.open),
          findsOneWidget,
          reason: 'the user can still open manually from the entry',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'auto-open requires the current account and the generation produced by the enable',
      (tester) async {
        usePhoneViewport(tester);

        // Wrong account in the running status.
        final wrongAccount = EntryRig();
        addTearDown(() async {
          wrongAccount.dispose();
          await wrongAccount.runtime.close();
        });
        wrongAccount.runtime.customSetEnabled =
            (
              FakeOfficialRuntime runtime,
              bool desired,
              String account,
              OfficialCloseMode closeMode,
            ) async {
              final int generation = (runtime.lastStatus?.generation ?? 0) + 1;
              runtime.emit(
                fakeRuntimeStatus(
                  phase: 'running',
                  account: 'someone-else',
                  generation: generation,
                ),
              );
              return ServiceReceipt(generation: generation, enabled: true);
            };
        await wrongAccount.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(wrongAccount));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, wrongAccount);
        await pumpFrames(tester, count: 8);
        expect(wrongAccount.entry.running, isFalse);
        expect(wrongAccount.entry.overlayPresent, isFalse);
        expect(wrongAccount.runtime.openTargets, isEmpty);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '当前账号未开启本机 Agent',
        );
        // A later running event for our account still must not open: the intent
        // was consumed by the mismatch.
        wrongAccount.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 4,
          ),
        );
        await pumpFrames(tester, count: 6);
        expect(wrongAccount.runtime.openTargets, isEmpty);
        expect(wrongAccount.entry.overlayPresent, isFalse);
        await tester.pumpWidget(const SizedBox.shrink());

        // Wrong active generation in the running status.
        final wrongGeneration = EntryRig();
        addTearDown(() async {
          wrongGeneration.dispose();
          await wrongGeneration.runtime.close();
        });
        wrongGeneration.runtime.customSetEnabled =
            (
              FakeOfficialRuntime runtime,
              bool desired,
              String account,
              OfficialCloseMode closeMode,
            ) async {
              final int generation = (runtime.lastStatus?.generation ?? 0) + 1;
              runtime.emit(
                fakeRuntimeStatus(
                  phase: 'running',
                  account: 'owner-1',
                  generation: generation + 9,
                  activeGeneration: generation + 9,
                ),
              );
              return ServiceReceipt(generation: generation, enabled: true);
            };
        await wrongGeneration.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(wrongGeneration));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, wrongGeneration);
        await pumpFrames(tester, count: 8);
        expect(wrongGeneration.entry.running, isTrue);
        expect(wrongGeneration.entry.overlayPresent, isFalse);
        expect(
          wrongGeneration.runtime.openTargets,
          isEmpty,
          reason: 'a different activeGeneration is not this enable intent',
        );
        expect(tester.takeException(), isNull);
      },
    );

    for (final scenario in ['returned', 'rebuilding', 'already unmounted']) {
      testWidgets(
        'closing preserves only the mounted view during cleanup ($scenario)',
        (tester) async {
          usePhoneViewport(tester);
          final rig = EntryRig();
          final gate = Completer<void>();
          addTearDown(() async {
            if (!gate.isCompleted) gate.complete();
            rig.dispose();
            await rig.runtime.close();
          });
          await rig.entry.initialize();
          await tester.pumpWidget(entrySettingsApp(rig));
          await pumpFrames(tester, count: 3);
          await toggleOn(tester, rig);
          await waitOverlayReady(tester, rig);
          final host = find.byType(FakeSurfaceHost, skipOffstage: false);
          final original = tester.element(host);
          final surface = rig.surfaces.single;
          final clears = surface.clearStorages;
          surface.clearGate = gate;

          if (scenario == 'returned') {
            await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
            await pumpFrames(tester, count: 3);
            expect(rig.entry.pageReturned, isTrue);
          } else if (scenario == 'rebuilding') {
            // The controller has detached the surface and advanced its epoch,
            // but the old AndroidView is still waiting for its clear reply.
            rig.runtime.emit(
              fakeRuntimeStatus(phase: 'running', generation: 5),
            );
            await pumpFrames(tester, count: 3);
            expect(rig.entry.controller.surface, isNull);
            expect(original.mounted, isTrue);
          } else {
            rig.entry.controller.clearSurfaceForIdentityChange();
            await pumpFrames(tester, count: 3);
            expect(original.mounted, isFalse);
          }

          final closing = rig.entry.close();
          await pumpFrames(tester, count: 4);
          expect(rig.entry.controller.state.phase, OfficialWebPhase.closing);
          expect(rig.entry.overlayVisible, isFalse);
          expect(find.byType(FakeSurfaceHost), findsNothing);
          expect(rig.surfaces, hasLength(1));
          if (scenario == 'already unmounted') {
            expect(host, findsNothing);
          } else {
            expect(host, findsOneWidget);
            expect(tester.element(host), same(original));
          }
          expect(surface.clearStorages, clears + 1);
          expect(surface.disposes, 0);
          expect(rig.runtime.setEnabledCalls, hasLength(1));

          gate.complete();
          await closing;
          await pumpFrames(tester, count: 3);
          expect(rig.entry.controller.state.phase, OfficialWebPhase.closed);
          expect(host, findsNothing);
          expect(rig.surfaces, hasLength(1));
          expect(surface.disposes, 1);
          expect(rig.runtime.setEnabledCalls.last.desired, isFalse);
        },
      );
    }

    testWidgets(
      'closing with unfinished tasks shows counts; cancel keeps it; both stop modes are sent',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        // Enable → auto-open → ready → return to 鲸言.
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.running, isTrue);
        expect(rig.surface.loads, hasLength(1));
        await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        await pumpFrames(tester, count: 6);
        expect(rig.entry.pageReturned, isTrue);

        // Unfinished work reported by the runtime.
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
        await pumpFrames(tester, count: 3);
        expect(find.text('运行中 2 · 待审批 1 · 排队 3'), findsOneWidget);

        // Close: the confirmation shows the counts and both stop modes.
        await tapSetting(tester, OfficialAgentKeys.close);
        await pumpFrames(tester, count: 4);
        expect(find.byKey(OfficialAgentKeys.closeDialog), findsOneWidget);
        expect(find.text('关闭本机 Agent？'), findsOneWidget);
        expect(
          find.textContaining('当前有 6 项未完成任务：运行中 2、待审批 1、排队 3'),
          findsOneWidget,
        );
        expect(find.byKey(OfficialAgentKeys.closeCancel), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.closeCancelTasks), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.closeConfirm), findsOneWidget);
        expect(find.text('取消任务并停止'), findsOneWidget);
        expect(find.text('保存进度并停止'), findsOneWidget);

        // Cancel: nothing changes, still running, still kept.
        await tapSetting(tester, OfficialAgentKeys.closeCancel);
        await tester.pumpAndSettle();
        expect(find.byKey(OfficialAgentKeys.closeDialog), findsNothing);
        expect(rig.entry.running, isTrue);
        expect(rig.entry.overlayPresent, isTrue);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.surface.disposes, 0);

        // 「取消任务并停止」 sends cancelTasks, removes the overlay and disposes
        // the page; the entry returns to its default off state.
        await tapSetting(tester, OfficialAgentKeys.close);
        await pumpFrames(tester, count: 4);
        await tapSetting(tester, OfficialAgentKeys.closeCancelTasks);
        await tester.pumpAndSettle();
        expect(rig.runtime.setEnabledCalls, hasLength(2));
        expect(rig.runtime.setEnabledCalls.last.desired, isFalse);
        expect(rig.runtime.setEnabledCalls.last.account, 'owner-1');
        expect(
          rig.runtime.setEnabledCalls.last.closeMode,
          OfficialCloseMode.cancelTasks,
        );
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.entry.running, isFalse);
        expect(rig.surface.disposes, 1);
        expect(find.byKey(OfficialAgentKeys.overlay), findsNothing);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '未开启',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);

        // Enable again from scratch: a new generation, a new page, a new surface.
        await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.running, isTrue);
        expect(rig.entry.runtimeStatus!.activeGeneration, 5);
        expect(rig.surfaces, hasLength(2));
        expect(rig.surface.loads, hasLength(1));
        expect(rig.surface.disposes, 0);

        // Return, close with the default 「保存进度并停止」. With no unfinished
        // work the dialog has the short copy and a single confirm action.
        await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        await pumpFrames(tester, count: 6);
        await tapSetting(tester, OfficialAgentKeys.close);
        await pumpFrames(tester, count: 4);
        expect(find.byKey(OfficialAgentKeys.closeCancelTasks), findsNothing);
        expect(find.text('关闭后官方界面会被移除，本机 Agent 将停止运行。'), findsOneWidget);
        await tapSetting(tester, OfficialAgentKeys.closeConfirm);
        await tester.pumpAndSettle();
        expect(rig.runtime.setEnabledCalls, hasLength(4));
        expect(rig.runtime.setEnabledCalls.last.desired, isFalse);
        expect(
          rig.runtime.setEnabledCalls.last.closeMode,
          OfficialCloseMode.saveProgress,
        );
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.surface.disposes, 1);
        expect(find.byKey(OfficialAgentKeys.overlay), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a timed-out stop stays visibly 仍在停止 with counts and retries until confirmed',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        // The Agent is already running (started by an earlier session) with
        // unfinished work: the entry offers open/close without auto-opening.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 5,
            runningTasks: 1,
            pendingApprovals: 2,
            queuedTasks: 0,
          ),
        );
        await pumpFrames(tester, count: 4);
        expect(rig.entry.running, isTrue);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          'Agent 运行中',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.close), findsOneWidget);
        expect(
          rig.entry.overlayPresent,
          isFalse,
          reason: 'a running event on a fresh entry never auto-opens',
        );

        // Close; the stop request times out (G1 returns enabled: true with
        // stopTimedOut and the instance still stopping).
        rig.runtime.stopTimesOut = true;
        await tapSetting(tester, OfficialAgentKeys.close);
        await pumpFrames(tester, count: 4);
        expect(
          find.textContaining('当前有 3 项未完成任务：运行中 1、待审批 2、排队 0'),
          findsOneWidget,
        );
        await tapSetting(tester, OfficialAgentKeys.closeConfirm);
        await tester.pumpAndSettle();

        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.runtime.setEnabledCalls.single.desired, isFalse);
        expect(rig.entry.stopTimedOut, isTrue);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.enabled, isFalse);
        expect(rig.entry.canRetryStop, isTrue);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '仍在停止',
        );
        expect(find.byKey(OfficialAgentKeys.stopBanner), findsOneWidget);
        expect(find.textContaining('Agent 仍在停止，尚未确认退出'), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.retryStop), findsOneWidget);
        expect(find.text('重试停止'), findsOneWidget);
        expect(
          find.text('未开启'),
          findsNothing,
          reason: 'a timed-out stop is never reported as off',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);
        expect(find.byKey(OfficialAgentKeys.close), findsNothing);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );

        // First retry still does not confirm the exit: stays honest.
        rig.runtime.retryStopTimesOut = true;
        await tapSetting(tester, OfficialAgentKeys.retryStop);
        await pumpFrames(tester, count: 6);
        expect(rig.runtime.retryStopCalls, 1);
        expect(rig.entry.stopTimedOut, isTrue);
        expect(find.byKey(OfficialAgentKeys.stopBanner), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.retryStop), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '仍在停止',
        );

        // Second retry confirms the exit: default off state, banner gone.
        rig.runtime.retryStopTimesOut = false;
        await tapSetting(tester, OfficialAgentKeys.retryStop);
        await pumpFrames(tester, count: 6);
        expect(rig.runtime.retryStopCalls, 2);
        expect(rig.entry.stopTimedOut, isFalse);
        expect(rig.entry.running, isFalse);
        expect(find.byKey(OfficialAgentKeys.stopBanner), findsNothing);
        expect(find.byKey(OfficialAgentKeys.retryStop), findsNothing);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '未开启',
        );
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'an unavailable runtime channel is a readable error and never looks running',
      (tester) async {
        usePhoneViewport(tester);
        final FakeOfficialRuntime runtime = FakeOfficialRuntime();
        runtime.refreshError = const OfficialRuntimeException(
          'runtime_unavailable',
          '本机官方运行时通道不可用',
        );
        runtime.customSetEnabled =
            (
              FakeOfficialRuntime rt,
              bool desired,
              String account,
              OfficialCloseMode closeMode,
            ) async => throw const OfficialRuntimeException(
              'runtime_unavailable',
              '本机官方运行时通道不可用',
            );
        final rig = EntryRig(runtime: runtime, seedInitialStatus: false);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        expect(rig.entry.running, isFalse);
        expect(rig.entry.enabled, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.entry.errorMessage, '本机官方运行时通道不可用');
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '无法读取本机 Agent 状态',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          '本机官方运行时通道不可用',
        );
        expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);
        expect(find.text('Agent 运行中'), findsNothing);
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);
        expect(find.byKey(OfficialAgentKeys.close), findsNothing);

        // Turning the switch on fails readably; no overlay, no fake running.
        await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
        await pumpFrames(tester, count: 6);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.errorMessage, '本机官方运行时通道不可用');
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          '本机官方运行时通道不可用',
        );
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);

        // Retry stays read-only here (no status was ever read), so it only
        // re-reads; the unavailable channel is still reported readably.
        expect(rig.entry.canRestart, isFalse);
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 4);
        expect(
          rig.runtime.setEnabledCalls,
          hasLength(1),
          reason: 'retry must not re-issue setEnabled without a known status',
        );
        expect(rig.entry.errorMessage, '本机官方运行时通道不可用');
        expect(rig.entry.running, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a chat can start the engine without opening the default page',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        final context = tester.element(
          find.byKey(OfficialAgentKeys.sectionSwitch),
        );
        final start = rig.entry.requestEnable(context, openWhenReady: false);
        await rig.entry.requestEnable(context, openWhenReady: false);
        await start;
        await rig.entry.refresh();
        await pumpFrames(tester, count: 4);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.entry.running, isTrue);
        expect(rig.entry.busy, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.surfaces, isEmpty);
        await rig.entry.enterOfficialUi();
        await waitOverlayReady(tester, rig);
        expect(rig.runtime.openTargets, hasLength(1));
      },
    );

    testWidgets(
      'a failed start is readable and retryable, and a later enable recovers',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        rig.runtime.enableFails = true;

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.entry.running, isFalse);
        expect(rig.entry.enabled, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(
          rig.runtime.openTargets,
          isEmpty,
          reason: 'a failed start never opens the page',
        );
        expect(rig.entry.errorMessage, '本机官方运行时驱动不可用');
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          'Agent 启动失败',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          '本机官方运行时驱动不可用',
        );
        expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);
        expect(find.text('Agent 运行中'), findsNothing);
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);

        // 「重试」 really starts a new generation (the switch is off after the
        // failure) instead of only re-reading the status.
        expect(rig.entry.canRestart, isTrue);
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 8);
        expect(rig.runtime.setEnabledCalls, hasLength(2));
        expect(rig.runtime.setEnabledCalls.last.desired, isTrue);
        expect(rig.runtime.setEnabledCalls.last.account, 'owner-1');
        expect(rig.entry.running, isFalse);
        expect(rig.entry.errorMessage, '本机官方运行时驱动不可用');
        expect(rig.runtime.openTargets, isEmpty);

        // The runtime recovers: the same action runs and auto-opens.
        rig.runtime.enableFails = false;
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.runtime.setEnabledCalls, hasLength(3));
        expect(rig.entry.running, isTrue);
        expect(rig.entry.enabled, isTrue);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.errorMessage, isNull);
        expect(rig.runtime.openTargets, <String?>[null]);
        expect(find.byKey(OfficialWebKeys.screen), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'retry waits for exit confirmation and restarts an interrupted Agent',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        // A contradictory failed status still carrying an active generation
        // must never trigger a second runtime instance.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'failed',
            account: 'owner-1',
            generation: 5,
            useActiveGeneration: false,
            activeGeneration: 5,
            desiredEnabled: true,
            error: const OfficialRuntimeError(code: 'failed', message: '启动失败'),
          ),
        );
        await pumpFrames(tester, count: 4);
        expect(rig.entry.statusText, 'Agent 启动失败');
        expect(rig.entry.canRestart, isFalse);
        expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);
        expect(rig.runtime.setEnabledCalls, isEmpty);
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 4);
        expect(
          rig.runtime.setEnabledCalls,
          isEmpty,
          reason: 'the old runtime has not been confirmed stopped',
        );
        expect(rig.entry.errorMessage, '启动失败');

        // Interrupted with the switch off: 「重试」 restarts a new generation.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'interrupted',
            account: 'owner-1',
            generation: 6,
            activeGeneration: null,
            desiredEnabled: false,
            error: const OfficialRuntimeError(
              code: 'interrupted',
              message: '运行时被系统回收',
            ),
          ),
        );
        await pumpFrames(tester, count: 4);
        expect(rig.entry.statusText, 'Agent 已中断');
        expect(rig.entry.canRestart, isTrue);
        expect(rig.entry.errorMessage, '运行时被系统回收');
        expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);
        expect(rig.runtime.setEnabledCalls, isEmpty);

        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 4);
        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
        expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
        await waitOverlayReady(tester, rig);
        expect(rig.entry.running, isTrue);
        expect(rig.entry.overlayVisible, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    for (final phase in ['failed', 'interrupted']) {
      testWidgets('explicit retry restarts a desired $phase Agent once', (
        tester,
      ) async {
        usePhoneViewport(tester);
        final rig = EntryRig(seedInitialStatus: false);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        // Native reconciliation keeps the saved intent after either exit.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: phase,
            desiredEnabled: true,
            account: 'owner-1',
            generation: 7,
          ),
        );
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        expect(rig.entry.runtimeStatus!.activeGeneration, isNull);
        expect(rig.entry.enabled, isFalse);
        expect(rig.runtime.setEnabledCalls, isEmpty);
        expect(rig.runtime.openTargets, isEmpty);
        expect(find.byKey(OfficialAgentKeys.retry), findsOneWidget);

        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 4);

        expect(rig.runtime.setEnabledCalls, hasLength(1));
        expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
        expect(rig.runtime.setEnabledCalls.single.desired, isTrue);
        expect(rig.entry.runtimeStatus!.activeGeneration, 8);
        await waitOverlayReady(tester, rig);
        expect(rig.runtime.openTargets, hasLength(1));
        expect(rig.entry.errorMessage, isNull);
      });
    }

    testWidgets('explicit retry ignores foreign or still active interruptions', (
      tester,
    ) async {
      usePhoneViewport(tester);
      final rig = EntryRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      await tester.pumpWidget(entrySettingsApp(rig));
      await pumpFrames(tester, count: 3);

      for (final status in [
        fakeRuntimeStatus(
          phase: 'interrupted',
          desiredEnabled: true,
          account: 'owner-2',
          generation: 7,
        ),
        fakeRuntimeStatus(
          phase: 'interrupted',
          desiredEnabled: true,
          account: 'owner-1',
          generation: 8,
          useActiveGeneration: false,
          activeGeneration: 8,
        ),
      ]) {
        rig.runtime.emit(status);
        await pumpFrames(tester, count: 3);
        // Even a callback retained from an earlier render must recheck status.
        await rig.entry.requestRetry(
          tester.element(find.byKey(OfficialAgentKeys.sectionSwitch)),
        );
        await pumpFrames(tester, count: 3);
        expect(rig.runtime.setEnabledCalls, isEmpty);
        expect(rig.runtime.openTargets, isEmpty);
      }
    });

    testWidgets(
      'G1 error text never leaks a URL, token or credential-like run',
      (tester) async {
        usePhoneViewport(tester);
        final FakeOfficialRuntime runtime = FakeOfficialRuntime();
        runtime.enableFails = true;
        runtime.enableError = const OfficialRuntimeError(
          code: 'driver_unavailable',
          message:
              '拉取失败 https://127.0.0.1:4567/?token=abc123 授权串 '
              '0123456789abcdef0123456789abcdef 以及 '
              'QWxhZGRpbjpvcGVuIHNlc2FtZQ==',
        );
        final rig = EntryRig(runtime: runtime);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        final String? message = rig.entry.errorMessage;
        expect(message, isNotNull);
        expect(message, contains('拉取失败'));
        expect(message, isNot(contains('http')));
        expect(message, isNot(contains('token')));
        expect(message, isNot(contains('abc123')));
        expect(message, isNot(contains('0123456789abcdef0123456789abcdef')));
        expect(message, isNot(contains('QWxhZGRpbjpvcGVuIHNlc2FtZQ==')));
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          message,
        );

        // A text that is nothing but a URL falls back to fixed copy.
        runtime.enableError = const OfficialRuntimeError(
          code: 'unknown',
          message: 'http://127.0.0.1:9/?token=zzz',
        );
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.errorMessage, '本机 Agent 启动失败');
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          '本机 Agent 启动失败',
        );

        // The channel-exception path is redacted the same way.
        runtime.customSetEnabled =
            (
              FakeOfficialRuntime rt,
              bool desired,
              String account,
              OfficialCloseMode closeMode,
            ) async => throw const OfficialRuntimeException(
              'unknown_code',
              'https://example.invalid/x?token=abc Bearer abcdefghijklmnop1234567890',
            );
        await tapSetting(tester, OfficialAgentKeys.retry);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.errorMessage, '本机 Agent 启动失败');
        expect(tester.takeException(), isNull);
      },
    );

    test(
      'the G1 error redaction keeps readable copy and drops credentials',
      () {
        expect(sanitizeOfficialErrorText('本机官方运行时通道不可用'), '本机官方运行时通道不可用');
        expect(sanitizeOfficialErrorText('启动失败：'), '启动失败');
        expect(
          sanitizeOfficialErrorText('失败 https://127.0.0.1:4567/?token=abc'),
          '失败',
        );
        expect(sanitizeOfficialErrorText('token=abc'), '');
        expect(sanitizeOfficialErrorText('http://x/y'), '');
        expect(
          sanitizeOfficialErrorText('Bearer abcdefghijklmnop1234567890'),
          '',
        );
        expect(
          sanitizeOfficialErrorText('授权 0123456789abcdef0123456789abcdef 失败'),
          '授权 失败',
        );
      },
    );

    testWidgets(
      'switching account drops the old page, storage and old-account state',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        rig.surface.draft = '旧账号的草稿';

        // The signed-in account changes while the page is open.
        rig.model.switchAccount('owner-2');
        await pumpFrames(tester, count: 8);

        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.entry.overlayVisible, isFalse);
        expect(
          find.byKey(OfficialWebKeys.screen),
          findsNothing,
          reason: 'no old session ghost under the new account',
        );
        expect(rig.entry.controller.state.phase, OfficialWebPhase.closed);
        expect(rig.surface.disposes, 1);
        expect(rig.surface.clearStorages, greaterThanOrEqualTo(1));
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.enabled, isFalse);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '当前账号未开启本机 Agent',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsNothing);
        expect(find.byKey(OfficialAgentKeys.close), findsNothing);

        // The old account's runtime keeps running, but its events must not make
        // the new account appear running or re-open the old page.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 4,
          ),
        );
        await pumpFrames(tester, count: 6);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '当前账号未开启本机 Agent',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'switching the selected own AI clears the old page and the next open binds the new AI',
      (tester) async {
        usePhoneViewport(tester);
        final EntryModel model = _modelWithAis()
          ..selectedConversationId = 'conv-a';
        final rig = EntryRig(model: model);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        expect(rig.entry.pageExpectation!.aiId, 'profile-a');
        rig.surface.draft = '小鲸页面里的草稿';
        final FakeOfficialWebSurface oldSurface = rig.surface;

        // The user selects the other own AI's conversation.
        model.selectConversationForTest('conv-b');
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);
        expect(oldSurface.disposes, 1);
        expect(oldSurface.clearStorages, greaterThanOrEqualTo(1));
        expect(
          rig.entry.running,
          isTrue,
          reason: 'the runtime itself is still running for this account',
        );
        expect(find.byKey(OfficialAgentKeys.open), findsOneWidget);
        expect(find.text('打开官方界面'), findsOneWidget);

        // Opening again binds the newly selected AI on a fresh page.
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.surfaces, hasLength(2));
        expect(rig.surface.disposes, 0);
        expect(rig.entry.pageExpectation!.aiId, 'profile-b');
        expect(rig.entry.pageExpectation!.aiName, '小汐');
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小汐',
        );
        // The old draft belonged to the old page and cannot reappear.
        expect(
          find.byKey(const ValueKey<String>('fake-surface-draft')),
          findsNothing,
        );
        expect(rig.runtime.openTargets, hasLength(2));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a runtime generation change rebuilds the page on a new surface with the new launch url',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(rig.surfaces, hasLength(1));
        expect(rig.entry.runtimeStatus!.activeGeneration, 4);
        rig.surface.draft = '旧代草稿';
        final FakeOfficialWebSurface oldSurface = rig.surface;

        // The service restarts under a new generation, port and launch token.
        rig.runtime.emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 5,
            baseUrl: 'http://127.0.0.1:4999/',
            launchToken: 'launch-token-gen-five',
          ),
        );
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);

        expect(
          rig.surfaces,
          hasLength(2),
          reason: 'a new generation rebuilds the WebView',
        );
        expect(oldSurface.disposes, 1);
        expect(oldSurface.clearStorages, greaterThanOrEqualTo(1));
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.controller.state.surfaceEpoch, greaterThan(0));
        expect(rig.entry.controller.state.expectation.runtimeGeneration, 5);
        final Uri loaded = rig.surface.loads.single;
        expect(loaded.toString(), startsWith('http://127.0.0.1:4999/'));
        expect(loaded.queryParameters['token'], 'launch-token-gen-five');
        expect(
          find.byKey(const ValueKey<String>('fake-surface-draft')),
          findsNothing,
          reason: 'the old generation page is gone',
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'no bindable own AI yields a readable error instead of a fake page',
      (tester) async {
        usePhoneViewport(tester);
        final EntryModel model = EntryModel()
          ..aiAccounts = const <ShellOwnedAi>[
            ShellOwnedAi(
              accountId: 'ai-disabled',
              displayName: '停用的 AI',
              disabled: true,
            ),
          ];
        final rig = EntryRig(model: model);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.running, isTrue);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.errorMessage, contains('没有可绑定的 AI'));
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.error)).data,
          contains('没有可绑定的 AI'),
        );
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);

        // Manual open reports the same honest reason.
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 4);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.errorMessage, contains('没有可绑定的 AI'));
        expect(tester.takeException(), isNull);
      },
    );

    test('binding placeholder prefers the selected own AI, then a ready direct chat, then the first enabled AI; provider injection overrides it', () async {
      final EntryModel model = EntryModel()
        ..aiAccounts = const <ShellOwnedAi>[
          ShellOwnedAi(
            accountId: 'ai-disabled',
            displayName: '停用的',
            disabled: true,
          ),
          ShellOwnedAi(accountId: 'ai-b', displayName: '小汐', disabled: false),
          ShellOwnedAi(accountId: 'ai-a', displayName: '小鲸', disabled: false),
          ShellOwnedAi(accountId: 'ai-c', displayName: '小潮', disabled: false),
        ]
        ..directStates.addAll(<String, ShellOwnAiDirectState>{
          'ai-a': const ShellOwnAiDirectState(
            phase: ShellOwnAiDirectPhase.ready,
            profileId: 'profile-a',
            revision: 1,
            enabled: true,
            conversationId: 'conv-a',
          ),
          'ai-b': const ShellOwnAiDirectState(
            phase: ShellOwnAiDirectPhase.unknown,
            conversationId: 'conv-b',
          ),
        });
      final FakeOfficialRuntime runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 9,
          ),
        );
      final OfficialAgentController entry = OfficialAgentController(
        model: model,
        runtime: runtime,
        scheduler: ManualScheduler(),
        sessionId: 'session-X',
      );
      addTearDown(() async {
        entry.dispose();
        await runtime.close();
      });
      await entry.initialize();

      // No selection: first enabled own AI with a ready direct chat wins.
      OfficialUiExpectation exp = entry.currentExpectation!;
      expect(exp.accountId, 'owner-1');
      expect(exp.aiId, 'profile-a', reason: 'profileId ?? accountId');
      expect(exp.aiName, '小鲸');
      expect(exp.authGeneration, 0);
      expect(exp.runtimeGeneration, 9);
      expect(exp.sessionId, 'session-X');
      expect(exp.expectedBoundary, 0);
      expect(exp.expectedPresetId, 'jingyu-persona');

      // The selected conversation's sticky own AI wins.
      model
        ..selectedConversationId = 'conv-b'
        ..stickyConversation = 'conv-b'
        ..stickyAiAccount = 'ai-b';
      expect(
        entry.currentExpectation!.aiId,
        'ai-b',
        reason: 'no profileId yet → fall back to the own AI account id',
      );
      expect(entry.currentExpectation!.aiName, '小汐');

      // A selected conversation directly mapped to an own AI wins too.
      model
        ..stickyConversation = null
        ..stickyAiAccount = null
        ..selectedConversationId = 'conv-a';
      expect(entry.currentExpectation!.aiId, 'profile-a');

      // No selection: the ready direct chat is preferred over a plain one.
      model.selectedConversationId = null;
      expect(entry.currentExpectation!.aiId, 'profile-a');

      // No ready direct chat: any direct chat (in list order) wins.
      model.directStates['ai-a'] = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.unknown,
        profileId: 'profile-a',
        conversationId: 'conv-a',
      );
      expect(entry.currentExpectation!.aiId, 'ai-b');

      // No direct chats at all: the first enabled own AI.
      model.directStates.clear();
      expect(entry.currentExpectation!.aiId, 'ai-b');

      // No enabled own AI: honest absence, never a fabricated binding.
      model.aiAccounts = const <ShellOwnedAi>[
        ShellOwnedAi(
          accountId: 'ai-disabled',
          displayName: '停用的',
          disabled: true,
        ),
      ];
      expect(entry.currentExpectation, isNull);

      // G3a injection point: a provider overrides the placeholder binding.
      OfficialAgentBindingInput? seen;
      final OfficialAgentController bound = OfficialAgentController(
        model: _modelWithAis(),
        runtime: runtime,
        scheduler: ManualScheduler(),
        bindingProvider: (OfficialAgentBindingInput input) {
          seen = input;
          return OfficialUiExpectation(
            accountId: input.accountId,
            aiId: 'g3a-profile',
            aiName: '绑定名',
            authGeneration: 7,
            runtimeGeneration: input.runtimeStatus?.activeGeneration,
            sessionId: input.sessionId,
            expectedBoundary: 3,
          );
        },
      );
      addTearDown(bound.dispose);
      final OfficialUiExpectation injected = bound.currentExpectation!;
      expect(seen, isNotNull);
      expect(seen!.accountId, 'owner-1');
      expect(seen!.sessionId, isNull);
      expect(seen!.runtimeStatus!.activeGeneration, 9);
      expect(injected.aiId, 'g3a-profile');
      expect(injected.aiName, '绑定名');
      expect(injected.authGeneration, 7);
      expect(injected.runtimeGeneration, 9);
      expect(injected.expectedBoundary, 3);
    });
  });

  group('G3a runtime material publish/revoke wiring', () {
    testWidgets(
      'a rejected publish keeps the page closed with a readable error; an accepted publish opens',
      (tester) async {
        usePhoneViewport(tester);
        var accept = false;
        final published = <(OfficialUiExpectation, String?)>[];
        final rig = EntryRig(
          sessionId: 'session-X',
          bindingPublisher: (expectation, sessionId) async {
            published.add((expectation, sessionId));
            return accept;
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        // Enable → auto-open: the publisher is awaited before any page opens.
        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 10);
        expect(rig.entry.running, isTrue);
        expect(published, hasLength(1));
        expect(published.single.$1.aiId, 'profile-a');
        expect(published.single.$1.runtimeGeneration, 4);
        expect(published.single.$1.sessionId, 'session-X');
        expect(published.single.$2, 'session-X');
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.errorMessage, '本机资料暂不可用，请稍后重试。');
        expect(find.byKey(OfficialAgentKeys.error), findsOneWidget);

        // Manual open publishes too and fails the same honest way.
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 6);
        expect(published, hasLength(2));
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.errorMessage, '本机资料暂不可用，请稍后重试。');

        // Accepted publish → normal open, error cleared.
        accept = true;
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 6);
        await waitOverlayReady(tester, rig);
        expect(published, hasLength(3));
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.runtime.openTargets, hasLength(1));
        expect(rig.entry.pageExpectation!.aiId, 'profile-a');
        expect(rig.entry.pageExpectation!.sessionId, 'session-X');
        expect(rig.entry.errorMessage, isNull);
        expect(find.byKey(OfficialAgentKeys.error), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('a throwing publisher is an honest, redacted failure', (
      tester,
    ) async {
      usePhoneViewport(tester);
      final rig = EntryRig(
        bindingPublisher: (expectation, sessionId) async {
          throw StateError('PERSONA_SECRET token=abc /data/user/0/x');
        },
      );
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      await tester.pumpWidget(entrySettingsApp(rig));
      await pumpFrames(tester, count: 3);

      await toggleOn(tester, rig);
      await pumpFrames(tester, count: 10);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.runtime.openTargets, isEmpty);
      expect(rig.entry.pageExpectation, isNull);
      expect(rig.entry.errorMessage, '本机资料暂不可用，请稍后重试。');
      expect(rig.entry.errorMessage, isNot(contains('PERSONA_SECRET')));
      expect(rig.entry.errorMessage, isNot(contains('token=')));
      expect(find.textContaining('PERSONA_SECRET'), findsNothing);
      expect(tester.takeException(), isNull);

      // Manual open reports the same redacted failure.
      await tapSetting(tester, OfficialAgentKeys.open);
      await pumpFrames(tester, count: 6);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.runtime.openTargets, isEmpty);
      expect(rig.entry.errorMessage, '本机资料暂不可用，请稍后重试。');
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'a late publish result never opens a page after the Agent is closed',
      (tester) async {
        usePhoneViewport(tester);
        final completers = <Completer<bool>>[];
        final rig = EntryRig(
          bindingPublisher: (expectation, sessionId) {
            final completer = Completer<bool>();
            completers.add(completer);
            return completer.future;
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.running, isTrue);
        expect(completers, hasLength(1));
        expect(rig.entry.overlayPresent, isFalse);

        // The user closes the Agent while the publish is still in flight.
        await rig.entry.setEnabled(false);
        await pumpFrames(tester, count: 4);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.overlayPresent, isFalse);

        // The late acceptance must not open a page for the stopped run.
        completers.single.complete(true);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.errorMessage, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a late publish result never opens a page after the account changes',
      (tester) async {
        usePhoneViewport(tester);
        final completers = <Completer<bool>>[];
        final rig = EntryRig(
          bindingPublisher: (expectation, sessionId) {
            final completer = Completer<bool>();
            completers.add(completer);
            return completer.future;
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(completers, hasLength(1));

        rig.model.switchAccount('owner-2');
        await pumpFrames(tester, count: 6);
        completers.single.complete(true);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.errorMessage, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a selected-AI change during publish does not open the old AI page',
      (tester) async {
        usePhoneViewport(tester);
        final completers = <Completer<bool>>[];
        final rig = EntryRig(
          bindingPublisher: (expectation, sessionId) {
            if (completers.isEmpty) {
              final completer = Completer<bool>();
              completers.add(completer);
              return completer.future;
            }
            return Future<bool>.value(true);
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);

        await toggleOn(tester, rig);
        await pumpFrames(tester, count: 8);
        expect(completers, hasLength(1));
        expect(rig.entry.overlayPresent, isFalse);

        // The selected AI switches while the delivery for the old AI is pending.
        rig.model.selectConversationForTest('conv-b');
        await pumpFrames(tester, count: 4);
        completers.single.complete(true);
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.errorMessage, '本机资料已变化，请重试。');

        // Retrying opens the current (new) AI, never the old one.
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.pageExpectation!.aiId, 'profile-b');
        expect(rig.entry.errorMessage, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'identity changes and binding invalidation clear the page; the revoker is called on every model change (diff no-op is the sync)',
      (tester) async {
        usePhoneViewport(tester);
        var generation = 1;
        var provide = true;
        final revoked = <OfficialUiExpectation?>[];
        final rig = EntryRig(
          bindingProvider: (input) {
            if (!provide) return null;
            return OfficialUiExpectation(
              accountId: input.accountId,
              aiId: 'profile-a',
              aiName: '小鲸',
              authGeneration: generation,
              personaVersion: 1,
              bindingDigest: List<String>.filled(64, 'a').join(),
              runtimeGeneration: input.runtimeStatus?.activeGeneration,
              sessionId: input.sessionId,
            );
          },
          bindingRevoker: (current) async {
            revoked.add(current);
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await tester.pumpWidget(entrySettingsApp(rig));
        await pumpFrames(tester, count: 3);
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.pageExpectation!.authGeneration, 1);
        expect(revoked, isEmpty);

        // M2/entry contract: every model change calls the revoker with the
        // current expectation, even when the identity/page did not change. The
        // diff-based revoker (OfficialAgentBindingSync.revokeIfChanged) is the
        // no-op; the page stays open.
        rig.model.selectConversationForTest('conv-other');
        await pumpFrames(tester, count: 6);
        expect(revoked, hasLength(1));
        expect(revoked.last!.authGeneration, 1);
        expect(revoked.last!.aiId, 'profile-a');
        expect(rig.entry.overlayPresent, isTrue);

        // Same AI, new authorization/persona generation: old page cleared, revoker
        // receives the new expectation (not the stale one).
        generation = 2;
        rig.model.selectConversationForTest('conv-other-2');
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(revoked, hasLength(2));
        expect(revoked.last!.authGeneration, 2);
        expect(revoked.last!.aiId, 'profile-a');

        // Re-open binds the new generation.
        await tester.tap(find.byKey(OfficialAgentKeys.open));
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.pageExpectation!.authGeneration, 2);

        // The binding becomes invalid (e.g. revoked): page cleared, revoker gets null.
        provide = false;
        rig.model.selectConversationForTest('conv-other-3');
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(revoked, hasLength(3));
        expect(revoked.last, isNull);

        // Re-provide and open; switching account withdraws via revoker(null).
        provide = true;
        generation = 3;
        await tester.tap(find.byKey(OfficialAgentKeys.open));
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(revoked, hasLength(3));
        rig.model.switchAccount('owner-2');
        await pumpFrames(tester, count: 8);
        expect(rig.entry.overlayPresent, isFalse);
        expect(revoked, hasLength(4));
        expect(revoked.last, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'real local material + binding sync: auto-open publishes, persona change and revocation withdraw through the runtime channel',
      (tester) async {
        usePhoneViewport(tester);
        const String marker = 'ENTRY_SYNC_PERSONA_SENTINEL_{{name}}';
        const MethodChannel channel = MethodChannel(
          OfficialRuntimeClient.channelName,
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <MethodCall>[];
        final materials = <OfficialAgentMaterial>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'bindAgentMaterial') {
            final args = (call.arguments as Map).cast<String, Object?>();
            final material = OfficialAgentMaterial.decode(
              args['material']! as String,
            );
            materials.add(material);
            return <String, Object?>{
              'accepted': true,
              'account': material.account,
              'generation': 4,
              'bindingDigest': material.binding.bindingDigest,
            };
          }
          if (call.method == 'revokeAgentBinding') {
            final args = (call.arguments as Map).cast<String, Object?>();
            return <String, Object?>{
              'accepted': true,
              'account': args['account'],
              'generation': 4,
            };
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final EntryModel model = EntryModel()
          ..aiAccounts = const <ShellOwnedAi>[_aiA]
          ..directStates.addAll(_directStates());
        final service = OfficialLocalAgentService(
          model: model,
          persistence: InMemoryLocalAgentMaterialPersistence(),
          clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
        );
        addTearDown(service.dispose);
        await service.initialize();
        await service.settle();
        await service.upsertLocalProfile(
          ownerAccountId: 'owner-1',
          aiAccountId: 'ai-account-a',
          aiDisplayName: '小鲸',
          persona: LocalPersonaSnapshot.fromText(
            version: 1,
            text: 'P0 核心：$marker 原样',
          ),
        );
        final client = OfficialRuntimeClient();
        addTearDown(client.dispose);
        final sync = OfficialAgentBindingSync(
          service: service,
          runtime: client,
        );
        final FakeOfficialRuntime runtime = FakeOfficialRuntime()
          ..emit(
            fakeRuntimeStatus(phase: 'off', account: 'owner-1', generation: 3),
          );
        final scheduler = ManualScheduler();
        final surfaces = <FakeOfficialWebSurface>[];
        final entry = OfficialAgentController(
          model: model,
          runtime: runtime,
          scheduler: scheduler,
          bindingProvider: service.resolve,
          bindingListenable: service,
          bindingPublisher: (expectation, sessionId) async {
            final receipt = await sync.publishForExpectation(expectation);
            return receipt?.accepted ?? false;
          },
          bindingRevoker: (next) => sync.revokeIfChanged(next),
          surfaceBuilder:
              (
                BuildContext context,
                ValueChanged<OfficialWebSurface> onCreated,
              ) => FakeSurfaceHost(
                onSurfaceCreated: onCreated,
                onCreated: surfaces.add,
              ),
        );
        addTearDown(() async {
          scheduler.cancelAll();
          entry.dispose();
          await runtime.close();
        });
        await entry.initialize();
        await tester.pumpWidget(entrySettingsAppFor(model, entry));
        await pumpFrames(tester, count: 3);

        // Enable → auto-open publishes canonical local material over the private
        // channel before the page mounts.
        await tester.tap(find.byKey(OfficialAgentKeys.sectionSwitch));
        await pumpFrames(tester, count: 8);
        await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.ready);
        await pumpFrames(tester, count: 8);
        expect(entry.overlayVisible, isTrue);
        expect(materials, hasLength(1));
        final first = materials.single;
        expect(first.binding.aiProfileId, 'profile-a');
        expect(first.binding.aiAccountId, 'ai-account-a');
        expect(first.binding.authGeneration, 1);
        expect(first.binding.runtimeGeneration, 4);
        expect(first.binding.conversationId, 'conv-a');
        expect(first.persona.prompt, 'P0 核心：$marker 原样');
        expect(first.persona.prompt, contains('{{name}}'));
        expect(entry.pageExpectation!.authGeneration, 1);
        expect(entry.pageExpectation!.aiId, 'profile-a');
        final bindCall = calls.singleWhere(
          (call) => call.method == 'bindAgentMaterial',
        );
        final wire = (jsonDecode(
          (bindCall.arguments as Map)['material']! as String,
        ) as Map).cast<String, Object?>();
        expect(
          AgentPresetBinding.fromJson(
            (wire['binding'] as Map).cast<String, Object?>(),
          ).bindingDigest,
          first.binding.bindingDigest,
        );
        expect(
          OfficialAgentMaterial.decode(
            (bindCall.arguments as Map)['material']! as String,
          ).toJson(),
          first.toJson(),
        );

        // Persona change: identity changes, old page cleared and the previously
        // published runtime material is withdrawn for that AI.
        final updated = await service.upsertLocalProfile(
          ownerAccountId: 'owner-1',
          aiAccountId: 'ai-account-a',
          aiDisplayName: '小鲸',
          persona: LocalPersonaSnapshot.fromText(
            version: 2,
            text: 'P0 v2：$marker 原样',
          ),
        );
        expect(updated, isNotNull);
        await pumpFrames(tester, count: 10);
        expect(entry.overlayPresent, isFalse);
        final revokes = calls
            .where((call) => call.method == 'revokeAgentBinding')
            .toList();
        expect(revokes, hasLength(1));
        final revokeArgs = (revokes.single.arguments as Map)
            .cast<String, Object?>();
        expect(revokeArgs, <String, Object?>{
          'account': 'owner-1',
          'aiId': 'profile-a',
        });
        expect(
          revokeArgs.values.any(
            (value) => value.toString().contains('ENTRY_SYNC'),
          ),
          isFalse,
        );

        // Re-open publishes the new generation (new persona/authGeneration/digest).
        await tester.tap(find.byKey(OfficialAgentKeys.open));
        await pumpFrames(tester, count: 4);
        await pumpUntilPhase(tester, entry.controller, OfficialWebPhase.ready);
        await pumpFrames(tester, count: 8);
        expect(entry.overlayVisible, isTrue);
        expect(materials, hasLength(2));
        final second = materials.last;
        expect(
          second.binding.authGeneration,
          greaterThan(first.binding.authGeneration),
        );
        expect(second.binding.personaVersion, 2);
        expect(second.persona.prompt, 'P0 v2：$marker 原样');
        expect(
          second.binding.bindingDigest,
          isNot(first.binding.bindingDigest),
        );
        expect(entry.pageExpectation!.authGeneration, 2);

        // Live consent revoked (撤权): PR1 retires the binding; the page clears and
        // the runtime material is withdrawn account-wide (revoker(null)).
        model.setDirectState(
          'ai-account-a',
          const ShellOwnAiDirectState(
            phase: ShellOwnAiDirectPhase.ready,
            profileId: 'profile-a',
            revision: 2,
            enabled: false,
            conversationId: 'conv-a',
          ),
        );
        await pumpFrames(tester, count: 10);
        expect(entry.overlayPresent, isFalse);
        expect(entry.pageExpectation, isNull);
        expect(entry.currentExpectation, isNull);
        final revokesAfter = calls
            .where((call) => call.method == 'revokeAgentBinding')
            .toList();
        expect(revokesAfter, hasLength(2));
        expect(
          (revokesAfter.last.arguments as Map).cast<String, Object?>(),
          <String, Object?>{'account': 'owner-1', 'aiId': 'profile-a'},
        );
        expect(tester.takeException(), isNull);
      },
    );

    test('M2: A published -> close -> B published; revoking A while the expectation still names B withdraws only A', () async {
      final EntryModel model = EntryModel()
        ..aiAccounts = const <ShellOwnedAi>[_aiA, _aiB];
      final service = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
        clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
      );
      addTearDown(service.dispose);
      await service.initialize();
      await service.settle();
      final profileA = (await service.upsertLocalProfile(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-a',
        aiDisplayName: '小鲸',
        persona: LocalPersonaSnapshot.fromText(
          version: 1,
          text: 'P0 A：{{name}} 原样',
        ),
      ))!;
      final profileB = (await service.upsertLocalProfile(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-b',
        aiDisplayName: '小汐',
        persona: LocalPersonaSnapshot.fromText(
          version: 1,
          text: 'P0 B：{{name}} 原样',
        ),
      ))!;

      final calls = <Map<String, Object?>>[];
      Future<Object?> invoke(String method, Map<String, Object?>? args) async {
        final mapped = <String, Object?>{
          'method': method,
          'args': <String, Object?>{...?args},
        };
        calls.add(mapped);
        if (method == 'bindAgentMaterial') {
          final material = OfficialAgentMaterial.decode(
            args!['material']! as String,
          );
          return <String, Object?>{
            'accepted': true,
            'account': material.account,
            'generation': 9,
            'bindingDigest': material.binding.bindingDigest,
          };
        }
        if (method == 'revokeAgentBinding') {
          return <String, Object?>{
            'accepted': true,
            'account': args!['account'],
            'generation': 9,
          };
        }
        return null;
      }

      final sync = OfficialAgentBindingSync.withInvoker(
        service: service,
        invoke: invoke,
      );
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 9,
          ),
        );
      final entry = OfficialAgentController(
        model: model,
        runtime: runtime,
        scheduler: ManualScheduler(),
        bindingProvider: service.resolve,
        bindingListenable: service,
        bindingPublisher: (expectation, sessionId) async {
          final receipt = await sync.publishForExpectation(expectation);
          return receipt?.accepted ?? false;
        },
        bindingRevoker: (next) => sync.revokeIfChanged(next),
      );
      addTearDown(() async {
        entry.dispose();
        await runtime.close();
      });
      await entry.initialize();

      int bindCount() =>
          calls.where((call) => call['method'] == 'bindAgentMaterial').length;
      List<Map<String, Object?>> revokes() => calls
          .where((call) => call['method'] == 'revokeAgentBinding')
          .toList(growable: false);

      // Open A: publishes A's material.
      model
        ..stickyConversation = 'conv-a'
        ..stickyAiAccount = 'ai-account-a';
      model.selectConversationForTest('conv-a');
      await entry.enterOfficialUi();
      expect(entry.pageExpectation!.aiId, profileA.aiProfileId);
      expect(bindCount(), 1);
      expect(revokes(), isEmpty);

      // Close the page (runtime keeps running), select and open B.
      entry.controller.clearSurfaceForIdentityChange();
      await Future<void>.delayed(Duration.zero);
      expect(entry.pageExpectation, isNull);
      model
        ..stickyConversation = 'conv-b'
        ..stickyAiAccount = 'ai-account-b';
      model.selectConversationForTest('conv-b');
      await Future<void>.delayed(Duration.zero);
      // Switching selection does not retire the still-active A.
      expect(revokes(), isEmpty);
      await entry.enterOfficialUi();
      expect(entry.pageExpectation!.aiId, profileB.aiProfileId);
      expect(bindCount(), 2);
      expect(revokes(), isEmpty);

      // A's grant is revoked while the entry's expectation still names B.
      await service.setLocalGrant(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-a',
        enabled: false,
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(
        entry.pageExpectation!.aiId,
        profileB.aiProfileId,
        reason: 'B is still valid; its page stays open',
      );
      final revoked = revokes();
      expect(revoked, hasLength(1));
      expect(revoked.single['args'], <String, Object?>{
        'account': 'owner-1',
        'aiId': profileA.aiProfileId,
      });
      // B was never withdrawn and a repeated reconcile changes nothing.
      await sync.revokeIfChanged(entry.pageExpectation);
      expect(revokes(), hasLength(1));
    });

    test('accepted-but-changed publish withdraws the just-published obsolete generation and never opens the old page', () async {
      final EntryModel model = EntryModel()
        ..aiAccounts = const <ShellOwnedAi>[_aiA];
      final service = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
        clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
      );
      addTearDown(service.dispose);
      await service.initialize();
      await service.settle();
      final profileA = (await service.upsertLocalProfile(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-a',
        aiDisplayName: '小鲸',
        persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0 v1'),
      ))!;

      final calls = <Map<String, Object?>>[];
      Future<Object?> invoke(String method, Map<String, Object?>? args) async {
        calls.add(<String, Object?>{
          'method': method,
          'args': <String, Object?>{...?args},
        });
        if (method == 'bindAgentMaterial') {
          final material = OfficialAgentMaterial.decode(
            args!['material']! as String,
          );
          return <String, Object?>{
            'accepted': true,
            'account': material.account,
            'generation': 9,
            'bindingDigest': material.binding.bindingDigest,
          };
        }
        return <String, Object?>{
          'accepted': true,
          'account': args!['account'],
          'generation': 9,
        };
      }

      final sync = OfficialAgentBindingSync.withInvoker(
        service: service,
        invoke: invoke,
      );
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 9,
          ),
        );
      var injectedChange = false;
      final entry = OfficialAgentController(
        model: model,
        runtime: runtime,
        scheduler: ManualScheduler(),
        bindingProvider: service.resolve,
        bindingListenable: service,
        bindingPublisher: (expectation, sessionId) async {
          final receipt = await sync.publishForExpectation(expectation);
          if (!injectedChange) {
            injectedChange = true;
            // The live consent turns invalid while the accepted delivery is in
            // flight; no model notification, so only the post-publish
            // revalidation sees it.
            model.directStates['ai-account-a'] = const ShellOwnAiDirectState(
              phase: ShellOwnAiDirectPhase.ready,
              profileId: 'profile-a',
              revision: 2,
              enabled: false,
              conversationId: 'conv-a',
            );
          }
          return receipt?.accepted ?? false;
        },
        bindingRevoker: (next) => sync.revokeIfChanged(next),
      );
      addTearDown(() async {
        entry.dispose();
        await runtime.close();
      });
      await entry.initialize();

      await entry.enterOfficialUi();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      // The old page never opened; a readable "changed" error is shown.
      expect(entry.pageExpectation, isNull);
      expect(entry.overlayPresent, isFalse);
      expect(entry.errorMessage, '本机资料已变化，请重试。');
      // The accepted old-generation material was withdrawn for that AI.
      final revokes = calls
          .where((call) => call['method'] == 'revokeAgentBinding')
          .toList(growable: false);
      expect(revokes, hasLength(1));
      expect(revokes.single['args'], <String, Object?>{
        'account': 'owner-1',
        'aiId': profileA.aiProfileId,
      });
      expect(
        calls.where((call) => call['method'] == 'bindAgentMaterial').length,
        1,
      );
    });

    test('a still-current AI is not withdrawn when an accepted publish is rejected only because another AI became current', () async {
      final EntryModel model = EntryModel()
        ..aiAccounts = const <ShellOwnedAi>[_aiA, _aiB];
      final service = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
        clock: FakeClock(DateTime.utc(2026, 12, 18, 0, 30)),
      );
      addTearDown(service.dispose);
      await service.initialize();
      await service.settle();
      final profileA = (await service.upsertLocalProfile(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-a',
        aiDisplayName: '小鲸',
        persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0 A'),
      ))!;
      final profileB = (await service.upsertLocalProfile(
        ownerAccountId: 'owner-1',
        aiAccountId: 'ai-account-b',
        aiDisplayName: '小汐',
        persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0 B'),
      ))!;
      expect(profileA.aiProfileId, isNot(profileB.aiProfileId));

      final calls = <Map<String, Object?>>[];
      Future<Object?> invoke(String method, Map<String, Object?>? args) async {
        calls.add(<String, Object?>{
          'method': method,
          'args': <String, Object?>{...?args},
        });
        if (method == 'bindAgentMaterial') {
          final material = OfficialAgentMaterial.decode(
            args!['material']! as String,
          );
          return <String, Object?>{
            'accepted': true,
            'account': material.account,
            'generation': 9,
            'bindingDigest': material.binding.bindingDigest,
          };
        }
        return <String, Object?>{
          'accepted': true,
          'account': args!['account'],
          'generation': 9,
        };
      }

      final sync = OfficialAgentBindingSync.withInvoker(
        service: service,
        invoke: invoke,
      );
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: 'owner-1',
            generation: 9,
          ),
        );
      var switchedDuringPublish = false;
      final entry = OfficialAgentController(
        model: model,
        runtime: runtime,
        scheduler: ManualScheduler(),
        bindingProvider: service.resolve,
        bindingListenable: service,
        bindingPublisher: (expectation, sessionId) async {
          final receipt = await sync.publishForExpectation(expectation);
          if (!switchedDuringPublish) {
            switchedDuringPublish = true;
            // The selection switches to B while A's delivery is in flight; no
            // model notification, so the post-publish revalidation sees B.
            model
              ..stickyConversation = 'conv-b'
              ..stickyAiAccount = 'ai-account-b'
              ..selectedConversationId = 'conv-b';
          }
          return receipt?.accepted ?? false;
        },
        bindingRevoker: (next) => sync.revokeIfChanged(next),
      );
      addTearDown(() async {
        entry.dispose();
        await runtime.close();
      });
      await entry.initialize();

      model
        ..stickyConversation = 'conv-a'
        ..stickyAiAccount = 'ai-account-a';
      model.selectConversationForTest('conv-a');
      await entry.enterOfficialUi();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(entry.pageExpectation, isNull);
      expect(entry.overlayPresent, isFalse);
      expect(entry.errorMessage, '本机资料已变化，请重试。');
      // A is still a current active local binding: the diff keeps it and does
      // not wrongly withdraw the valid AI.
      expect(
        calls.where((call) => call['method'] == 'revokeAgentBinding'),
        isEmpty,
      );

      // The next open publishes B; both A and B remain valid runtime materials.
      await entry.enterOfficialUi();
      expect(entry.pageExpectation!.aiId, profileB.aiProfileId);
      expect(entry.overlayPresent, isTrue);
      expect(
        calls.where((call) => call['method'] == 'bindAgentMaterial').length,
        2,
      );
      expect(
        calls.where((call) => call['method'] == 'revokeAgentBinding'),
        isEmpty,
      );
      await sync.revokeIfChanged(entry.pageExpectation);
      expect(
        calls.where((call) => call['method'] == 'revokeAgentBinding'),
        isEmpty,
      );
    });
  });

  group('shell wiring', () {
    testWidgets(
      'overlay is the root-stack top layer; system back goes to the controller first; returned page stays offstage; close removes it',
      (tester) async {
        usePhoneViewport(tester);
        final EntryModel model = _modelWithAis()
          ..connectedAccountId = 'owner-1';
        final rig = EntryRig(model: model);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();

        await tester.pumpWidget(
          WhaleChatApp(model: model, officialAgent: rig.entry),
        );
        await pumpFrames(tester, count: 6);
        expect(find.byType(WhaleChatApp), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.overlay), findsNothing);

        // Open settings and enable from the 「本机 Agent」 section.
        await tester.tap(find.byTooltip('设置'));
        await pumpFrames(tester, count: 6);
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(find.byKey(OfficialAgentKeys.section), findsOneWidget);
        await tapSetting(tester, OfficialAgentKeys.sectionSwitch);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(find.byKey(OfficialWebKeys.screen), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
          '小鲸',
        );
        rig.surface.draft = '壳层草稿';

        // System back with the overlay visible goes to the page surface: the
        // IME first, then an in-page modal; the shell's settings stay put.
        rig.surface.backOutcome = OfficialWebBackOutcome.imeHidden;
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 4);
        expect(rig.surface.systemBacks, 1);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(rig.surface.pauses, 0);

        rig.surface.backOutcome = OfficialWebBackOutcome.webLayerClosed;
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 4);
        expect(rig.surface.systemBacks, 2);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);

        // Nothing in the page consumed the back: return to 鲸言 (still on the
        // settings page the user left), page kept offstage, settings not popped.
        rig.surface.backOutcome = OfficialWebBackOutcome.unhandled;
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 6);
        expect(rig.surface.systemBacks, 3);
        expect(rig.entry.pageReturned, isTrue);
        expect(rig.entry.overlayPresent, isTrue);
        expect(rig.entry.overlayVisible, isFalse);
        expect(
          tester
              .widget<Offstage>(find.byKey(OfficialAgentKeys.overlay))
              .offstage,
          isTrue,
        );
        expect(
          find.byType(SettingsScreen),
          findsOneWidget,
          reason: 'system back did not run the shell settings-back while the overlay was visible',
        );
        expect(rig.surface.pauses, 1);
        expect(rig.surface.disposes, 0);
        expect(rig.surface.loads, hasLength(1));
        expect(rig.surface.draft, '壳层草稿');
        expect(find.text('进入官方界面'), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          'Agent 运行中',
        );

        // With the overlay offstage, system back is the shell's again: settings
        // closes, the kept page and the running Agent are untouched.
        await tester.binding.handlePopRoute();
        await pumpFrames(tester, count: 6);
        expect(find.byType(SettingsScreen), findsNothing);
        expect(rig.entry.pageReturned, isTrue);
        expect(rig.entry.overlayPresent, isTrue);
        expect(rig.surface.disposes, 0);
        expect(rig.surface.loads, hasLength(1));

        // Re-enter from settings: keeps the WebView and draft.
        await tester.tap(find.byTooltip('设置'));
        await pumpFrames(tester, count: 6);
        expect(find.text('进入官方界面'), findsOneWidget);
        await tapSetting(tester, OfficialAgentKeys.open);
        await pumpFrames(tester, count: 4);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.overlayVisible, isTrue);
        expect(rig.surface.resumes, 1);
        expect(
          rig.surface.loads,
          hasLength(1),
          reason: 'no reload on re-entry',
        );
        expect(rig.surface.disposes, 0);
        expect(rig.surface.draft, '壳层草稿');
        expect(rig.surfaces, hasLength(1));

        // Return, close from settings (no unfinished tasks → direct confirm),
        // overlay removed from the tree and disposed.
        await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        await pumpFrames(tester, count: 6);
        await tapSetting(tester, OfficialAgentKeys.close);
        await pumpFrames(tester, count: 4);
        expect(find.byKey(OfficialAgentKeys.closeDialog), findsOneWidget);
        await tapSetting(tester, OfficialAgentKeys.closeConfirm);
        await tester.pumpAndSettle();
        expect(find.byKey(OfficialAgentKeys.overlay), findsNothing);
        expect(find.byKey(OfficialWebKeys.screen), findsNothing);
        expect(rig.surface.disposes, 1);
        expect(rig.entry.running, isFalse);
        expect(rig.entry.overlayPresent, isFalse);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(OfficialAgentKeys.sectionSwitch),
              )
              .value,
          isFalse,
        );
        expect(
          tester.widget<Text>(find.byKey(OfficialAgentKeys.status)).data,
          '未开启',
        );
        expect(find.byType(WhaleChatApp), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'the 「本机 Agent」 section stays independent of plugin capability state without the removed switch',
      (tester) async {
        usePhoneViewport(tester);
        final rig = EntryRig();
        final pluginRig = PluginTestRig(memory: true);
        addTearDown(pluginRig.dispose);
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        await pluginRig.initialize();
        await tester.pumpWidget(
          entrySettingsAppFor(
            rig.model,
            rig.entry,
            plugins: pluginRig.controller,
          ),
        );
        await pumpFrames(tester, count: 3);

        // Enabling the local Agent leaves the plugin capability state alone.
        await toggleOn(tester, rig);
        await waitOverlayReady(tester, rig);
        expect(rig.entry.running, isTrue);
        expect(pluginRig.controller.agentEnabled, isFalse);
        expect(find.byKey(OfficialAgentKeys.sectionSwitch), findsOneWidget);

        await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        await pumpFrames(tester, count: 6);
        await tester.scrollUntilVisible(
          find.byKey(const Key('open-plugin-center')),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await pumpFrames(tester, count: 3);
        expect(
          find.byKey(const Key('settings-agent-capability')),
          findsNothing,
        );
        expect(find.text('Agent 能力'), findsNothing);

        // A retained legacy preference also cannot bring back the old switch or
        // interfere with the official local-only entry.
        await pluginRig.controller.setAgentEnabled(true);
        await pumpFrames(tester, count: 3);
        expect(pluginRig.controller.agentEnabled, isTrue);
        expect(rig.entry.running, isTrue);
        expect(
          find.byKey(const Key('settings-agent-capability')),
          findsNothing,
        );
        expect(find.text('Agent 能力'), findsNothing);

        await tester.scrollUntilVisible(
          find.byKey(OfficialAgentKeys.sectionSwitch),
          -300,
          scrollable: find.byType(Scrollable).first,
        );
        await pumpFrames(tester, count: 3);
        expect(find.byKey(OfficialAgentKeys.sectionSwitch), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
