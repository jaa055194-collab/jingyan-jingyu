import 'dart:async';
import 'dart:io';

import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_android_view.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// R3/G2 real Android WebView integration test.
///
/// Drives the real `OfficialWebController` + `OfficialWebScreen` +
/// `OfficialWebAndroidView` (the `jingyu/official_web_view` platform view) on a
/// device/emulator against a **test-only local HTML fixture**
/// (`assets/testing/official_web_fixture.html`) served on loopback. The
/// fixture emulates the trusted client extension contract (`openSession`,
/// `state`, `JingyuOfficialWebState`), delayed history readiness, wrong /
/// missing / hanging targets, the Go bridge fallback and the scheduled
/// back layer. It is not the official DSH page and does not prove real DSH
/// session/persona/history integration (recorded as pending for the private
/// integration units).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late EvidenceFixtureServer server;
  late String fixtureHtml;

  setUpAll(() async {
    fixtureHtml = await rootBundle.loadString(
      'assets/testing/official_web_fixture.html',
    );
  });

  setUp(() async {
    server = await EvidenceFixtureServer.start(fixtureHtml);
  });

  tearDown(() async {
    await server.close();
  });

  OfficialUiExpectation expectation({
    String target = 'session-target',
    int expectedBoundary = 3,
    int? sessionGeneration = 1,
  }) => OfficialUiExpectation(
    accountId: 'acct-1',
    aiId: 'ai-1',
    aiName: '小鲸',
    authGeneration: 1,
    sessionId: target,
    sessionGeneration: sessionGeneration,
    expectedBoundary: expectedBoundary,
  );

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() predicate, {
    Duration timeout = const Duration(seconds: 25),
    String? reason,
    void Function()? onTick,
  }) async {
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      await tester.pump(const Duration(milliseconds: 100));
      onTick?.call();
      if (predicate()) return;
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    fail(
      'timed out waiting for ${reason ?? 'condition'}; '
      'phase=${lastController?.state.phase.name} '
      'retry=${lastController?.state.retryReason?.name} '
      'masked=${lastController?.state.masked} '
      'expectation=${lastController?.state.expectation} '
      'events=${server.events.map((e) => e['event']).toList()}\n'
      'LOG:\n${(lastLog ?? const <String>[]).join('\n')}',
    );
  }

  Future<OfficialWebController> openShell(
    WidgetTester tester,
    EvidenceFixtureRuntime runtime, {
    required OfficialUiExpectation expectation,
    OfficialWebTimings timings = const OfficialWebTimings(),
  }) async {
    final controller = OfficialWebController(
      runtime: runtime,
      timings: timings,
    );
    lastController = controller;
    final List<String> log = <String>[];
    lastLog = log;
    addTearDown(() async {
      if (!controller.isDisposed) await controller.dispose();
      await runtime.close();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: _ShellHarness(controller: controller, log: log),
      ),
    );
    await tester.pump();
    unawaited(controller.open(expectation));
    return controller;
  }

  testWidgets(
    'real WebView: open → mask → openSession → delayed history → reveal; '
    'AI name; one-tap return; re-enter keeps page and draft; layered back; close',
    (tester) async {
      final runtime = EvidenceFixtureRuntime(
        baseUrl: server.baseUrl,
        launchToken: 'launch-token-1',
      )..setRunning();
      final exp = expectation();
      final controller = await openShell(
        tester,
        runtime,
        expectation: exp,
      );

      var sawMaskedBeforeReady = false;
      var revealedBeforeReady = false;
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.ready,
        reason: 'ready after delayed history',
        onTick: () {
          if (controller.state.phase != OfficialWebPhase.ready) {
            if (controller.state.masked) sawMaskedBeforeReady = true;
            if (controller.state.inputAllowed) revealedBeforeReady = true;
          }
        },
      );
      expect(sawMaskedBeforeReady, isTrue, reason: 'mask must cover the load');
      expect(revealedBeforeReady, isFalse, reason: 'never reveal before ready');
      // Let the mask's short fade-out finish before asserting it is gone.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);

      // The top bar always carries the bound AI name and the one-tap return.
      await tester.pump();
      final aiText = tester.widget<Text>(
        find.byKey(OfficialWebKeys.aiName),
      );
      expect(aiText.data, '小鲸');
      expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
      expect(find.text('Agent 运行中'), findsOneWidget);

      // Launch URL had the token; the page cleaned the token from its location.
      expect(server.htmlLoads, 1);
      expect(server.events.any((e) => e['tokenSeen'] == 'true'), isTrue);
      expect(
        controller.state.errorDetail ?? '',
        isNot(contains('launch-token-1')),
      );

      // The trusted extension was the one locator; nothing typed or sent.
      final openEvents = server.events
          .where((e) => e['event'] == 'openSession')
          .toList();
      expect(openEvents, isNotEmpty);
      expect(openEvents.every((e) => e['target'] == 'session-target'), isTrue);
      expect(openEvents.every((e) => (e['requestId'] ?? '').isNotEmpty), isTrue);
      expect(server.goBridgeOpens, 0);
      expect(server.userInputEvents, 0);
      expect(server.userSubmitEvents, 0);

      // The live location is the clean root page: the launch token was removed
      // in place (replaceState) after authentication, without another load.
      final int firstOpen = server.events.indexWhere(
        (e) => e['event'] == 'openSession',
      );
      expect(firstOpen, greaterThanOrEqualTo(0));
      final afterLocate = server.events.sublist(firstOpen);
      expect(afterLocate, isNotEmpty);
      expect(
        afterLocate.every((e) => e['tokenNow'] == 'false'),
        isTrue,
        reason: 'launch token must not stay in the location',
      );
      expect(
        afterLocate.every((e) => (e['path'] ?? '/') == '/'),
        isTrue,
        reason: 'official root page',
      );
      expect(server.htmlLoads, 1);

      // A draft typed inside the page survives return and re-entry.
      await controller.surface!.evaluate(
        'window.__draftMarker = "草稿-abc";',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // One-tap "返回鲸言": overlay hidden, engine keeps running, page paused.
      await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.returned,
        reason: 'returned to jingyan',
      );
      expect(runtime.leaveCalls, 1);
      expect(runtime.phase, OfficialRuntimePhase.running);
      expect(server.htmlLoads, 1);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(OfficialWebKeys.screen), findsNothing);
      // The surface stays alive offstage (draft/state preserved).
      expect(controller.surface, isNotNull);

      // Re-enter: masked until the still-live page proves the pinned target
      // again; no reload, draft intact.
      unawaited(controller.reenter());
      await tester.pump(const Duration(milliseconds: 50));
      expect(controller.state.masked || controller.state.phase == OfficialWebPhase.ready, isTrue);
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.ready,
        reason: 'ready after re-entry',
      );
      expect(server.htmlLoads, 1, reason: 're-entry must not reload the page');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        server.events.any((e) => e['event'] == 'requestState' && e['draft'] == '草稿-abc'),
        isTrue,
        reason: 'the in-page draft must survive return/re-entry',
      );
      expect(server.userInputEvents, 0);

      // System back layering: an in-page modal consumes the first back.
      await controller.surface!.evaluate('window.__fixture.openModal();');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final firstBack = await controller.handleSystemBack();
      expect(firstBack, isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.state.phase, OfficialWebPhase.ready);
      expect(server.events.any((e) => e['event'] == 'backClosedModal'), isTrue);
      // The next back, with nothing in the page left, returns to jingyan.
      final secondBack = await controller.handleSystemBack();
      expect(secondBack, isTrue);
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.returned,
        reason: 'second back returns to jingyan',
      );
      expect(runtime.leaveCalls, 2);
      expect(runtime.phase, OfficialRuntimePhase.running);

      // Close: overlay removed, page disposed, runtime asked to stop (save
      // progress by default).
      await controller.close();
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.closed,
        reason: 'closed',
      );
      expect(runtime.setEnabledCalls, 1);
      expect(runtime.lastDesired, isFalse);
      expect(runtime.lastCloseMode, OfficialCloseMode.saveProgress);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(OfficialWebKeys.screen), findsNothing);
    },
  );

  testWidgets('real WebView: wrong session / missing target / boundary mismatch / timeout land on retry page', (tester) async {
    final cases = <({String target, OfficialWebRetryReason reason, String token})>[
      (
        target: 'session-wrong',
        reason: OfficialWebRetryReason.targetExpired,
        token: 'launch-token-2',
      ),
      (
        target: 'session-missing',
        reason: OfficialWebRetryReason.targetMissing,
        token: 'launch-token-2',
      ),
      (
        target: 'session-boundary',
        reason: OfficialWebRetryReason.historyMismatch,
        token: 'launch-token-2',
      ),
      (
        target: 'session-hang',
        reason: OfficialWebRetryReason.timeout,
        token: 'launch-token-2',
      ),
    ];

    for (final c in cases) {
      final runtime = EvidenceFixtureRuntime(
        baseUrl: server.baseUrl,
        launchToken: c.token,
      )..setRunning();
      final controller = await openShell(
        tester,
        runtime,
        expectation: expectation(target: c.target, expectedBoundary: 3),
        timings: const OfficialWebTimings(
          pageLoadTimeout: Duration(seconds: 12),
          locateTimeout: Duration(seconds: 3),
          statePollInterval: Duration(milliseconds: 250),
        ),
      );
      await pumpUntil(
        tester,
        () => controller.state.phase == OfficialWebPhase.retry ||
            controller.state.phase == OfficialWebPhase.loadFailed,
        reason: 'retry page for ${c.target}',
      );
      expect(controller.state.phase, OfficialWebPhase.retry, reason: c.target);
      expect(controller.state.retryReason, c.reason, reason: c.target);
      expect(controller.state.inputAllowed, isFalse);
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.byKey(OfficialWebKeys.retryPage),
        findsOneWidget,
        reason: 'retry page visible for ${c.target}',
      );
      expect(find.text('会话暂时无法定位'), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryButton), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryReturn), findsOneWidget);
      // Still nothing typed or sent while locating failed targets.
      expect(server.userInputEvents, 0);
      expect(server.userSubmitEvents, 0);
      await controller.close();
      await tester.pump(const Duration(milliseconds: 100));
    }
  });

  testWidgets('real WebView: retry after a missing target recovers and reveals', (tester) async {
    final runtime = EvidenceFixtureRuntime(
      baseUrl: server.baseUrl,
      launchToken: 'launch-token-3',
    )..setRunning();
    final controller = await openShell(
      tester,
      runtime,
      expectation: expectation(target: 'session-flaky', expectedBoundary: 3),
      timings: const OfficialWebTimings(locateTimeout: Duration(seconds: 4)),
    );
    await pumpUntil(
      tester,
      () => controller.state.phase == OfficialWebPhase.retry,
      reason: 'first attempt flaky target missing',
    );
    expect(controller.state.retryReason, OfficialWebRetryReason.targetMissing);
    expect(find.byKey(OfficialWebKeys.retryButton), findsOneWidget);

    await tester.tap(find.byKey(OfficialWebKeys.retryButton));
    await pumpUntil(
      tester,
      () => controller.state.phase == OfficialWebPhase.ready,
      reason: 'retry recovers',
    );
    expect(controller.state.inputAllowed, isTrue);
    expect(server.htmlLoads, 2, reason: 'retry reloads the page once');
    expect(
      server.events.where((e) => e['event'] == 'flakyAttempt').length,
      2,
    );
    expect(server.userInputEvents, 0);
    await controller.close();
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('real WebView: Go bridge fallback selects a session but without history evidence stays masked and times out to retry', (tester) async {
    final runtime = EvidenceFixtureRuntime(
      baseUrl: server.baseUrl,
      launchToken: 'scn:gobridge',
    )..setRunning();
    final controller = await openShell(
      tester,
      runtime,
      expectation: expectation(target: 'session-go', expectedBoundary: 3),
      timings: const OfficialWebTimings(
        pageLoadTimeout: Duration(seconds: 12),
        locateTimeout: Duration(seconds: 3),
        statePollInterval: Duration(milliseconds: 250),
      ),
    );
    await pumpUntil(
      tester,
      () => controller.state.phase == OfficialWebPhase.retry,
      reason: 'Go bridge without history evidence times out',
    );
    expect(controller.state.retryReason, OfficialWebRetryReason.timeout);
    expect(controller.state.inputAllowed, isFalse);
    expect(server.goBridgeOpens, 1);
    expect(server.trustedExtensionOpens, 0);
    expect(
      server.events.any((e) => e['event'] == 'goBridgeOpen' && e['target'] == 'session-go'),
      isTrue,
    );
    expect(find.byKey(OfficialWebKeys.retryPage), findsOneWidget);
    expect(server.userInputEvents, 0);
    await controller.close();
    await tester.pump(const Duration(milliseconds: 100));
  });
}

OfficialWebController? lastController;
List<String>? lastLog;

class _ShellHarness extends StatelessWidget {
  const _ShellHarness({required this.controller, this.log});

  final OfficialWebController controller;
  final List<String>? log;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (BuildContext context, Widget? _) {
      final List<String>? log = this.log;
      final OfficialWebSurfaceBuilder? builder = log == null
          ? null
          : (BuildContext context, ValueChanged<OfficialWebSurface> created) =>
                OfficialWebAndroidView(
                  onSurfaceCreated: (OfficialWebAndroidSurface inner) =>
                      created(_LoggingOfficialWebSurface(inner, log)),
                );
      return Offstage(
        offstage: !controller.state.overlayVisible,
        child: OfficialWebScreen(
          controller: controller,
          surfaceBuilder: builder,
        ),
      );
    },
  );
}

