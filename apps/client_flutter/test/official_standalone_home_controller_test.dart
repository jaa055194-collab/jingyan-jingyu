import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'official_standalone_home_entry_test.dart' show standaloneStatus;
import 'official_web_controller_test.dart' show Harness;

OfficialUiExpectation standaloneExpectation() => const OfficialUiExpectation(
  accountId: 'acc-1',
  aiId: '',
  aiName: '本机 DSH',
  entryMode: OfficialWebEntryMode.standaloneHome,
);

Harness standaloneHarness() {
  final h = Harness(
    status: standaloneStatus(
      account: 'acc-1',
      generation: 1,
      activeGeneration: 1,
    ),
  );
  addTearDown(h.dispose);
  return h;
}

Future<void> sendStandaloneEvidence(
  Harness h, {
  bool pageLoaded = true,
  bool interactive = true,
  bool tokenCleared = true,
}) async {
  final current = h.state.expectation;
  h.surface!.bridge('JingyuOfficialWebState', <String, Object?>{
    'kind': 'standaloneHome',
    'requestId': current.requestId,
    'pageGeneration': current.pageGeneration,
    'pageLoaded': pageLoaded,
    'interactive': interactive,
    'tokenCleared': tokenCleared,
  });
  await pumpEventQueue();
}

void main() {
  group('standalone home readiness', () {
    test('real same-origin page evidence reveals without session locate or host bridge capabilities', () async {
      // Break caught: requiring openSession/goBridge or the host identity gate
      // recreates the unavailable private-driver path; accepting those bridges
      // as standalone proof would fabricate success.
      final h = standaloneHarness();
      await h.openWith(standaloneExpectation());
      expect(h.runtime.openTargets, <String?>[null]);
      expect(
        h.surface!.loads.single.queryParameters['token'],
        'current-test-launch-token',
      );

      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);
      expect(h.surface!.cleanUrlScripts, hasLength(1));
      expect(h.surface!.capabilityProbes, isEmpty);
      expect(h.surface!.stateProbes, isEmpty);
      expect(
        h.surface!.scripts.any((s) => s.contains("kind: 'standaloneHome'")),
        isTrue,
      );

      await h.sendCaps(openSession: true, goBridge: true);
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.surface!.openSessionScripts, isEmpty);
      expect(h.surface!.goBridgeScripts, isEmpty);

      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.state.inputAllowed, isTrue);
      expect(h.state.expectation.sessionId, isNull);
    });

    test('missing page, interactivity or token cleanup evidence stays masked', () async {
      // Break caught: treating PageFinished alone as ready can expose an error,
      // loader or unauthenticated document.
      final h = standaloneHarness();
      await h.openWith(standaloneExpectation());
      await h.pageFinished();
      await sendStandaloneEvidence(h, pageLoaded: false);
      expect(h.state.phase, OfficialWebPhase.locating);
      await sendStandaloneEvidence(h, interactive: false);
      expect(h.state.phase, OfficialWebPhase.locating);
      await sendStandaloneEvidence(h, tokenCleared: false);
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.inputAllowed, isFalse);
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.masked, isTrue);
    });

    test('HTTP 401 remains rejected and late DOM evidence cannot reveal', () async {
      // Break caught: a page-finished callback after an authentication failure
      // must not turn a wrong token into a fake authenticated session.
      final h = standaloneHarness();
      await h.openWith(standaloneExpectation());
      h.surface!.pageFailed('http_401', description: 'HTTP 401');
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.inputAllowed, isFalse);
      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.masked, isTrue);
    });

    test('return and re-enter rerun standalone checks without reload or session pin', () async {
      // Break caught: routing standalone re-entry through host mapping or
      // pinning a local UI session into a fabricated host target breaks reentry.
      final h = standaloneHarness();
      final expectation = standaloneExpectation();
      await h.openWith(expectation);
      await h.pageFinished();
      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.ready);

      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      await h.openWith(expectation);
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.resumeCount, 1);
      expect(h.state.expectation.sessionId, isNull);
      expect(
        h.state.expectation.entryMode,
        OfficialWebEntryMode.standaloneHome,
      );
      expect(h.runtime.openTargets, <String?>[null, null]);
      await sendStandaloneEvidence(h);
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test('capability or isolation revocation immediately masks and clears the old page', () async {
      // Break caught: retaining a proven page after its declaration is revoked
      // leaves stale auth and data visible under a no-longer-isolated instance.
      for (final revoked in <OfficialRuntimeStatus>[
        standaloneStatus(account: 'acc-1', supported: false),
        standaloneStatus(account: 'acc-1', isolated: false),
      ]) {
        final h = standaloneHarness();
        await h.openWith(standaloneExpectation());
        await h.pageFinished();
        await sendStandaloneEvidence(h);
        expect(h.state.phase, OfficialWebPhase.ready);
        final oldSurface = h.surface!;
        h.runtime.emit(revoked);
        await pumpEventQueue();
        expect(h.state.phase, isNot(OfficialWebPhase.ready));
        expect(h.state.inputAllowed, isFalse);
        expect(h.state.masked, isTrue);
        await pumpEventQueue();
        expect(oldSurface.clearStorageCount, greaterThanOrEqualTo(1));
        expect(oldSurface.disposeCount, 1);
        await h.dispose();
      }
    });
  });
}
