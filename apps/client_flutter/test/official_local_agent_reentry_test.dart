import 'dart:async';

import 'package:client_flutter/features/official_agent/official_agent_host.dart';
import 'package:client_flutter/features/official_agent/official_local_agent_screen.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_standalone_home_controller_test.dart'
    show sendStandaloneEvidence, standaloneExpectation, standaloneHarness;
import 'official_standalone_home_entry_test.dart'
    show localModel, standaloneStatus;
import 'official_web_controller_test.dart' show FakeSurface, Harness;
import 'official_web_entry_test.dart' show EntryRig;
import 'official_web_screen_test.dart'
    show
        FakeOfficialRuntime,
        FakeSurfaceHost,
        fakeRuntimeStatus,
        pumpUntilPhase;

// The shared controller harness deliberately polls every five seconds.
// Cold boot exercises the production cadence, including its first tick.
const _bootTimings = OfficialWebTimings();

Harness _coldBootHarness() {
  final h = Harness(
    status: standaloneStatus(account: 'acc-1'),
    timings: _bootTimings,
  );
  addTearDown(h.dispose);
  return h;
}

void main() {
  test('a mounted local document can finish boot before Android PageFinished', () async {
    final h = _coldBootHarness();
    await h.openWith(standaloneExpectation());
    final surface = h.surface!;
    final exp = h.state.expectation;
    void signal({String? requestId}) {
      surface.bridge('JingyuOfficialWebState', {
        'kind': 'standaloneDocument',
        'requestId': requestId ?? exp.requestId,
        'pageGeneration': exp.pageGeneration,
      });
    }

    signal(); // No native navigation yet.
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loading);
    surface.pageStarted(uri: Uri.parse('https://example.org/'));
    await pumpEventQueue();
    signal();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loading);
    surface.pageStarted();
    await pumpEventQueue();
    await h.scheduler.advance(_bootTimings.statePollInterval);
    final probe = surface.scripts.singleWhere(
      (script) => script.contains("kind: 'standaloneDocument'"),
    );
    expect(probe, contains('url.origin !=='));
    expect(probe, contains("url.searchParams.has('token')"));
    expect(probe, contains('data-conversation-content'));
    expect(probe, isNot(contains('current-test-launch-token')));
    expect(probe, isNot(contains('__dshAppOpen')));
    signal(requestId: 'stale-request');
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loading);
    signal();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.locating);
    expect(h.state.inputAllowed, isFalse);
    await sendStandaloneEvidence(h, interactive: false);
    expect(h.state.masked, isTrue);
    await sendStandaloneEvidence(h);
    expect(h.state.phase, OfficialWebPhase.ready);
    surface.pageFinished();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.ready);
    expect(surface.loads, hasLength(1));
    expect(surface.goBridgeScripts, isEmpty);
  });

  test('a required document clear precedes the cold boot probe', () async {
    final h = _coldBootHarness();
    final surface = h.surface!..needsDocumentClearTimes = 1;
    await h.openWith(standaloneExpectation());
    expect(surface.clearStorageCount, 1);
    final exp = h.state.expectation;
    void signal() => surface.bridge('JingyuOfficialWebState', {
      'kind': 'standaloneDocument',
      'requestId': exp.requestId,
      'pageGeneration': exp.pageGeneration,
    });
    surface.pageStarted();
    await pumpEventQueue();
    await h.scheduler.advance(_bootTimings.statePollInterval);
    expect(surface.scripts, isEmpty);
    signal();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loading);
    expect(surface.reloadCount, 0);

    // The native clear expires the origin cookie too. A bare reload on the
    // redirected page would now be anonymous, so relaunch the same origin.
    final release = surface.clearGate = Completer<void>();
    await h.pageFinished();
    await h.scheduler.advance(const Duration(seconds: 2));
    // A repeated finish must not allow an uncleared document to be probed.
    await h.pageFinished();
    signal();
    await pumpEventQueue();
    expect(surface.clearStorageCount, 2);
    expect(surface.loads, hasLength(1));
    expect(surface.scripts, isEmpty);
    expect(h.state.masked, isTrue);
    expect(h.state.phase, OfficialWebPhase.loading);
    release.complete();
    await pumpEventQueue();
    expect(surface.reloadCount, 0);
    expect(surface.loads, hasLength(2));
    expect(surface.loads.last, surface.loads.first);
    expect(surface.loads.last.queryParameters.containsKey('token'), isTrue);
    // A stale finish from the just-cleared page cannot prove the new load.
    await h.pageFinished();
    expect(h.state.phase, OfficialWebPhase.loading);
    signal();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loading);
    surface.pageStarted();
    await pumpEventQueue();
    await h.scheduler.advance(_bootTimings.statePollInterval);
    expect(surface.scripts.single, contains("kind: 'standaloneDocument'"));
    signal();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.locating);
    expect(h.state.masked, isTrue);
    await sendStandaloneEvidence(h);
    expect(h.state.phase, OfficialWebPhase.ready);
    expect(surface.reloadCount, 0);
    expect(surface.loads, hasLength(2));
  });

  test('failed local document cleanup stays masked through duplicate callbacks', () async {
    final h = _coldBootHarness();
    final surface = h.surface!..needsDocumentClearTimes = 1;
    await h.openWith(standaloneExpectation());
    surface.pageStarted();
    final release = surface.clearGate = Completer<void>();
    await h.pageFinished();
    await h.pageFinished();
    await sendStandaloneEvidence(h);
    expect(h.state.inputAllowed, isFalse);
    surface.failClear = true;
    release.complete();
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.loadFailed);
    expect(h.state.masked, isTrue);
    expect(surface.loads, hasLength(1));
    expect(surface.scripts, isEmpty);
    expect(surface.clearStorageCount, 2);
  });

  test('an unfinished document clear stays required after timeout and retry', () async {
    final h = _coldBootHarness();
    final surface = h.surface!..needsDocumentClearTimes = 1;
    await h.openWith(standaloneExpectation());
    surface.pageStarted();
    final release = surface.clearGate = Completer<void>();
    await h.pageFinished();
    await h.scheduler.advance(_bootTimings.standalonePageLoadTimeout);
    final timedOut = h.state.phase;
    release.complete();
    await pumpEventQueue();
    expect(timedOut, OfficialWebPhase.loadFailed);
    expect(surface.loads, hasLength(1));
    expect(surface.scripts, isEmpty);
    await h.controller.retry();
    await pumpEventQueue();
    expect(surface.clearStorageCount, 3);
    expect(surface.loads, hasLength(2));
    expect(h.state.phase, OfficialWebPhase.loading);
    expect(h.state.masked, isTrue);
  });

  test('a late document cleanup result never relaunches a closed view', () async {
    final h = _coldBootHarness();
    final surface = h.surface!..needsDocumentClearTimes = 1;
    await h.openWith(standaloneExpectation());
    surface.pageStarted();
    final release = surface.clearGate = Completer<void>();
    await h.pageFinished();
    final closing = h.controller.close();
    release.complete();
    await closing;
    await pumpEventQueue();
    expect(h.state.phase, OfficialWebPhase.closed);
    expect(surface.loads, hasLength(1));
    expect(surface.reloadCount, 0);
    expect(surface.scripts, isEmpty);
  });

  test('a slow first local document can become ready without a second load', () async {
    final h = _coldBootHarness();
    await h.openWith(standaloneExpectation());
    final surface = h.surface!;
    surface.pageStarted();
    await pumpEventQueue();
    await h.scheduler.advance(const Duration(seconds: 25));
    expect(h.state.phase, OfficialWebPhase.loading);
    expect(h.state.inputAllowed, isFalse);
    await h.pageFinished();
    expect(h.state.phase, OfficialWebPhase.locating);
    expect(h.state.masked, isTrue);
    await sendStandaloneEvidence(h);
    expect(h.state.phase, OfficialWebPhase.ready);
    expect(surface.loads, hasLength(1));
    expect(surface.reloadCount, 0);
  });

  test('local boot probe stops on 401 and does not invent readiness on timeout', () async {
    for (final unauthorized in [true, false]) {
      final h = standaloneHarness();
      await h.openWith(standaloneExpectation());
      final surface = h.surface!;
      surface.pageStarted();
      await pumpEventQueue();
      if (unauthorized) {
        surface.pageFailed('http_401', description: 'HTTP 401');
        await pumpEventQueue();
      } else {
        await h.scheduler.advance(const Duration(seconds: 59));
        expect(h.state.phase, OfficialWebPhase.loading);
        expect(h.state.inputAllowed, isFalse);
        await h.scheduler.advance(const Duration(seconds: 1));
      }
      final exp = h.state.expectation;
      surface.bridge('JingyuOfficialWebState', {
        'kind': 'standaloneDocument',
        'requestId': exp.requestId,
        'pageGeneration': exp.pageGeneration,
      });
      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.inputAllowed, isFalse);
    }
  });

  testWidgets(
    'local screen keeps the same WebView and draft across repeated returns',
    (tester) async {
      final rig = EntryRig(model: localModel(), seedInitialStatus: false);
      rig.runtime.emit(standaloneStatus());
      final host = OfficialAgentHost.injected(rig.model, rig.entry);
      addTearDown(rig.runtime.close);
      await tester.pumpWidget(
        MaterialApp(home: OfficialLocalAgentScreen(host: host)),
      );
      await tester.pumpAndSettle();
      final open = find.byKey(OfficialLocalAgentScreen.openKey);
      await tester.ensureVisible(open);
      await tester.tap(open);
      await pumpUntilPhase(
        tester,
        rig.entry.controller,
        OfficialWebPhase.ready,
      );
      await tester.pumpAndSettle();
      final first = rig.surface..draft = '未发出的草稿';
      final initialRequest = first.requestId;
      for (var i = 0; i < 3; ++i) {
        if (i == 1) {
          first.backOutcome = OfficialWebBackOutcome.webLayerClosed;
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(rig.entry.overlayVisible, isTrue);
          first.backOutcome = OfficialWebBackOutcome.unhandled;
          await tester.binding.handlePopRoute();
        } else {
          await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
        }
        await tester.pumpAndSettle();
        expect(rig.entry.pageReturned, isTrue);
        expect(find.byType(FakeSurfaceHost), findsNothing);
        expect(
          find.byType(FakeSurfaceHost, skipOffstage: false),
          findsOneWidget,
        );
        await tester.ensureVisible(open);
        await tester.tap(open);
        await pumpUntilPhase(
          tester,
          rig.entry.controller,
          OfficialWebPhase.ready,
        );
        await tester.pumpAndSettle();
        expect(rig.surfaces, hasLength(1));
        expect(first.draft, '未发出的草稿');
        expect(first.requestId, isNot(initialRequest));
        expect(first.loads, hasLength(1));
        expect(first.disposes, 0);
        expect(first.resumes, i + 1);
        expect(rig.runtime.leaveCalls, i + 1);
      }
      expect(rig.runtime.setEnabledCalls, isEmpty);
      await rig.entry.close();
      await tester.pumpAndSettle();
      expect(first.disposes, 1);
      expect(find.byType(FakeSurfaceHost, skipOffstage: false), findsNothing);
      expect(rig.runtime.setEnabledCalls.single.desired, isFalse);
    },
  );

  test(
    'a stopped run cannot block or overwrite the next session lookup',
    () async {
      final pending = <Completer<OfficialUiSessionTarget?>>[];
      final rig = EntryRig(
        sessionTargetResolver: (_) {
          final request = Completer<OfficialUiSessionTarget?>();
          pending.add(request);
          return request.future;
        },
      );
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      await rig.entry.setEnabled(true);
      await pumpEventQueue();
      expect(pending, hasLength(1));
      await rig.entry.close();
      await rig.entry.setEnabled(true);
      await pumpEventQueue();
      expect(pending, hasLength(2));
      pending.first.complete(null);
      await pumpEventQueue();
      expect(rig.entry.errorMessage, isNull);
      pending.last.complete(
        const OfficialUiSessionTarget(sessionId: 'next', sessionGeneration: 1),
      );
      await pumpEventQueue();
      expect(rig.runtime.openTargets, ['session:next']);
      expect(rig.entry.pageExpectation?.runtimeGeneration, 5);
    },
  );

  test('rapid toggles cannot race the final refresh of an enable', () async {
    final runtime = _DelayedRefreshRuntime();
    final rig = EntryRig(
      model: localModel(),
      runtime: runtime,
      seedInitialStatus: false,
    );
    addTearDown(() async {
      rig.dispose();
      await runtime.close();
    });
    final owner = rig.model.officialOwnerAccountId!;
    runtime.emit(fakeRuntimeStatus(account: owner));
    await rig.entry.initialize();
    final refresh = Completer<OfficialRuntimeStatus>();
    runtime.gate = refresh;
    final enable = rig.entry.setEnabled(true);
    await pumpEventQueue();
    expect(rig.entry.busy, isTrue);
    expect(rig.entry.canToggle, isFalse);
    await rig.entry.setEnabled(true);
    await rig.entry.setEnabled(false);
    await rig.entry.retryStop();
    expect(runtime.setEnabledCalls, hasLength(1));
    expect(runtime.retryStopCalls, 0);
    runtime.gate = null;
    refresh.complete(runtime.lastStatus!);
    await enable;
    expect(rig.entry.busy, isFalse);
    await rig.entry.close();
    expect(runtime.setEnabledCalls.map((call) => call.desired), [true, false]);
    expect(rig.entry.enabled, isFalse);
  });

  test(
    'return during initial navigation never reuses an unfinished document',
    () async {
      final h = standaloneHarness();
      await h.openWith(standaloneExpectation());
      final first = h.surface!;
      expect(h.state.phase, OfficialWebPhase.loading);
      await h.controller.returnToJingyan();
      // A PageFinished that arrived offstage was never verified.
      first.pageFinished();
      await pumpEventQueue();
      await h.controller.reenter();
      expect(first.disposeCount, 1);
      expect(first.resumeCount, 0);
      expect(h.state.masked, isTrue);
      expect(h.state.phase, OfficialWebPhase.opening);
      final next = h.attach();
      await pumpEventQueue();
      expect(next.loads, hasLength(1));
      await h.pageFinished();
      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.runtime.setEnabledCalls, isEmpty);
    },
  );

  test('late pause and system back cannot leave a newer open', () async {
    final h = Harness(
      attachBefore: false,
      status: standaloneStatus(account: 'acc-1'),
    );
    addTearDown(h.dispose);
    final first = _DelayedSurface();
    h.attach(first);
    await h.openWith(standaloneExpectation());
    await h.pageFinished();
    await sendStandaloneEvidence(h);
    final oldBack = h.controller.handleSystemBack();
    final oldReturn = h.controller.returnToJingyan();
    expect(h.state.phase, OfficialWebPhase.returned);
    await h.controller.reenter();
    expect(h.state.phase, OfficialWebPhase.locating);
    expect(first.stateProbes, isEmpty);
    await sendStandaloneEvidence(h);
    first.paused.complete();
    first.back.complete(OfficialWebBackOutcome.unhandled);
    await oldReturn;
    expect(await oldBack, isTrue);
    expect(h.state.phase, OfficialWebPhase.ready);
    expect(h.runtime.leaveCount, 0);
    expect(first.loads, hasLength(1));
  });
}

class _DelayedSurface extends FakeSurface {
  final paused = Completer<void>();
  final back = Completer<OfficialWebBackOutcome>();

  @override
  Future<void> pause() => paused.future;

  @override
  Future<OfficialWebBackOutcome> handleSystemBack() => back.future;
}

class _DelayedRefreshRuntime extends FakeOfficialRuntime {
  Completer<OfficialRuntimeStatus>? gate;

  @override
  Future<OfficialRuntimeStatus> refresh() => gate?.future ?? super.refresh();
}