/// Records what the shell actually asked of / received from the real WebView.
class _LoggingOfficialWebSurface implements OfficialWebSurface {
  _LoggingOfficialWebSurface(this._inner, this._log) {
    _subscription = _inner.events.listen((OfficialWebSurfaceEvent event) {
      _log.add('event ${_describe(event)}');
      if (!_events.isClosed) _events.add(event);
    });
  }

  final OfficialWebAndroidSurface _inner;
  final List<String> _log;
  final StreamController<OfficialWebSurfaceEvent> _events =
      StreamController<OfficialWebSurfaceEvent>();
  late final StreamSubscription<OfficialWebSurfaceEvent> _subscription;

  @override
  Stream<OfficialWebSurfaceEvent> get events => _events.stream;

  @override
  Future<void> load(Uri launchUri) {
    _log.add('load ${OfficialUiUrl.redact(launchUri)}');
    return _inner.load(launchUri);
  }

  @override
  Future<void> reload() {
    _log.add('reload');
    return _inner.reload();
  }

  @override
  Future<void> evaluate(String javaScript) {
    final String flat = javaScript.replaceAll(RegExp(r'\s+'), ' ').trim();
    _log.add('evaluate ${flat.substring(0, flat.length < 60 ? flat.length : 60)}');
    return _inner.evaluate(javaScript);
  }

