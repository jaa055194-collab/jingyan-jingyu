// R3/G3b PR2 wiring tests: full SessionReceipt through the G3a provider, the
// entry, the G2 page controller and the production-like stack.
//
// Real G3a local material service + real entry/controller/screen with a fake
// target lookup (ValueNotifier), fake publisher, fake runtime and fake surface:
// boundary/generation plumbing, target/generation change clearing old page
// storage, re-entry rules, mapping fence/revocation masking, resolver failure
// and the G3a resolve() target fields. No host, DSH runtime or network.

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_local_provider_test.dart' show FakeLocalAgentSource, ProviderModel;
import 'official_web_controller_test.dart' show FakeSurface, Harness, exp;
import 'official_web_screen_test.dart'
    show
        FakeOfficialRuntime,
        FakeOfficialWebSurface,
        FakeSurfaceHost,
        ManualScheduler,
        fakeRuntimeStatus,
        pumpFrames,
        pumpUntilPhase;

const String _owner = 'owner-1';
const String _ai = 'ai-account-a';
const String _profile = 'profile-a';
const String _conv = 'conv-a';

ShellOwnedAi _owned() =>
    const ShellOwnedAi(accountId: _ai, displayName: '小鲸', disabled: false);

ShellOwnAiDirectState _ready({
  required int revision,
  required bool enabled,
}) => ShellOwnAiDirectState(
  phase: ShellOwnAiDirectPhase.ready,
  profileId: _profile,
  revision: revision,
  enabled: enabled,
  conversationId: _conv,
);

OfficialUiSessionTarget _target({
  String sessionId = 'dsh-1',
  int generation = 1,
  int boundary = 12,
}) => OfficialUiSessionTarget(
  sessionId: sessionId,
  sessionGeneration: generation,
  expectedBoundary: boundary,
);

final class _PublishGate {
  bool value = true;
}

final class _WiringRig {
  _WiringRig._({
    required this.model,
    required this.service,
    required this.runtime,
    required this.scheduler,
    required this.entry,
    required this.target,
    required this.surfaces,
    required this.published,
    required this.gate,
  });

  final ProviderModel model;
  final OfficialLocalAgentService service;
  final FakeOfficialRuntime runtime;
  final ManualScheduler scheduler;
  final OfficialAgentController entry;
  final ValueNotifier<OfficialUiSessionTarget?> target;
  final List<FakeOfficialWebSurface> surfaces;
  final List<OfficialUiExpectation> published;
  final _PublishGate gate;

  bool get publishResult => gate.value;
  set publishResult(bool value) => gate.value = value;

  FakeOfficialWebSurface get surface => surfaces.last;

  static Future<_WiringRig> create({OfficialUiSessionTarget? target}) async {
    final model = ProviderModel()
      ..aiAccounts = <ShellOwnedAi>[_owned()];
    final service = OfficialLocalAgentService(
      model: model,
      persistence: InMemoryLocalAgentMaterialPersistence(),
      source: FakeLocalAgentSource(),
    );
    await service.initialize();
    await service.settle();
    await service.upsertLocalProfile(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      aiDisplayName: '小鲸',
      persona: LocalPersonaSnapshot.fromText(version: 1, text: '人格正文'),
      aiProfileId: _profile,
    );
    model.setDirectState(_ai, _ready(revision: 1, enabled: true));
    service.captureRequest(requestId: 'warm', aiAccountId: _ai);
    await service.settle();

    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(
          phase: 'running',
          account: _owner,
          generation: 9,
        ),
      );
    final scheduler = ManualScheduler();
    final notifier = ValueNotifier<OfficialUiSessionTarget?>(target);
    final published = <OfficialUiExpectation>[];
    final surfaces = <FakeOfficialWebSurface>[];
    final gate = _PublishGate();
    final entry = OfficialAgentController(
      model: model,
      runtime: runtime,
      scheduler: scheduler,
      bindingProvider: service.resolve,
      bindingListenable: Listenable.merge(<Listenable>[service, notifier]),
      bindingPublisher: (expectation, sessionId) async {
        published.add(expectation);
        return gate.value;
      },
      sessionTargetProvider: (input) => notifier.value,
      sessionTargetResolver: (input) async => notifier.value,
      surfaceBuilder:
          (BuildContext context, ValueChanged<OfficialWebSurface> onCreated) =>
              FakeSurfaceHost(
                onSurfaceCreated: onCreated,
                onCreated: (FakeOfficialWebSurface surface) {
                  final current = notifier.value;
                  surface
                    ..sessionGeneration = current?.sessionGeneration
                    ..observedBoundary = current?.expectedBoundary ?? 0
                    ..pageSessionId = current?.sessionId;
                  surfaces.add(surface);
                },
              ),
    );
    final rig = _WiringRig._(
      model: model,
      service: service,
      runtime: runtime,
      scheduler: scheduler,
      entry: entry,
      target: notifier,
      surfaces: surfaces,
      published: published,
      gate: gate,
    );
    await rig.entry.initialize();
    return rig;
  }

  Future<void> dispose() async {
    scheduler.cancelAll();
    entry.dispose();
    target.dispose();
    service.dispose();
    await runtime.close();
  }
}

