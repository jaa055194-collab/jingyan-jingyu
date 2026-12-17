import 'dart:async';

import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

import 'official_web_webview_test.dart'
    show EvidenceFixtureRuntime, EvidenceFixtureServer;

/// R3/G2 device evidence capture (opt-in, emulator only, test-only fixture).
///
/// Drives the real shell over the real Android WebView and holds each state for
/// a few seconds so the host can take `adb exec-out screencap` frames. The page
/// behind the shell is the local HTML fixture, **not** the official DSH page;
/// the frames document the shell chrome, the mask, the retry page, the
/// one-tap return / re-entry and the close, not official session content.
///
/// Run: `flutter test --no-pub integration_test/official_web_evidence_test.dart -d <device>`
/// while the host loop captures frames (see evidence/r3/batch1/G2/README.md).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const hold = Duration(seconds: 5);
  late String html;

  setUpAll(() async {
    html = await rootBundle.loadString(
      'assets/testing/official_web_fixture.html',
    );
  });

  testWidgets('evidence walk-through', (tester) async {
    final server = await EvidenceFixtureServer.start(html);
    final runtime = EvidenceFixtureRuntime(
      baseUrl: server.baseUrl,
      launchToken: '{{SECRET_4v0h1b6k}}',
    )..setRunning();
    final controller = OfficialWebController(runtime: runtime);
    addTearDown(() async {
      if (!controller.isDisposed) await controller.dispose();
      await runtime.close();
      await server.close();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              const _JingyanPlaceholder(),
              ListenableBuilder(
                listenable: controller,
                builder: (BuildContext context, Widget? _) => Offstage(
                  offstage: !controller.state.overlayVisible,
                  child: OfficialWebScreen(controller: controller),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    void mark(String state) {
      // ignore: avoid_print
      print('[EVIDENCE] state=$state time=${DateTime.now().toIso8601String()}');
    }

    Future<void> until(bool Function() predicate, String name) async {
      final sw = Stopwatch()..start();
      while (sw.elapsed < const Duration(seconds: 25)) {
        await tester.pump(const Duration(milliseconds: 100));
        if (predicate()) {
          mark(name);
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      mark('timeout:$name phase=${controller.state.phase.name}');
    }

    Future<void> settle([Duration duration = hold]) async {
      await tester.pump();
      await Future<void>.delayed(duration);
      await tester.pump();
    }

    OfficialUiExpectation expectation(String target) => OfficialUiExpectation(
      accountId: 'acct-1',
      aiId: 'ai-1',
      aiName: '小鲸',
      authGeneration: 1,
      sessionId: target,
      sessionGeneration: 1,
      expectedBoundary: 3,
    );

    // 1) open → mask while locating (history becomes ready only after ~6s)
    unawaited(controller.open(expectation('session-slowready')));
    await until(
      () => controller.state.phase == OfficialWebPhase.locating,
      'locating-mask',
    );
    await settle();
    await until(
      () => controller.state.phase == OfficialWebPhase.ready,
      'ready-revealed',
    );
    await settle();

    // 2) in-page draft, then one-tap return (page stays alive offstage)
    await controller.surface?.evaluate('window.__draftMarker = "草稿-abc";');
    await settle(const Duration(seconds: 1));
    await controller.returnToJingyan();
    await until(
      () => controller.state.phase == OfficialWebPhase.returned,
      'returned-to-jingyan',
    );
    await settle();

    // 3) re-entry (no reload, draft kept)
    unawaited(controller.reenter());
    await until(
      () => controller.state.phase == OfficialWebPhase.ready,
      'reentered-ready',
    );
    await settle();

    // 4) system back layering: in-page modal first, then return
    await controller.surface?.evaluate('window.__fixture.openModal();');
    await settle(const Duration(seconds: 3));
    mark('in-page-modal');
    await controller.handleSystemBack();
    await settle(const Duration(seconds: 2));
    mark('modal-closed-still-ready');
    await controller.handleSystemBack();
    await until(
      () => controller.state.phase == OfficialWebPhase.returned,
      'returned-by-back',
    );
    await settle(const Duration(seconds: 2));

    // 5) a wrong target never reveals: retry page
    unawaited(controller.open(expectation('session-wrong')));
    await until(
      () => controller.state.phase == OfficialWebPhase.retry,
      'retry-page',
    );
    await settle();

    // 6) close removes the overlay and stops the engine
    await controller.close();
    await until(
      () => controller.state.phase == OfficialWebPhase.closed,
      'closed',
    );
    await settle(const Duration(seconds: 3));
  });
}

class _JingyanPlaceholder extends StatelessWidget {
  const _JingyanPlaceholder();

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surface,
    child: Center(
      child: Text(
        '鲸言原页面（测试占位）',
        style: Theme.of(context).textTheme.titleMedium,
      ),
    ),
  );
}