  @override
  Future<void> pause() {
    _log.add('pause');
    return _inner.pause();
  }

  @override
  Future<void> resume() {
    _log.add('resume');
    return _inner.resume();
  }

  @override
  Future<bool> clearStorage() {
    _log.add('clearStorage');
    return _inner.clearStorage();
  }

  @override
  Future<OfficialWebBackOutcome> handleSystemBack() async {
    final OfficialWebBackOutcome outcome = await _inner.handleSystemBack();
    _log.add('back $outcome');
    return outcome;
  }

  @override
  Future<void> dispose() async {
    _log.add('dispose');
    await _subscription.cancel();
    await _inner.dispose();
    if (!_events.isClosed) await _events.close();
  }

  static String _describe(OfficialWebSurfaceEvent event) => switch (event) {
    OfficialWebPageStarted(:final uri) => 'pageStarted ${OfficialUiUrl.redact(uri)}',
    OfficialWebPageFinished(:final uri) =>
      'pageFinished ${OfficialUiUrl.redact(uri)} token=${OfficialUiUrl.carriesLaunchToken(uri)}',
    OfficialWebPageFailed(:final code, :final description) =>
      'pageFailed $code $description',
    OfficialWebSurfaceBridgeMessage(:final channel, :final raw) =>
      'bridge $channel $raw',
    OfficialWebRendererGone(:final crashed) => 'rendererGone crashed=$crashed',
    OfficialWebNavigationBlocked(:final redactedTarget) =>
      'navigationBlocked $redactedTarget',
  };
}