Widget _stack(_WiringRig rig) => MaterialApp(
  debugShowCheckedModeBanner: false,
  home: Builder(
    builder: (BuildContext context) => Scaffold(
      body: ListenableBuilder(
        listenable: rig.entry,
        builder: (BuildContext context, Widget? _) {
          final Widget? overlay = rig.entry.buildOverlay(context);
          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              const ColoredBox(color: Color(0xFFFFFFFF)),
              if (overlay != null) Positioned.fill(child: overlay),
            ],
          );
        },
      ),
    ),
  ),
);

void usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _pumpRig(WidgetTester tester, _WiringRig rig) async {
  usePhoneViewport(tester);
  await tester.pumpWidget(_stack(rig));
  await pumpFrames(tester, count: 4);
}

Future<void> _enterReady(WidgetTester tester, _WiringRig rig) async {
  await rig.entry.enterOfficialUi();
  await pumpUntilPhase(tester, rig.entry.controller, OfficialWebPhase.ready);
  await pumpFrames(tester, count: 8);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('G3a resolve() carries the full SessionReceipt', () {
    test('target fields flow into the expectation; legacy sessionId still works', () async {
      final rig = await _WiringRig.create();
      addTearDown(rig.dispose);
      final input = OfficialAgentBindingInput(
        model: rig.model,
        accountId: _owner,
        runtimeStatus: fakeRuntimeStatus(
          phase: 'running',
          account: _owner,
          generation: 9,
        ),
        sessionId: null,
        sessionTarget: _target(sessionId: 'dsh-9', generation: 3, boundary: 42),
      );
      final expectation = rig.service.resolve(input);
      expect(expectation, isNotNull);
      expect(expectation!.sessionId, 'dsh-9');
      expect(expectation.sessionGeneration, 3);
      expect(expectation.expectedBoundary, 42);
      expect(expectation.aiId, _profile);
      expect(expectation.aiName, '小鲸');
      expect(expectation.runtimeGeneration, 9);
      expect(expectation.authGeneration, greaterThan(0));
      expect(expectation.bindingDigest, hasLength(64));

      // No target: the legacy single session id keeps boundary 0 and no
      // session generation (G2 placeholder/independent view).
      final legacy = rig.service.resolve(
        OfficialAgentBindingInput(
          model: rig.model,
          accountId: _owner,
          runtimeStatus: null,
          sessionId: 'session-X',
        ),
      );
      expect(legacy!.sessionId, 'session-X');
      expect(legacy.sessionGeneration, isNull);
      expect(legacy.expectedBoundary, 0);

      // No target and no legacy id: home view.
      final home = rig.service.resolve(
        OfficialAgentBindingInput(
          model: rig.model,
          accountId: _owner,
          runtimeStatus: null,
          sessionId: null,
        ),
      );
      expect(home!.sessionId, isNull);
      expect(home.sessionGeneration, isNull);
      expect(home.expectedBoundary, 0);
    });
  });

  group('entry + controller target/generation wiring', () {
    testWidgets('opening publishes the full target, shows the binding AI name and reaches ready at boundary 12', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);

      await _enterReady(tester, rig);
      expect(rig.entry.overlayVisible, isTrue);
      expect(rig.published, hasLength(1));
      final published = rig.published.single;
      expect(published.aiId, _profile);
      expect(published.aiName, '小鲸');
      expect(published.sessionId, 'dsh-1');
      expect(published.sessionGeneration, 1);
      expect(published.expectedBoundary, 12);
      expect(published.runtimeGeneration, 9);
      expect(published.authGeneration, greaterThan(0));
      expect(rig.entry.pageExpectation!.sessionId, 'dsh-1');
      expect(rig.entry.pageExpectation!.sessionGeneration, 1);
      expect(rig.entry.pageExpectation!.expectedBoundary, 12);
      expect(rig.entry.currentExpectation!.sessionId, 'dsh-1');
      expect(rig.entry.currentExpectation!.expectedBoundary, 12);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
        '小鲸',
      );
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(rig.surfaces, hasLength(1));
      expect(rig.surfaces.single.openSessionCalls, <String>['dsh-1']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a target generation change clears the old page storage and opens a fresh page', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      await _enterReady(tester, rig);
      final oldSurface = rig.surface;
      expect(rig.surfaces, hasLength(1));

      // Mapping invalidation/rebuild: a new session + session generation.
      rig.target.value = _target(sessionId: 'dsh-2', generation: 2, boundary: 12);
      await pumpFrames(tester, count: 8);
      // Entry clears the old page immediately (masked/closed, surface disposed
      // with origin storage cleared) — it never stays visible for the old gen.
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.pageExpectation, isNull);
      expect(oldSurface.disposes, 1);
      expect(oldSurface.clearStorages, 1);

      await _enterReady(tester, rig);
      expect(rig.entry.overlayVisible, isTrue);
      expect(rig.published, hasLength(2));
      expect(rig.published.last.sessionId, 'dsh-2');
      expect(rig.published.last.sessionGeneration, 2);
      expect(rig.published.last.expectedBoundary, 12);
      expect(rig.surfaces, hasLength(2));
      expect(rig.surfaces.last.openSessionCalls, <String>['dsh-2']);
      expect(rig.surfaces.last.sessionGeneration, 2);
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a fenced/missing mapping (target null) clears the old page without reopening', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      await _enterReady(tester, rig);
      final oldSurface = rig.surface;

      rig.target.value = null;
      await pumpFrames(tester, count: 8);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.pageExpectation, isNull);
      expect(rig.entry.controller.state.phase, OfficialWebPhase.closed);
      expect(oldSurface.disposes, 1);
      expect(oldSurface.clearStorages, 1);

      // Entering again asks the resolver; null keeps the page closed with an
      // honest readable error and publishes nothing new.
      await rig.entry.enterOfficialUi();
      await pumpFrames(tester, count: 4);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.errorMessage, '本机会话暂不可用，请稍后重试。');
      expect(rig.published, hasLength(1));
      expect(rig.surfaces, hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('revoking the G3a binding clears the page and removes the target', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      await _enterReady(tester, rig);
      expect(rig.entry.currentExpectation, isNotNull);
      final oldSurface = rig.surface;

      rig.model.setDirectState(_ai, _ready(revision: 2, enabled: false));
      await pumpFrames(tester, count: 10);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.pageExpectation, isNull);
      expect(rig.entry.currentExpectation, isNull);
      expect(oldSurface.disposes, 1);
      expect(oldSurface.clearStorages, 1);

      // A stale resolver target must not resurrect the page after revoke.
      rig.target.value = _target(boundary: 12);
      await rig.entry.enterOfficialUi();
      await pumpFrames(tester, count: 4);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.published, hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('boundary growth beyond the proven boundary reloads and clears the old page; re-entry within the proven boundary keeps the page and draft', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      await _enterReady(tester, rig);
      final firstSurface = rig.surface;
      firstSurface.draft = '旧代草稿';
      expect(rig.entry.controller.state.expectation.expectedBoundary, 12);

      // Append-style boundary growth beyond what the page proved: the entry
      // does not re-enter the old page; it opens a fresh page (old storage is
      // cleared and the new target is located again).
      rig.target.value = _target(boundary: 24);
      await pumpFrames(tester, count: 6);
      // A boundary-only advance with the same session/generation does not
      // proactively clear the ready page; the next open decides.
      expect(rig.entry.overlayPresent, isTrue);
      await _enterReady(tester, rig);
      expect(firstSurface.disposes, 1);
      expect(firstSurface.clearStorages, 1);
      expect(rig.surfaces, hasLength(2));
      expect(rig.surfaces.last.observedBoundary, 24);
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(rig.entry.pageExpectation!.expectedBoundary, 24);
      expect(rig.published, hasLength(2));
      expect(rig.published.last.expectedBoundary, 24);
      final secondSurface = rig.surface;
      secondSurface.draft = '新代草稿';

      // Return and re-enter with the same target/generation and a boundary
      // that is already proven (<= observed): the kept page is reused, no
      // reload, draft preserved, no republish.
      await rig.entry.controller.returnToJingyan();
      await pumpFrames(tester, count: 4);
      expect(rig.entry.pageReturned, isTrue);
      expect(rig.published, hasLength(2));
      await _enterReady(tester, rig);
      expect(rig.surfaces, hasLength(2), reason: 'same page kept');
      expect(secondSurface.disposes, 0);
      expect(secondSurface.loads, hasLength(1));
      expect(secondSurface.pauses, 1);
      expect(secondSurface.resumes, 1);
      expect(secondSurface.draft, '新代草稿');
      expect(rig.published, hasLength(2), reason: 'no republish on re-entry');
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a boundary that grew beyond the proven boundary re-enters by reloading, not reusing the stale page', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      await _enterReady(tester, rig);
      final firstSurface = rig.surface;
      firstSurface.draft = '旧草稿';
      await rig.entry.controller.returnToJingyan();
      await pumpFrames(tester, count: 4);

      // Mapping advanced to boundary 18; the kept page only proved 12.
      rig.target.value = _target(boundary: 18);
      await _enterReady(tester, rig);
      expect(firstSurface.disposes, 1);
      expect(rig.surfaces, hasLength(2));
      expect(rig.surfaces.last.observedBoundary, 18);
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(rig.surfaces.last.draft, isEmpty);
      expect(rig.published, hasLength(2));
      expect(rig.published.last.expectedBoundary, 18);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a rejected final publish never opens the page and stays recoverable', (
      tester,
    ) async {
      final rig = await _WiringRig.create(target: _target(boundary: 12));
      addTearDown(rig.dispose);
      await _pumpRig(tester, rig);
      rig.publishResult = false;
      await rig.entry.enterOfficialUi();
      await pumpFrames(tester, count: 6);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.pageExpectation, isNull);
      expect(rig.entry.errorMessage, '本机资料暂不可用，请稍后重试。');
      expect(rig.published, hasLength(1));
      expect(rig.surfaces, isEmpty, reason: 'no page mounted before publish');

      rig.publishResult = true;
      await _enterReady(tester, rig);
      expect(rig.entry.overlayVisible, isTrue);
      expect(rig.surfaces, hasLength(1));
      expect(rig.entry.controller.state.phase, OfficialWebPhase.ready);
      expect(tester.takeException(), isNull);
    });
  });

  group('G2 controller sameView fence', () {
    test('a target/sessionGeneration change on the same identity discards the old surface, clears storage and ignores old callbacks', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.reachReady(
        expectation: exp(
          sessionId: 's1',
          sessionGeneration: 1,
          expectedBoundary: 3,
        ),
        actualSessionId: 's1',
        sessionGeneration: 1,
        observedBoundary: 3,
      );
      expect(h.state.phase, OfficialWebPhase.ready);
      final FakeSurface oldSurface = h.surface!;
      final int clearsBefore = oldSurface.clearStorageCount;
      final String oldRequestId = h.state.expectation.requestId;
      final int oldPageGeneration = h.state.expectation.pageGeneration;

      // Same identity, new session + generation (rebuild): fresh view.
      await h.openWith(
        exp(sessionId: 's2', sessionGeneration: 2, expectedBoundary: 3),
      );
      expect(oldSurface.clearStorageCount, clearsBefore + 1);
      expect(oldSurface.disposeCount, 1);
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.expectation.sessionId, 's2');
      expect(h.state.expectation.sessionGeneration, 2);

      final FakeSurface newSurface = h.attach();
      await pumpEventQueue();
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      // A stale callback from the old page/request is ignored.
      newSurface.bridge('JingyuOfficialWebState', <String, Object?>{
        'kind': 'state',
        'requestId': oldRequestId,
        'pageGeneration': oldPageGeneration,
        'actualSessionId': 's2',
        'sessionGeneration': 2,
        'workspaceReady': true,
        'historyReady': true,
        'observedBoundary': 3,
      });
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.locating);
      // The old surface's callbacks never reach the controller either.
      oldSurface.bridge('JingyuOfficialWebState', <String, Object?>{
        'kind': 'state',
        'requestId': h.state.expectation.requestId,
        'pageGeneration': h.state.expectation.pageGeneration,
        'actualSessionId': 's2',
        'sessionGeneration': 2,
        'workspaceReady': true,
        'historyReady': true,
        'observedBoundary': 3,
      });
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.locating);

      await h.sendCaps(openSession: true);
      await h.sendState(
        actualSessionId: 's2',
        sessionGeneration: 2,
        observedBoundary: 3,
      );
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.sessionGeneration, 2);
      expect(newSurface.clearStorageCount, greaterThanOrEqualTo(1),
          reason: 'the fresh surface is cleaned before loading');
      expect(newSurface.loads, hasLength(1));
    });

    test('a boundary-only change on the same session/generation also clears the old storage before reloading', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.reachReady(
        expectation: exp(
          sessionId: 's1',
          sessionGeneration: 1,
          expectedBoundary: 3,
        ),
        actualSessionId: 's1',
        sessionGeneration: 1,
        observedBoundary: 3,
      );
      final FakeSurface oldSurface = h.surface!;
      final int clearsBefore = oldSurface.clearStorageCount;
      await h.openWith(
        exp(sessionId: 's1', sessionGeneration: 1, expectedBoundary: 5),
      );
      expect(oldSurface.clearStorageCount, clearsBefore + 1);
      expect(oldSurface.disposeCount, 1);
      final FakeSurface newSurface = h.attach();
      await pumpEventQueue();
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: true);
      await h.sendState(
        actualSessionId: 's1',
        sessionGeneration: 1,
        observedBoundary: 5,
      );
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.expectedBoundary, 5);
      expect(newSurface.loads, hasLength(1));
    });
  });
}