class EvidenceFixtureRuntime implements OfficialWebRuntime {
  EvidenceFixtureRuntime({required this.baseUrl, required this.launchToken});

  final String baseUrl;
  String launchToken;
  final StreamController<OfficialRuntimeStatus> _statuses =
      StreamController<OfficialRuntimeStatus>.broadcast();

  OfficialRuntimeStatus? _status;
  int openCalls = 0;
  int leaveCalls = 0;
  int setEnabledCalls = 0;
  String? lastTarget;
  bool? lastDesired;
  OfficialCloseMode? lastCloseMode;

  OfficialRuntimePhase get phase => _status!.phase;

  void setRunning() {
    _status = OfficialRuntimeStatus(
      phase: OfficialRuntimePhase.running,
      desiredEnabled: true,
      account: 'acct-1',
      generation: 1,
      activeGeneration: 1,
      installedVersion: 'fixture-runtime',
      baseUrl: baseUrl,
      launchToken: launchToken,
      pageOpen: false,
      pageTarget: null,
      error: null,
      exitEvidence: null,
      stopTimedOut: false,
      installProgress: null,
      runningTasks: 0,
      pendingApprovals: 0,
      queuedTasks: 0,
      updatedAtMs: 1,
    );
    if (!_statuses.isClosed) _statuses.add(_status!);
  }

  @override
  OfficialRuntimeStatus? get lastStatus => _status;

  @override
  Stream<OfficialRuntimeStatus> get statuses => _statuses.stream;

  @override
  Future<OfficialRuntimeStatus> refresh() async => _status!;

  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) async {
    openCalls++;
    lastTarget = target;
    if (_status?.phase != OfficialRuntimePhase.running) {
      return const OpenUiReceipt(open: false);
    }
    return const OpenUiReceipt(open: true);
  }

  @override
  Future<LeaveUiReceipt> leaveOfficialUi() async {
    leaveCalls++;
    return const LeaveUiReceipt(open: false);
  }

  @override
  Future<ServiceReceipt> setEnabled(
    bool desired,
    String account, {
    OfficialCloseMode closeMode = OfficialCloseMode.saveProgress,
  }) async {
    setEnabledCalls++;
    lastDesired = desired;
    lastCloseMode = closeMode;
    final previous = _status!;
    _status = OfficialRuntimeStatus(
      phase: desired ? OfficialRuntimePhase.running : OfficialRuntimePhase.off,
      desiredEnabled: desired,
      account: account,
      generation: previous.generation,
      activeGeneration: desired ? previous.activeGeneration : null,
      installedVersion: previous.installedVersion,
      baseUrl: desired ? baseUrl : null,
      launchToken: desired ? launchToken : null,
      pageOpen: false,
      pageTarget: null,
      error: null,
      exitEvidence: null,
      stopTimedOut: false,
      installProgress: null,
      runningTasks: 0,
      pendingApprovals: 0,
      queuedTasks: 0,
      updatedAtMs: previous.updatedAtMs + 1,
    );
    if (!_statuses.isClosed) _statuses.add(_status!);
    return ServiceReceipt(generation: previous.generation, enabled: desired);
  }

  @override
  Future<ServiceReceipt> retryStop() async =>
      ServiceReceipt(generation: _status?.generation ?? 1, enabled: false);

  Future<void> close() => _statuses.close();
}

class EvidenceFixtureServer {
  EvidenceFixtureServer._(this._server, this.html);

  final HttpServer _server;
  final String html;
  final List<Map<String, String>> events = <Map<String, String>>[];
  int htmlLoads = 0;

  String get baseUrl => 'http://127.0.0.1:${_server.port}/';

  int get userInputEvents =>
      events.fold<int>(0, (sum, e) => sum + int.parse(e['input'] ?? '0'));
  int get userSubmitEvents =>
      events.fold<int>(0, (sum, e) => sum + int.parse(e['submit'] ?? '0'));
  int get goBridgeOpens =>
      events.where((e) => e['event'] == 'goBridgeOpen').length;
  int get trustedExtensionOpens =>
      events.where((e) => e['event'] == 'openSession').length;

  static Future<EvidenceFixtureServer> start(String html) async {
    final socket = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = EvidenceFixtureServer._(socket, html);
    socket.listen((HttpRequest request) async {
      try {
        final path = request.uri.path;
        if (path == '/__fixture') {
          server.events.add(Map<String, String>.from(request.uri.queryParameters));
          request.response.statusCode = 204;
          await request.response.close();
          return;
        }
        if (path == '/' || path == '/index.html') {
          server.htmlLoads++;
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.html;
          request.response.write(html);
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      } catch (_) {
        // The harness may close the socket while a beacon is in flight.
      }
    });
    return server;
  }

  Future<void> close() => _server.close(force: true);
}
