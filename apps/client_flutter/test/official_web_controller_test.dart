import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_runtime_client.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

const String kBaseUrl = 'http://127.0.0.1:43210';
const String kToken = 'launch-token-1';
const String kToken2 = 'launch-token-2';
const String kBaseUrl2 = 'http://127.0.0.1:50001';

/// Short poll interval is replaced by a long one so timer tests only see the
/// timers they care about; timeouts keep the production defaults.
const OfficialWebTimings kTestTimings = OfficialWebTimings(
  pageLoadTimeout: Duration(seconds: 20),
  locateTimeout: Duration(seconds: 12),
  statePollInterval: Duration(seconds: 5),
);

OfficialRuntimeStatus runtimeStatus({
  OfficialRuntimePhase phase = OfficialRuntimePhase.running,
  String? account = 'acc-1',
  int generation = 1,
  int? activeGeneration = 1,
  String? baseUrl = kBaseUrl,
  String? launchToken = kToken,
  int runningTasks = 0,
  int pendingApprovals = 0,
  int queuedTasks = 0,
  bool stopTimedOut = false,
}) => OfficialRuntimeStatus(
  phase: phase,
  desiredEnabled: phase != OfficialRuntimePhase.off,
  account: account,
  generation: generation,
  activeGeneration: activeGeneration,
  installedVersion: '1.2.3',
  baseUrl: baseUrl,
  launchToken: launchToken,
  pageOpen: false,
  pageTarget: null,
  error: null,
  exitEvidence: null,
  stopTimedOut: stopTimedOut,
  installProgress: null,
  runningTasks: runningTasks,
  pendingApprovals: pendingApprovals,
  queuedTasks: queuedTasks,
  updatedAtMs: generation * 1000,
);

OfficialUiExpectation exp({
  String accountId = 'acc-1',
  String aiId = 'ai-1',
  String aiName = '鲸言助手',
  int authGeneration = 0,
  String? sessionId = 's1',
  int? sessionGeneration,
  int expectedBoundary = 0,
}) => OfficialUiExpectation(
  accountId: accountId,
  aiId: aiId,
  aiName: aiName,
  authGeneration: authGeneration,
  sessionId: sessionId,
  sessionGeneration: sessionGeneration,
  expectedBoundary: expectedBoundary,
);

/// Fake [OfficialWebRuntime] with a synchronous status broadcast so tests are
/// deterministic (the real stream is asynchronous; the controller logic does
/// not depend on delivery timing).
class FakeRuntime implements OfficialWebRuntime {
  FakeRuntime({OfficialRuntimeStatus? status})
    : current = status ?? runtimeStatus();

  OfficialRuntimeStatus current;
  final StreamController<OfficialRuntimeStatus> _statuses =
      StreamController<OfficialRuntimeStatus>.broadcast(sync: true);
  final List<String> calls = <String>[];
  final List<String?> openTargets = <String?>[];
  final List<({bool desired, String account, OfficialCloseMode mode})>
  setEnabledCalls =
      <({bool desired, String account, OfficialCloseMode mode})>[];
  int refreshCount = 0;
  int leaveCount = 0;
  int retryStopCount = 0;
  bool failRefresh = false;
  bool failOpen = false;
  bool? openReceiptOpen;
  Completer<ServiceReceipt>? setEnabledGate;

  @override
  OfficialRuntimeStatus? get lastStatus => current;

  @override
  Stream<OfficialRuntimeStatus> get statuses => _statuses.stream;

  void emit(OfficialRuntimeStatus status) {
    current = status;
    if (!_statuses.isClosed) _statuses.add(status);
  }

  @override
  Future<OfficialRuntimeStatus> refresh() async {
    refreshCount++;
    calls.add('refresh');
    if (failRefresh) {
      throw const OfficialRuntimeException(
        'runtime_unavailable',
        'failed at $kBaseUrl/?token=$kToken',
      );
    }
    final OfficialRuntimeStatus status = current;
    if (!_statuses.isClosed) _statuses.add(status);
    return status;
  }

  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) async {
    calls.add('openOfficialUi');
    openTargets.add(target);
    if (failOpen) {
      throw Exception('open failed at $kBaseUrl/?token=$kToken');
    }
    return OpenUiReceipt(
      open: openReceiptOpen ?? current.phase == OfficialRuntimePhase.running,
    );
  }

  @override
  Future<LeaveUiReceipt> leaveOfficialUi() async {
    calls.add('leaveOfficialUi');
    leaveCount++;
    return const LeaveUiReceipt(open: false);
  }

  @override
  Future<ServiceReceipt> setEnabled(
    bool desired,
    String account, {
    OfficialCloseMode closeMode = OfficialCloseMode.saveProgress,
  }) async {
    calls.add('setEnabled');
    setEnabledCalls.add((desired: desired, account: account, mode: closeMode));
    final Completer<ServiceReceipt>? gate = setEnabledGate;
    if (gate != null) return gate.future;
    return ServiceReceipt(generation: current.generation, enabled: desired);
  }

  @override
  Future<ServiceReceipt> retryStop() async {
    calls.add('retryStop');
    retryStopCount++;
    return ServiceReceipt(generation: current.generation, enabled: true);
  }

  Future<void> close() async {
    if (!_statuses.isClosed) await _statuses.close();
  }
}

/// Manual scheduler: time only moves when the test advances it.
class ManualScheduler implements OfficialWebScheduler {
  int now = 0;
  int _seq = 0;
  final List<_ManualTimer> _timers = <_ManualTimer>[];

  @override
  OfficialWebTimer schedule(Duration delay, void Function() callback) {
    final _ManualTimer timer = _ManualTimer(
      now + delay.inMilliseconds,
      ++_seq,
      callback,
    );
    _timers.add(timer);
    return timer;
  }

  @override
  int nowMs() => now;

  int get pendingCount => _timers.where((t) => !t.cancelled).length;

  Future<void> advance(Duration duration) async {
    final int target = now + duration.inMilliseconds;
    while (true) {
      _ManualTimer? next;
      for (final _ManualTimer t in _timers) {
        if (t.cancelled || t.due > target) continue;
        if (next == null ||
            t.due < next.due ||
            (t.due == next.due && t.seq < next.seq)) {
          next = t;
        }
      }
      if (next == null) break;
      _timers.remove(next);
      if (next.cancelled) continue;
      now = next.due;
      next.cancelled = true;
      next.callback();
      await pumpEventQueue();
    }
    now = target;
    await pumpEventQueue();
  }
}

class _ManualTimer implements OfficialWebTimer {
  _ManualTimer(this.due, this.seq, this.callback);

  final int due;
  final int seq;
  final void Function() callback;
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;
}

/// Fake [OfficialWebSurface]. It records every call and lets the test push
/// lifecycle events and bridge messages by hand.
class FakeSurface implements OfficialWebSurface {
  final StreamController<OfficialWebSurfaceEvent> _events =
      StreamController<OfficialWebSurfaceEvent>();
  final List<Uri> loads = <Uri>[];
  final List<String> scripts = <String>[];
  final List<String> calls = <String>[];
  int reloadCount = 0;
  int pauseCount = 0;
  int resumeCount = 0;
  int clearStorageCount = 0;
  int disposeCount = 0;
  int backCount = 0;
  bool failLoad = false;
  bool failClear = false;
  Completer<void>? clearGate;

  /// Structured clear result (android-web): `true` = needsDocumentClear.
  /// [alwaysNeedsDocumentClear] forces it on every call; otherwise the first
  /// [needsDocumentClearTimes] calls return `true` and the rest `false`.
  bool alwaysNeedsDocumentClear = false;
  int needsDocumentClearTimes = 0;
  OfficialWebBackOutcome backOutcome = OfficialWebBackOutcome.unhandled;

  @override
  Stream<OfficialWebSurfaceEvent> get events => _events.stream;

  @override
  Future<void> load(Uri launchUri) async {
    calls.add('load');
    loads.add(launchUri);
    if (failLoad) throw StateError('load failed at $launchUri');
  }

  @override
  Future<void> reload() async {
    calls.add('reload');
    reloadCount++;
  }

  @override
  Future<void> evaluate(String javaScript) async {
    calls.add('evaluate');
    scripts.add(javaScript);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    pauseCount++;
  }

  @override
  Future<void> resume() async {
    calls.add('resume');
    resumeCount++;
  }

  @override
  Future<bool> clearStorage() async {
    calls.add('clearStorage');
    clearStorageCount++;
    final Completer<void>? gate = clearGate;
    if (gate != null) await gate.future;
    if (failClear) throw StateError('clear failed');
    if (alwaysNeedsDocumentClear) return true;
    if (needsDocumentClearTimes > 0) {
      needsDocumentClearTimes--;
      return true;
    }
    return false;
  }

  @override
  Future<OfficialWebBackOutcome> handleSystemBack() async {
    calls.add('handleSystemBack');
    backCount++;
    return backOutcome;
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    disposeCount++;
    if (!_events.isClosed) {
      // Do not await close(): the controller cancels its subscription before
      // disposing, and a single-subscription controller's close future only
      // completes once a listener saw the done event.
      unawaited(_events.close());
    }
  }

  void emit(OfficialWebSurfaceEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void pageStarted({Uri? uri}) =>
      emit(OfficialWebPageStarted(uri ?? loads.last));

  void pageFinished({Uri? uri}) =>
      emit(OfficialWebPageFinished(uri ?? loads.last));

  void pageFailed(
    String code, {
    String description = 'load failed',
    Uri? uri,
  }) => emit(
    OfficialWebPageFailed(code: code, description: description, uri: uri),
  );

  void rendererGone({bool crashed = true}) =>
      emit(OfficialWebRendererGone(crashed: crashed));

  void bridge(String channel, Map<String, Object?> payload) =>
      emit(OfficialWebSurfaceBridgeMessage(channel, jsonEncode(payload)));

  List<String> get pageContextScripts =>
      scripts.where((s) => s.contains('window.__jingyuPage = {')).toList();
  List<String> get cleanUrlScripts =>
      scripts.where((s) => s.contains('history.replaceState')).toList();
  List<String> get capabilityProbes =>
      scripts.where((s) => s.contains("kind: 'capabilities'")).toList();
  List<String> get stateProbes => scripts
      .where((s) => s.contains('window.__jyProbeState = __jyReportState'))
      .toList();
  List<String> get openSessionScripts => scripts
      .where((s) => s.contains('ext.openSession(sessionId, requestId)'))
      .toList();
  List<String> get goBridgeScripts =>
      scripts.where((s) => s.contains('open({ session: sessionId })')).toList();
}

class Harness {
  Harness({
    OfficialRuntimeStatus? status,
    bool attachBefore = true,
    OfficialWebTimings timings = kTestTimings,
  }) : runtime = FakeRuntime(status: status) {
    scheduler = ManualScheduler();
    controller = OfficialWebController(
      runtime: runtime,
      scheduler: scheduler,
      timings: timings,
    );
    controller.addListener(() => states.add(controller.state));
    if (attachBefore) attach();
  }

  final FakeRuntime runtime;
  late final ManualScheduler scheduler;
  late final OfficialWebController controller;
  FakeSurface? surface;
  final List<OfficialWebState> states = <OfficialWebState>[];

  OfficialWebState get state => controller.state;
  List<OfficialWebPhase> get phases =>
      states.map((s) => s.phase).toList(growable: false);

  FakeSurface attach([FakeSurface? custom]) {
    final FakeSurface s = custom ?? FakeSurface();
    surface = s;
    controller.attachSurface(s);
    return s;
  }

  Future<void> dispose() async {
    await controller.dispose();
    await runtime.close();
  }

  Future<void> openWith(OfficialUiExpectation expectation) async {
    await controller.open(expectation);
    await pumpEventQueue();
  }

  Future<void> pageFinished({Uri? uri}) async {
    surface!.pageFinished(uri: uri);
    await pumpEventQueue();
  }

  Future<void> sendCaps({
    bool openSession = true,
    bool goBridge = false,
    String? requestId,
    int? pageGeneration,
  }) async {
    final OfficialUiExpectation current = state.expectation;
    surface!.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'capabilities',
      'openSession': openSession,
      'goBridge': goBridge,
      'requestId': requestId ?? current.requestId,
      'pageGeneration': pageGeneration ?? current.pageGeneration,
    });
    await pumpEventQueue();
  }

  /// Posts a capabilities payload exactly as given (for strict-id tests).
  Future<void> sendRawCaps(Map<String, Object?> payload) async {
    surface!.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'capabilities',
      ...payload,
    });
    await pumpEventQueue();
  }

  Future<void> sendState({
    String? actualSessionId,
    int? sessionGeneration,
    bool workspaceReady = true,
    bool historyReady = true,
    int observedBoundary = 0,
    String? requestId,
    int? pageGeneration,
  }) async {
    final OfficialUiExpectation current = state.expectation;
    surface!.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'state',
      'requestId': requestId ?? current.requestId,
      'pageGeneration': pageGeneration ?? current.pageGeneration,
      'actualSessionId': ?actualSessionId,
      'sessionGeneration': ?sessionGeneration,
      'workspaceReady': workspaceReady,
      'historyReady': historyReady,
      'observedBoundary': observedBoundary,
    });
    await pumpEventQueue();
  }

  Future<void> sendOpenResult({
    required bool ok,
    String? via,
    String? step,
    String? reason,
    String? requestId,
  }) async {
    final OfficialUiExpectation current = state.expectation;
    surface!.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'openResult',
      'requestId': requestId ?? current.requestId,
      'ok': ok,
      'via': ?via,
      'step': ?step,
      'reason': ?reason,
    });
    await pumpEventQueue();
  }

  Future<void> sendGoOpen({required bool ok, String? step}) async {
    surface!.bridge('DshAppOpen', <String, Object?>{'ok': ok, 'step': ?step});
    await pumpEventQueue();
  }

  Future<void> sendGoState(String? session) async {
    surface!.bridge('DshAppState', <String, Object?>{'session': session});
    await pumpEventQueue();
  }

  /// Drives the happy path (trusted extension, target session 's1') to ready.
  Future<void> reachReady({
    OfficialUiExpectation? expectation,
    String actualSessionId = 's1',
    int? sessionGeneration,
    int observedBoundary = 0,
  }) async {
    await openWith(expectation ?? exp());
    await pageFinished();
    expect(state.phase, OfficialWebPhase.locating);
    await sendCaps(openSession: true);
    await sendState(
      actualSessionId: actualSessionId,
      sessionGeneration: sessionGeneration,
      observedBoundary: observedBoundary,
    );
    expect(state.phase, OfficialWebPhase.ready);
  }
}

void main() {
  group('initial state and state helpers', () {
    test('closed state hides everything and carries a safe placeholder expectation', () async {
      final Harness h = Harness(
        status: runtimeStatus(phase: OfficialRuntimePhase.off),
      );
      addTearDown(h.dispose);
      final OfficialWebState state = h.state;
      expect(state.phase, OfficialWebPhase.closed);
      expect(state.overlayVisible, isFalse);
      expect(state.masked, isFalse);
      expect(state.inputAllowed, isFalse);
      expect(state.canRetry, isFalse);
      expect(state.engineRunning, isFalse);
      expect(state.expectation.accountId, isEmpty);
      expect(state.expectation.displayAiName, 'AI');
      expect(state.retryReason, isNull);
      expect(state.errorDetail, isNull);
      expect(state.surfaceEpoch, 0);
      expect(state.runningTasks, 0);
      expect(state.pendingApprovals, 0);
      expect(state.queuedTasks, 0);
    });

    test('runtime fields are mirrored while closed', () async {
      final Harness h = Harness(
        status: runtimeStatus(
          runningTasks: 2,
          pendingApprovals: 1,
          queuedTasks: 3,
          generation: 4,
          activeGeneration: 5,
        ),
      );
      addTearDown(h.dispose);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.generation, 5);
      expect(h.state.runningTasks, 2);
      expect(h.state.pendingApprovals, 1);
      expect(h.state.queuedTasks, 3);
      h.runtime.emit(
        runtimeStatus(runningTasks: 0, pendingApprovals: 0, queuedTasks: 1),
      );
      await pumpEventQueue();
      expect(h.state.runningTasks, 0);
      expect(h.state.queuedTasks, 1);
    });

    test(
      'phase getters: overlayVisible / masked / inputAllowed / canRetry',
      () {
        const OfficialWebState opening = OfficialWebState(
          phase: OfficialWebPhase.opening,
        );
        expect(opening.overlayVisible, isTrue);
        expect(opening.masked, isTrue);
        expect(opening.inputAllowed, isFalse);

        const OfficialWebState locating = OfficialWebState(
          phase: OfficialWebPhase.locating,
        );
        expect(locating.masked, isTrue);

        const OfficialWebState ready = OfficialWebState(
          phase: OfficialWebPhase.ready,
        );
        expect(ready.overlayVisible, isTrue);
        expect(ready.masked, isFalse);
        expect(ready.inputAllowed, isTrue);
        expect(ready.canRetry, isFalse);

        const OfficialWebState returned = OfficialWebState(
          phase: OfficialWebPhase.returned,
        );
        expect(returned.overlayVisible, isFalse);
        expect(returned.masked, isFalse);
        expect(returned.inputAllowed, isFalse);

        const OfficialWebState closing = OfficialWebState(
          phase: OfficialWebPhase.closing,
        );
        expect(closing.overlayVisible, isFalse);
        expect(closing.masked, isFalse);

        const OfficialWebState retry = OfficialWebState(
          phase: OfficialWebPhase.retry,
          retryReason: OfficialWebRetryReason.timeout,
        );
        expect(retry.overlayVisible, isTrue);
        expect(retry.masked, isTrue);
        expect(retry.canRetry, isTrue);

        const OfficialWebState failedNoEngine = OfficialWebState(
          phase: OfficialWebPhase.loadFailed,
          retryReason: OfficialWebRetryReason.engineNotRunning,
        );
        expect(failedNoEngine.overlayVisible, isTrue);
        expect(failedNoEngine.masked, isTrue);
        expect(failedNoEngine.canRetry, isFalse);

        const OfficialWebState failedEngineRunning = OfficialWebState(
          phase: OfficialWebPhase.loadFailed,
          engineRunning: true,
          retryReason: OfficialWebRetryReason.pageLoadFailed,
        );
        expect(failedEngineRunning.canRetry, isTrue);
      },
    );
  });

  group('open: root page, mask and reveal', () {
    test('loads the loopback root page from the live status and reveals only after every proof', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      final OfficialUiExpectation expectation = exp();
      await h.openWith(expectation);

      // Masked while the page is loading; the launch URL is derived from the
      // running instance's baseUrl + launch token (never a hardcoded port).
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.generation, 1);
      expect(h.state.expectation.runtimeGeneration, 1);
      expect(h.state.expectation.requestId, 'req-1');
      expect(h.state.expectation.pageGeneration, 1);
      expect(h.state.expectation.sessionId, 's1');
      expect(h.state.surfaceEpoch, 0);
      expect(h.surface!.loads.single.toString(), '$kBaseUrl/?token=$kToken');
      expect(h.surface!.loads.single.path, '/');
      expect(h.runtime.openTargets, <String?>['session:s1']);
      expect(h.runtime.leaveCount, 0);
      // A clean blank surface is cleared before the first page loads.
      expect(h.surface!.clearStorageCount, 1);
      expect(h.surface!.calls.take(2).toList(), <String>[
        'clearStorage',
        'load',
      ]);
      expect(
        h.phases,
        containsAllInOrder(<OfficialWebPhase>[
          OfficialWebPhase.opening,
          OfficialWebPhase.loading,
        ]),
      );

      // Page finished: same-origin, token cleaned, page context + probes sent.
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);
      expect(h.surface!.cleanUrlScripts, hasLength(1));
      expect(h.surface!.pageContextScripts, hasLength(1));
      expect(
        h.surface!.pageContextScripts.single,
        contains('requestId: "req-1"'),
      );
      expect(
        h.surface!.pageContextScripts.single,
        contains('pageGeneration: 1'),
      );
      expect(h.surface!.capabilityProbes, hasLength(1));
      expect(h.surface!.stateProbes, hasLength(1));
      // No locate call before capabilities are known.
      expect(h.surface!.openSessionScripts, isEmpty);
      expect(h.surface!.goBridgeScripts, isEmpty);

      // Capabilities: the trusted extension is preferred; Go bridge untouched.
      await h.sendCaps(openSession: true, goBridge: true);
      expect(h.surface!.openSessionScripts, hasLength(1));
      expect(
        h.surface!.openSessionScripts.single,
        contains('ext.openSession(sessionId, requestId)'),
      );
      expect(
        h.surface!.openSessionScripts.single,
        contains('var sessionId = "s1";'),
      );
      expect(
        h.surface!.openSessionScripts.single,
        contains('var requestId = "req-1";'),
      );
      expect(h.surface!.goBridgeScripts, isEmpty);
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);

      // A ready-looking state that still lacks history must not reveal.
      await h.sendState(actualSessionId: 's1', historyReady: false);
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);

      // Full evidence: the mask is removed and input is allowed.
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.inputAllowed, isTrue);
      expect(h.state.retryReason, isNull);
      expect(h.state.errorDetail, isNull);
      expect(h.state.expectation.requestId, 'req-1');
      expect(h.state.expectation.pageGeneration, 1);
      expect(h.runtime.leaveCount, 0);
      expect(h.surface!.disposeCount, 0);
      expect(h.runtime.openTargets, hasLength(1));
    });

    test(
      'cleanUrlScript runs only when the finished URL still carries the token',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished(uri: Uri.parse('$kBaseUrl/'));
        expect(h.surface!.cleanUrlScripts, isEmpty);
        expect(h.state.phase, OfficialWebPhase.locating);
      },
    );

    test('open without a surface stays masked in opening until attachSurface continues the load', () async {
      final Harness h = Harness(attachBefore: false);
      addTearDown(h.dispose);
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.controller.surface, isNull);
      expect(h.surface, isNull);
      expect(h.runtime.openTargets, <String?>['session:s1']);
      expect(h.runtime.leaveCount, 0);

      final FakeSurface surface = h.attach();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(surface.loads.single.toString(), '$kBaseUrl/?token=$kToken');
      expect(surface.clearStorageCount, 0);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test(
      'a missing platform view times out and an explicit retry can attach',
      () async {
        final h = Harness(attachBefore: false);
        addTearDown(h.dispose);
        await h.openWith(exp());
        final oldEpoch = h.state.surfaceEpoch;
        await h.scheduler.advance(kTestTimings.pageLoadTimeout);
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.errorDetail, contains('创建超时'));
        expect(h.state.inputAllowed, isFalse);
        await h.controller.retry();
        expect(h.state.surfaceEpoch, greaterThan(oldEpoch));
        final surface = h.attach();
        await pumpEventQueue();
        expect(surface.loads, hasLength(1));
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.runtime.setEnabledCalls, isEmpty);
      },
    );

    test('a hung initial storage clear fails closed and its late callback cannot load', () async {
      final h = Harness();
      addTearDown(h.dispose);
      final surface = h.surface!;
      final clear = surface.clearGate = Completer<void>();
      final opening = h.controller.open(exp());
      await pumpEventQueue();
      expect(surface.clearStorageCount, 1);
      await h.scheduler.advance(kTestTimings.pageLoadTimeout);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.errorDetail, contains('缓存清理超时'));
      expect(h.state.inputAllowed, isFalse);
      clear.complete();
      await opening;
      expect(surface.loads, isEmpty);
      await h.controller.retry();
      expect(surface.clearStorageCount, 2);
      expect(surface.loads, hasLength(1));
      expect(h.state.phase, OfficialWebPhase.loading);
    });

    test(
      'blocked main-frame navigation immediately shows a safe load failure',
      () async {
        final h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        h.surface!.emit(const OfficialWebNavigationBlocked('blocked-target'));
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.errorDetail, contains('同源策略'));
        expect(h.state.errorDetail, isNot(contains('blocked-target')));
        await h.pageFinished();
        expect(h.state.inputAllowed, isFalse);
        await h.controller.retry();
        expect(h.surface!.loads, hasLength(2));
        expect(h.runtime.setEnabledCalls, isEmpty);
      },
    );

    test('open while waiting for a surface is not failed; system back returns to 鲸言', () async {
      final Harness h = Harness(attachBefore: false);
      addTearDown(h.dispose);
      await h.openWith(exp());
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(h.runtime.leaveCount, 1);
      expect(h.runtime.openTargets, hasLength(1));
    });

    test('opening with the same expectation again is a no-op', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.controller.open(exp());
      await pumpEventQueue();
      expect(h.surface!.loads, hasLength(1));
      expect(h.runtime.openTargets, hasLength(1));
      expect(h.state.expectation.requestId, 'req-1');
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      // Same expectation while ready: keep the proven page as is.
      await h.controller.open(exp());
      await pumpEventQueue();
      expect(h.surface!.loads, hasLength(1));
      expect(h.runtime.openTargets, hasLength(1));
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test(
      'a home expectation (target null) reveals without any locate call',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp(sessionId: null));
        await h.pageFinished();
        await h.sendCaps(openSession: true, goBridge: true);
        expect(h.surface!.openSessionScripts, isEmpty);
        expect(h.surface!.goBridgeScripts, isEmpty);
        expect(h.runtime.openTargets, <String?>[null]);
        await h.sendState(actualSessionId: 's-any');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.state.expectation.sessionId, isNull);
      },
    );
  });

  group('locate paths', () {
    test('Go bridge is used only when openSession is absent and hops at most once', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: true);
      expect(h.surface!.goBridgeScripts, hasLength(1));
      expect(
        h.surface!.goBridgeScripts.single,
        contains('open({ session: sessionId })'),
      );
      expect(
        h.surface!.goBridgeScripts.single,
        contains('var sessionId = "s1";'),
      );
      expect(h.surface!.openSessionScripts, isEmpty);

      await h.sendGoOpen(ok: true);
      await h.sendGoState('s1');
      expect(h.state.phase, OfficialWebPhase.locating);

      // Go bridge hop: a second PageFinished re-injects and re-probes but never
      // calls __dshAppOpen again.
      final int contextBefore = h.surface!.pageContextScripts.length;
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.surface!.goBridgeScripts, hasLength(1));
      expect(h.surface!.openSessionScripts, isEmpty);
      expect(h.surface!.pageContextScripts.length, contextBefore + 1);
      expect(h.surface!.capabilityProbes.length, greaterThanOrEqualTo(2));

      // Even if capabilities are re-reported after the hop, no second hop.
      await h.sendCaps(openSession: false, goBridge: true);
      expect(h.surface!.goBridgeScripts, hasLength(1));

      // Only the trusted extension's state evidence can reveal.
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.runtime.openTargets, hasLength(1));
    });

    test('Go bridge selection without history evidence stays masked and ends on the retry page', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: true);
      await h.sendGoOpen(ok: true);
      await h.sendGoState('s1');
      await h.pageFinished();
      await h.sendState(
        actualSessionId: 's1',
        workspaceReady: true,
        historyReady: false,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);

      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.timeout);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.surface!.disposeCount, 0);

      // A late observation for the same request is ignored on the retry page.
      await h.sendState(
        actualSessionId: 's1',
        workspaceReady: true,
        historyReady: true,
      );
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.masked, isTrue);
    });

    test(
      'a read-only fallback state (workspace/history false) never reveals',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: false, goBridge: true);
        await h.sendGoOpen(ok: true);
        await h.sendState(
          actualSessionId: 's1',
          workspaceReady: false,
          historyReady: false,
        );
        expect(h.state.phase, OfficialWebPhase.locating);
        expect(h.state.masked, isTrue);
        await h.scheduler.advance(const Duration(seconds: 12));
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.timeout);
      },
    );

    test(
      'no locate capability shows the retry page with bridgeUnavailable',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: false, goBridge: false);
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.bridgeUnavailable);
        expect(h.state.masked, isTrue);
        expect(h.state.overlayVisible, isTrue);
        expect(h.state.errorDetail, isNotEmpty);
        expect(h.surface!.disposeCount, 0);
        expect(h.surface!.loads, hasLength(1));
        expect(h.surface!.openSessionScripts, isEmpty);
        expect(h.surface!.goBridgeScripts, isEmpty);
      },
    );

    test('an openSession failure never falls back to the Go bridge', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true, goBridge: true);
      // A stale open result (older request id) is ignored.
      await h.sendOpenResult(
        ok: false,
        via: 'openSession',
        step: 'session',
        requestId: 'req-0',
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.surface!.goBridgeScripts, isEmpty);

      await h.sendOpenResult(ok: false, via: 'openSession', step: 'session');
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.targetMissing);
      expect(h.state.masked, isTrue);
      // Only one locate path was ever evaluated; the bridge was never used.
      expect(h.surface!.openSessionScripts, hasLength(1));
      expect(h.surface!.goBridgeScripts, isEmpty);
      expect(
        h.surface!.scripts.any(
          (s) => s.contains('open({ session: sessionId })'),
        ),
        isFalse,
      );
    });

    test('Go bridge failure maps step to the right retry reason', () async {
      Future<OfficialWebRetryReason?> failureReason(String? step) async {
        final Harness h = Harness();
        try {
          await h.openWith(exp());
          await h.pageFinished();
          await h.sendCaps(openSession: false, goBridge: true);
          await h.sendGoOpen(ok: false, step: step);
          return h.state.retryReason;
        } finally {
          await h.dispose();
        }
      }

      expect(
        await failureReason('session'),
        OfficialWebRetryReason.targetMissing,
      );
      expect(
        await failureReason('expired'),
        OfficialWebRetryReason.targetExpired,
      );
      expect(
        await failureReason(null),
        OfficialWebRetryReason.bridgeUnavailable,
      );
      expect(
        await failureReason('bridge'),
        OfficialWebRetryReason.bridgeUnavailable,
      );
    });

    test(
      'Go bridge wrong-session selection times out as targetExpired',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: false, goBridge: true);
        await h.sendGoOpen(ok: true);
        await h.sendGoState('s9');
        expect(h.state.phase, OfficialWebPhase.locating);
        await h.scheduler.advance(const Duration(seconds: 12));
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.targetExpired);
      },
    );

    test('a pre-hop state mismatch during the Go bridge hop is deferred until the hop lands', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: true);
      await h.sendGoOpen(ok: true);
      // The old document still reports its old session while the hop is in
      // flight: that is not a failure yet.
      await h.sendState(actualSessionId: 's9');
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);

      // The hop lands and clears the old evidence.
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      // A fresh report of the wrong session after the hop is still judged at
      // the locate deadline: it cannot be told apart from in-flight evidence.
      await h.sendState(actualSessionId: 's9');
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);
      expect(h.state.masked, isTrue);
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.targetExpired);
    });
  });

  group('readiness verification', () {
    test('home state observed before capabilities/locate dispatch does not fail the target open', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);

      // The page's own home state arrives before capabilities / the open hook.
      // It must not be treated as "target expired": the target was never asked
      // to open yet, so the mask simply stays up.
      await h.sendState(
        actualSessionId: 'session-home',
        workspaceReady: true,
        historyReady: true,
        observedBoundary: 0,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);
      expect(h.state.masked, isTrue);
      expect(h.surface!.openSessionScripts, isEmpty);

      await h.sendCaps(openSession: true);
      expect(h.surface!.openSessionScripts, hasLength(1));
      expect(h.state.phase, OfficialWebPhase.locating);

      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.state.inputAllowed, isTrue);
      expect(h.surface!.goBridgeScripts, isEmpty);
    });

    test('a home state arriving after the locate dispatch does not fail the target open', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      expect(h.surface!.openSessionScripts, hasLength(1));

      // The home state was emitted before the queued openSession script ran,
      // but is delivered after the dispatch: it must not be read as "target
      // expired"; the shell stays masked and waits for post-switch evidence.
      await h.sendState(
        actualSessionId: 'session-home',
        workspaceReady: true,
        historyReady: true,
        observedBoundary: 0,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);
      expect(h.state.masked, isTrue);

      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
    });

    test('a wrong session stays masked until the locate deadline and ends as targetExpired', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's2');
      // An in-flight state from the old document cannot be told apart from a
      // real locate failure: never reveal, keep the mask until the deadline.
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.targetExpired);
      expect(h.state.masked, isTrue);
      expect(h.surface!.disposeCount, 0);
      expect(h.surface!.loads, hasLength(1));
    });

    test(
      'session generation mismatch stays masked and times out as targetExpired',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp(sessionGeneration: 2));
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's1', sessionGeneration: 3);
        expect(h.state.phase, OfficialWebPhase.locating);
        expect(h.state.retryReason, isNull);
        expect(h.state.masked, isTrue);
        await h.scheduler.advance(const Duration(seconds: 12));
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.targetExpired);
      },
    );

    test('insufficient history boundary maps to historyMismatch', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp(expectedBoundary: 3));
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1', observedBoundary: 2);
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.historyMismatch);
    });

    test(
      'workspace and history readiness keep the mask up until both are proven',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's1', workspaceReady: false);
        expect(h.state.phase, OfficialWebPhase.locating);
        expect(h.state.masked, isTrue);
        await h.sendState(actualSessionId: 's1', historyReady: false);
        expect(h.state.phase, OfficialWebPhase.locating);
        expect(h.state.masked, isTrue);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.state.masked, isFalse);
      },
    );

    test(
      'missing target times out as targetMissing; late evidence is ignored',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(workspaceReady: false, historyReady: false);
        expect(h.state.phase, OfficialWebPhase.locating);
        await h.scheduler.advance(const Duration(seconds: 12));
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.targetMissing);
        expect(h.state.masked, isTrue);

        // Late target evidence for the same request cannot reveal or reset.
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.retry);
        expect(h.state.retryReason, OfficialWebRetryReason.targetMissing);
        expect(h.state.inputAllowed, isFalse);
      },
    );

    test('pending readiness times out as timeout; retry reloads with a fresh page generation', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1', historyReady: false);
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.timeout);
      expect(h.state.expectation.requestId, 'req-1');
      expect(h.state.expectation.pageGeneration, 1);

      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.masked, isTrue);
      expect(h.surface!.loads, hasLength(2));
      expect(h.surface!.loads.last.toString(), '$kBaseUrl/?token=$kToken');
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.runtime.openTargets, hasLength(2));
      // The reused surface is not cleared again: same identity/generation.
      expect(h.surface!.clearStorageCount, 1);
      expect(h.surface!.disposeCount, 0);

      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: true);
      expect(h.surface!.openSessionScripts, hasLength(2));
      expect(
        h.surface!.openSessionScripts.last,
        contains('var requestId = "req-2";'),
      );

      // A callback from the previous locate request is stale.
      await h.sendState(
        actualSessionId: 's1',
        requestId: 'req-1',
        pageGeneration: 1,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);

      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.state.expectation.requestId, 'req-2');
    });

    test(
      'stale callbacks from an older request/page are ignored on every channel',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();

        // Stale capabilities: no locate call.
        await h.sendCaps(
          openSession: true,
          goBridge: false,
          requestId: 'req-0',
          pageGeneration: 0,
        );
        expect(h.surface!.openSessionScripts, isEmpty);
        // Stale state that would be a mismatch: ignored, no retry.
        await h.sendState(
          actualSessionId: 's9',
          requestId: 'req-0',
          pageGeneration: 0,
        );
        expect(h.state.phase, OfficialWebPhase.locating);

        await h.sendCaps(openSession: true);
        expect(h.surface!.openSessionScripts, hasLength(1));
        // Stale openResult failure: ignored.
        await h.sendOpenResult(
          ok: false,
          via: 'openSession',
          step: 'session',
          requestId: 'req-0',
        );
        expect(h.state.phase, OfficialWebPhase.locating);
        // State with the right request id but the previous page generation: stale.
        await h.sendState(
          actualSessionId: 's1',
          requestId: 'req-1',
          pageGeneration: 0,
        );
        expect(h.state.phase, OfficialWebPhase.locating);

        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
      },
    );

    test(
      'malformed bridge messages are ignored and never crash the shell',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        h.surface!.emit(
          const OfficialWebSurfaceBridgeMessage(
            'JingyuOfficialWebState',
            'not json',
          ),
        );
        h.surface!.emit(
          const OfficialWebSurfaceBridgeMessage(
            'JingyuOfficialWebState',
            '{"kind":"state","requestId":1,"pageGeneration":2}',
          ),
        );
        h.surface!.emit(
          const OfficialWebSurfaceBridgeMessage(
            'UnknownChannel',
            '{"kind":"state"}',
          ),
        );
        h.surface!.emit(
          const OfficialWebSurfaceBridgeMessage('DshAppOpen', '{"ok":"yes"}'),
        );
        h.surface!.emit(
          const OfficialWebSurfaceBridgeMessage('DshAppState', '{"session":7}'),
        );
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.locating);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
      },
    );

    test('an account change during locating prevents the reveal', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      // The late ready evidence cannot reveal a page that no longer belongs
      // to the running account.
      await h.sendState(actualSessionId: 's1');
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
    });
  });

  group('return and re-enter', () {
    test('return pauses and leaves without disposing; repeated running statuses do not reopen', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final int statesBefore = h.states.length;

      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.masked, isFalse);
      expect(h.state.inputAllowed, isFalse);
      expect(h.state.engineRunning, isTrue);
      expect(h.surface!.pauseCount, 1);
      expect(h.surface!.disposeCount, 0);
      expect(h.surface!.clearStorageCount, 1); // only the initial clean
      expect(h.runtime.leaveCount, 1);
      expect(h.surface!.loads, hasLength(1));

      // Duplicate running status events after returning must not reopen.
      h.runtime.emit(runtimeStatus(runningTasks: 3, queuedTasks: 1));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.runningTasks, 3);
      expect(h.state.queuedTasks, 1);
      expect(h.state.engineRunning, isTrue);
      expect(h.surface!.loads, hasLength(1));
      expect(h.runtime.openTargets, hasLength(1));
      expect(h.runtime.leaveCount, 1);
      expect(h.states.length, greaterThan(statesBefore));

      // Returning again is a no-op; the overlay is already hidden.
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.runtime.leaveCount, 1);
      expect(h.surface!.pauseCount, 1);
      expect(await h.controller.handleSystemBack(), isFalse);
    });

    test('re-enter keeps the same page and draft, pins the proven session and re-verifies', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      // Home view: no pinned target; the page proves it shows 's9' (gen 3,
      // boundary 5) which becomes the re-entry expectation.
      await h.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      expect(h.state.expectation.sessionId, isNull);
      final int clearBefore = h.surface!.clearStorageCount;
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);

      await h.controller.reenter();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.expectation.sessionId, 's9');
      expect(h.state.expectation.sessionGeneration, 3);
      expect(h.state.expectation.expectedBoundary, 5);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 1);
      expect(h.state.expectation.runtimeGeneration, 1);
      // Same page: resumed, not reloaded, not cleared, not disposed.
      expect(h.surface!.resumeCount, 1);
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.clearStorageCount, clearBefore);
      expect(h.surface!.disposeCount, 0);
      expect(h.runtime.openTargets.last, 'session:s9');
      expect(h.runtime.leaveCount, 1);
      // The page context was refreshed with the new locate request id.
      expect(h.surface!.pageContextScripts, hasLength(2));
      expect(
        h.surface!.pageContextScripts.last,
        contains('requestId: "req-2"'),
      );
      expect(h.surface!.pageContextScripts.last, contains('pageGeneration: 1'));

      // Old request callbacks are stale even after the re-entry.
      await h.sendState(
        actualSessionId: 's8',
        requestId: 'req-1',
        pageGeneration: 1,
      );
      expect(h.state.phase, OfficialWebPhase.locating);

      await h.sendState(
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.resumeCount, 1);
      expect(h.surface!.disposeCount, 0);
    });

    test('re-enter onto a page showing another session locates it without reloading', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      await h.controller.reenter();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.expectation.sessionId, 's9');
      expect(h.surface!.openSessionScripts, isEmpty);

      // The kept page now shows another session: locate the pinned target
      // instead of failing, and without reloading.
      await h.sendState(
        actualSessionId: 's8',
        sessionGeneration: 2,
        observedBoundary: 5,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(
        h.surface!.openSessionScripts,
        isEmpty,
      ); // capabilities unknown yet
      await h.sendCaps(openSession: true);
      expect(h.surface!.openSessionScripts, hasLength(1));
      expect(
        h.surface!.openSessionScripts.single,
        contains('var sessionId = "s9";'),
      );
      expect(
        h.surface!.openSessionScripts.single,
        contains('var requestId = "req-2";'),
      );
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.disposeCount, 0);

      await h.sendState(
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.surface!.loads, hasLength(1));
    });

    test('re-enter rejects an older session generation or boundary from the pinned proof', () async {
      // Older generation: never revealed; judged at the locate deadline as
      // targetExpired.
      final Harness h1 = Harness();
      addTearDown(h1.dispose);
      await h1.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      await h1.controller.returnToJingyan();
      await pumpEventQueue();
      await h1.controller.reenter();
      await pumpEventQueue();
      await h1.sendState(
        actualSessionId: 's9',
        sessionGeneration: 2,
        observedBoundary: 5,
      );
      expect(h1.state.phase, OfficialWebPhase.locating);
      expect(h1.state.masked, isTrue);
      expect(h1.state.inputAllowed, isFalse);
      await h1.scheduler.advance(const Duration(seconds: 12));
      expect(h1.state.phase, OfficialWebPhase.retry);
      expect(h1.state.retryReason, OfficialWebRetryReason.targetExpired);

      // Lower boundary: immediate mismatch -> historyMismatch.
      final Harness h2 = Harness();
      addTearDown(h2.dispose);
      await h2.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      await h2.controller.returnToJingyan();
      await pumpEventQueue();
      await h2.controller.reenter();
      await pumpEventQueue();
      await h2.sendState(
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 4,
      );
      expect(h2.state.phase, OfficialWebPhase.retry);
      expect(h2.state.retryReason, OfficialWebRetryReason.historyMismatch);
    });

    test('re-enter with no locate capability and a mismatched page shows bridgeUnavailable', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's9',
        sessionGeneration: 3,
        observedBoundary: 5,
      );
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      await h.controller.reenter();
      await pumpEventQueue();
      await h.sendState(
        actualSessionId: 's8',
        sessionGeneration: 2,
        observedBoundary: 5,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: false, goBridge: false);
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.bridgeUnavailable);
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.disposeCount, 0);
    });

    test('re-enter is a no-op outside the returned phase', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.controller.reenter();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      await h.reachReady();
      await h.controller.reenter();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.surface!.resumeCount, 0);
      expect(h.surface!.loads, hasLength(1));
    });

    test('opening a new identity while returned releases the old page (storage cleared first) and rebuilds', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      await h.controller.returnToJingyan();
      await pumpEventQueue();

      final OfficialUiExpectation next = exp(
        aiId: 'ai-2',
        aiName: '另一个 AI',
        sessionId: 's2',
      );
      await h.openWith(next);
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.masked, isTrue);
      expect(h.state.expectation.aiId, 'ai-2');
      expect(h.state.expectation.displayAiName, '另一个 AI');
      expect(h.state.expectation.sessionId, 's2');
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      // The old page was cleared before it was released.
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(old.calls.sublist(old.calls.length - 2), <String>[
        'clearStorage',
        'dispose',
      ]);
      expect(h.runtime.openTargets.last, 'session:s2');
      expect(h.surface, same(old)); // no new surface attached yet

      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(fresh.clearStorageCount, 1);
      expect(fresh.loads, hasLength(1));
      expect(fresh.loads.single.toString(), '$kBaseUrl/?token=$kToken');
      expect(fresh.calls.take(2).toList(), <String>['clearStorage', 'load']);

      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's2');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.aiId, 'ai-2');
      expect(h.state.expectation.sessionId, 's2');
      expect(h.state.expectation.pageGeneration, 2);
      // The old surface was released; no event from it can reach the shell.
      expect(old.disposeCount, 1);
      expect(old.loads, hasLength(1));
    });

    test('opening another target on the same identity clears the old page storage and relocates', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface first = h.surface!;
      expect(first.loads, hasLength(1));
      expect(first.openSessionScripts, hasLength(1));
      final int clearBefore = first.clearStorageCount;

      await h.openWith(exp(sessionId: 's2'));
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.expectation.sessionId, 's2');
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      // R3/G3b: a changed session target is a new view; the old surface is
      // released with its origin storage cleared before the new one loads.
      expect(first.clearStorageCount, clearBefore + 1);
      expect(first.disposeCount, 1);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(h.runtime.openTargets.last, 'session:s2');

      final FakeSurface second = h.attach();
      await pumpEventQueue();
      expect(second.loads, hasLength(1));
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: true);
      expect(second.openSessionScripts, hasLength(1));
      expect(second.openSessionScripts.last, contains('var sessionId = "s2";'));
      expect(
        second.openSessionScripts.last,
        contains('var requestId = "req-2";'),
      );

      // Old-session callbacks (previous request/page) are stale: the old
      // session must never be revealed as the new target.
      await h.sendState(
        actualSessionId: 's1',
        requestId: 'req-1',
        pageGeneration: 1,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);

      await h.sendState(actualSessionId: 's2');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.sessionId, 's2');

      // And back to the first session again: another fresh page.
      await h.openWith(exp(sessionId: 's1'));
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.expectation.requestId, 'req-3');
      expect(h.state.expectation.pageGeneration, 3);
      expect(second.clearStorageCount, greaterThanOrEqualTo(1));
      expect(second.disposeCount, 1);
      final FakeSurface third = h.attach();
      await pumpEventQueue();
      expect(third.loads, hasLength(1));
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      expect(third.openSessionScripts, hasLength(1));
      expect(third.openSessionScripts.last, contains('var sessionId = "s1";'));
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.sessionId, 's1');
    });
  });

  group('generation, account and engine changes', () {
    test('a runtime generation / base URL / token change while ready rebuilds and clears storage', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      expect(old.loads.single.toString(), '$kBaseUrl/?token=$kToken');

      h.runtime.emit(
        runtimeStatus(
          generation: 2,
          activeGeneration: 2,
          baseUrl: kBaseUrl2,
          launchToken: kToken2,
        ),
      );
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.masked, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.generation, 2);
      expect(h.state.expectation.runtimeGeneration, 2);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(old.calls.sublist(old.calls.length - 2), <String>[
        'clearStorage',
        'dispose',
      ]);

      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.loads, hasLength(1));
      expect(fresh.loads.single.toString(), '$kBaseUrl2/?token=$kToken2');
      expect(fresh.clearStorageCount, 1);
      expect(fresh.calls.take(2).toList(), <String>['clearStorage', 'load']);
      expect(h.state.phase, OfficialWebPhase.loading);

      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: true);
      // Old page callbacks are ignored on the new page.
      await h.sendState(
        actualSessionId: 's1',
        requestId: 'req-1',
        pageGeneration: 1,
      );
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.runtimeGeneration, 2);
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.state.masked, isFalse);
    });

    test(
      'a runtime generation change while locating rebuilds before any reveal',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        final FakeSurface old = h.surface!;
        expect(h.state.phase, OfficialWebPhase.locating);

        h.runtime.emit(runtimeStatus(generation: 8, activeGeneration: 8));
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.opening);
        expect(h.state.masked, isTrue);
        expect(h.state.surfaceEpoch, 1);
        expect(h.state.expectation.runtimeGeneration, 8);
        expect(h.state.expectation.requestId, 'req-2');
        expect(h.state.expectation.pageGeneration, 2);
        expect(old.disposeCount, 1);
        expect(old.clearStorageCount, 2);

        final FakeSurface fresh = h.attach();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loading);
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        // Evidence for the old runtime generation/request cannot reveal.
        await h.sendState(
          actualSessionId: 's1',
          requestId: 'req-1',
          pageGeneration: 1,
        );
        expect(h.state.phase, OfficialWebPhase.locating);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.state.expectation.runtimeGeneration, 8);
        expect(fresh.loads, hasLength(1));
      },
    );

    test('a runtime generation change while returned releases the old page; reenter rebuilds and relocates', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);

      h.runtime.emit(
        runtimeStatus(
          generation: 2,
          activeGeneration: 2,
          baseUrl: kBaseUrl2,
          launchToken: kToken2,
        ),
      );
      await pumpEventQueue();
      // Still returned (the user stays in 鲸言), but the stale page is gone.
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(old.calls.sublist(old.calls.length - 2), <String>[
        'clearStorage',
        'dispose',
      ]);
      expect(h.state.expectation.sessionId, 's1');
      expect(h.state.engineRunning, isTrue);

      await h.controller.reenter();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.expectation.runtimeGeneration, 2);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.state.expectation.sessionId, 's1');
      expect(h.runtime.openTargets.last, 'session:s1');

      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.loads, hasLength(1));
      expect(fresh.loads.single.toString(), '$kBaseUrl2/?token=$kToken2');
      expect(fresh.clearStorageCount, 1);
      expect(h.state.phase, OfficialWebPhase.loading);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.runtimeGeneration, 2);
      expect(h.state.expectation.pageGeneration, 2);
    });

    test('an account change while ready clears the old view and shows loadFailed(identityMismatch)', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;

      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.state.expectation.accountId, 'acc-1');
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(old.calls.sublist(old.calls.length - 2), <String>[
        'clearStorage',
        'dispose',
      ]);
      expect(h.state.errorDetail, isNotNull);
      expect(h.state.errorDetail, isNot(contains(kToken)));

      // Opening the expectation of the new account builds a fresh page.
      await h.openWith(exp(accountId: 'acc-2', sessionId: 's1'));
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.expectation.accountId, 'acc-2');
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.expectation.accountId, 'acc-2');
      expect(h.state.surfaceEpoch, 1);
      expect(fresh.loads, hasLength(1));
    });

    test('engine stopping/failing while ready disposes the page and shows loadFailed(engineNotRunning), not a silent return', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;

      h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.stopping));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.engineRunning, isFalse);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(h.state.expectation.sessionId, 's1');
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);

      // A further non-running status does not churn the state again.
      h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.off));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.surfaceEpoch, 1);

      // Engine comes back: the page is not reopened automatically; retry does.
      h.runtime.emit(runtimeStatus(generation: 2, activeGeneration: 2));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.runtime.openTargets, hasLength(1));

      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.loads, isEmpty); // nothing loads until retry
      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(fresh.loads, hasLength(1));
      expect(fresh.clearStorageCount, 1);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.state.expectation.runtimeGeneration, 2);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test(
      'engine stopping while returned disposes the page and closes the shell',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.reachReady();
        final FakeSurface old = h.surface!;
        await h.controller.returnToJingyan();
        await pumpEventQueue();

        h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.failed));
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.closed);
        expect(h.state.overlayVisible, isFalse);
        expect(h.state.expectation.accountId, isEmpty);
        expect(h.state.surfaceEpoch, 1);
        expect(h.controller.surface, isNull);
        expect(h.state.engineRunning, isFalse);
        expect(old.clearStorageCount, 2);
        expect(old.disposeCount, 1);
        expect(h.runtime.leaveCount, 1); // only the explicit return
        expect(h.runtime.openTargets, hasLength(1));
      },
    );

    test('a status arriving while the runtime is not running during open shows loadFailed(engineNotRunning)', () async {
      final Harness h = Harness(
        status: runtimeStatus(phase: OfficialRuntimePhase.off),
      );
      addTearDown(h.dispose);
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.engineRunning, isFalse);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.surface!.loads, isEmpty);
      expect(h.runtime.openTargets, isEmpty);
      expect(h.runtime.calls, <String>['refresh']);
      expect(h.state.errorDetail, isNotEmpty);
    });

    test('a stopping runtime is not treated as running: open fails instead of loading the page', () async {
      final Harness h = Harness(
        status: runtimeStatus(phase: OfficialRuntimePhase.stopping),
      );
      addTearDown(h.dispose);
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.engineRunning, isFalse);
      expect(h.surface!.loads, isEmpty);
      expect(h.runtime.openTargets, isEmpty);
    });

    test('openOfficialUi returning open=false shows loadFailed(engineUnavailable) while the engine runs', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.runtime.openReceiptOpen = false;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineUnavailable);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.surface!.loads, isEmpty);
      expect(h.state.errorDetail, isNotEmpty);
      expect(h.runtime.openTargets, <String?>['session:s1']);
    });

    test(
      'refresh failure shows loadFailed(engineUnavailable) with safe text',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        h.runtime.failRefresh = true;
        await h.openWith(exp());
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.engineUnavailable);
        expect(h.surface!.loads, isEmpty);
        expect(h.runtime.openTargets, isEmpty);
        final String detail = h.state.errorDetail ?? '';
        expect(detail, isNotEmpty);
        expect(detail, isNot(contains(kToken)));
        expect(detail, isNot(contains(kBaseUrl)));
        expect(detail, isNot(contains('127.0.0.1')));
        expect(detail, isNot(contains('http://')));
      },
    );

    test('openOfficialUi throwing shows loadFailed(engineUnavailable) without leaking the exception', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.runtime.failOpen = true;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineUnavailable);
      expect(h.surface!.loads, isEmpty);
      for (final OfficialWebState state in h.states) {
        final String detail = state.errorDetail ?? '';
        expect(detail, isNot(contains(kToken)));
        expect(detail, isNot(contains(kBaseUrl)));
        expect(detail, isNot(contains('http://')));
        expect(detail, isNot(contains('127.0.0.1')));
      }
    });

    test(
      'invalid launch data (non-loopback or missing base URL) is never loaded',
      () async {
        final Harness badHost = Harness(
          status: runtimeStatus(baseUrl: 'http://example.com:43210'),
        );
        addTearDown(badHost.dispose);
        await badHost.openWith(exp());
        expect(badHost.state.phase, OfficialWebPhase.loadFailed);
        expect(
          badHost.state.retryReason,
          OfficialWebRetryReason.engineUnavailable,
        );
        expect(badHost.surface!.loads, isEmpty);
        expect(badHost.state.errorDetail, isNot(contains('example.com')));

        final Harness missing = Harness(status: runtimeStatus(baseUrl: null));
        addTearDown(missing.dispose);
        await missing.openWith(exp());
        expect(missing.state.phase, OfficialWebPhase.loadFailed);
        expect(
          missing.state.retryReason,
          OfficialWebRetryReason.engineUnavailable,
        );
        expect(missing.surface!.loads, isEmpty);
      },
    );
  });

  group('page and renderer failures', () {
    test('page load timeout shows loadFailed(pageLoadFailed), ignores late PageFinished and retries', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loading);
      await h.scheduler.advance(const Duration(seconds: 20));
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.surface!.disposeCount, 0);

      // A late PageFinished for the timed-out load is ignored.
      final int contexts = h.surface!.pageContextScripts.length;
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.surface!.pageContextScripts.length, contexts);
      expect(h.surface!.openSessionScripts, isEmpty);

      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.surface!.loads, hasLength(2));
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test('surface.load throwing shows loadFailed(pageLoadFailed)', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.surface!.failLoad = true;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.errorDetail, isNotNull);
      expect(h.state.errorDetail, isNot(contains(kToken)));
      expect(h.state.errorDetail, isNot(contains(kBaseUrl)));
    });

    test('pageFailed shows loadFailed(pageLoadFailed) with a whitelisted code and no URL/token', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      h.surface!.pageFailed(
        'net_-2',
        description: 'failed $kBaseUrl/?token=$kToken path=/secret-session',
      );
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      final String detail = h.state.errorDetail ?? '';
      expect(detail, contains('net_-2'));
      expect(detail, isNot(contains(kToken)));
      expect(detail, isNot(contains('127.0.0.1')));
      expect(detail, isNot(contains('http://')));
      expect(detail, isNot(contains('secret-session')));

      // A hostile code is dropped entirely.
      h.surface!.pageFailed(
        'http://evil.example/$kToken?x=1',
        description: 'boom',
      );
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      final String safe = h.state.errorDetail ?? '';
      expect(safe, isNot(contains('evil')));
      expect(safe, isNot(contains(kToken)));
      expect(safe, isNot(contains('http://')));

      // Retry reloads and can reach ready again.
      await h.controller.retry();
      await pumpEventQueue();
      expect(h.surface!.loads, hasLength(2));
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test(
      'a non-same-origin PageFinished is rejected as a page load failure',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished(uri: Uri.parse('https://example.com/'));
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
        expect(h.state.errorDetail, isNot(contains('example.com')));
        expect(h.surface!.stateProbes, isEmpty);
      },
    );

    test('renderer gone while ready releases the page and retries on a fresh surface', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      old.rendererGone(crashed: true);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.state.overlayVisible, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);

      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.loads, isEmpty);
      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(fresh.loads, hasLength(1));
      expect(fresh.clearStorageCount, 1);
      expect(h.state.expectation.pageGeneration, 2);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.surfaceEpoch, 1);
    });

    test('renderer gone while returned closes the shell but keeps the engine running', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      old.rendererGone();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.expectation.accountId, isEmpty);
      expect(h.state.surfaceEpoch, 1);
      expect(h.state.engineRunning, isTrue);
      expect(h.controller.surface, isNull);
      expect(old.disposeCount, 1);
      expect(old.clearStorageCount, 2);
      expect(h.runtime.leaveCount, 1);
    });

    test(
      'a renderer gone during loading shows loadFailed(rendererGone)',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        final FakeSurface old = h.surface!;
        old.rendererGone();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);
        expect(h.state.engineRunning, isTrue);
        expect(h.state.surfaceEpoch, 1);
        expect(h.controller.surface, isNull);
        expect(old.disposeCount, 1);
      },
    );
  });

  group('system back layering', () {
    test('IME and in-page modal backs are consumed inside the page; unhandled returns to 鲸言', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface surface = h.surface!;

      surface.backOutcome = OfficialWebBackOutcome.imeHidden;
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(surface.pauseCount, 0);
      expect(h.runtime.leaveCount, 0);
      expect(surface.backCount, 1);
      // No Web history navigation was attempted.
      expect(surface.reloadCount, 0);
      expect(surface.scripts.any((s) => s.contains('history.back')), isFalse);

      surface.backOutcome = OfficialWebBackOutcome.webLayerClosed;
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(surface.pauseCount, 0);
      expect(h.runtime.leaveCount, 0);
      expect(surface.backCount, 2);

      surface.backOutcome = OfficialWebBackOutcome.unhandled;
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(surface.pauseCount, 1);
      expect(h.runtime.leaveCount, 1);
      expect(surface.disposeCount, 0);
      expect(surface.backCount, 3);

      // Overlay hidden: the host handles back normally.
      expect(await h.controller.handleSystemBack(), isFalse);
      expect(surface.backCount, 3);
    });

    test('system back on the retry page returns to 鲸言; an IME/modal back stays on the retry page', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: false);
      expect(h.state.phase, OfficialWebPhase.retry);
      final FakeSurface surface = h.surface!;

      surface.backOutcome = OfficialWebBackOutcome.imeHidden;
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.masked, isTrue);
      expect(surface.pauseCount, 0);
      expect(h.runtime.leaveCount, 0);

      surface.backOutcome = OfficialWebBackOutcome.unhandled;
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(surface.pauseCount, 1);
      expect(h.runtime.leaveCount, 1);
      expect(surface.disposeCount, 0);
    });

    test('system back on the load-failed page returns to 鲸言', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.runtime.failRefresh = true;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(await h.controller.handleSystemBack(), isTrue);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      expect(h.state.overlayVisible, isFalse);
      expect(h.runtime.leaveCount, 1);
    });
  });

  group('close', () {
    test('close hides the overlay, releases the page and awaits setEnabled(false, account, mode)', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      await h.controller.close(mode: OfficialCloseMode.cancelTasks);
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.masked, isFalse);
      expect(h.state.expectation.accountId, isEmpty);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(h.phases, contains(OfficialWebPhase.closing));
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(old.calls.sublist(old.calls.length - 2), <String>[
        'clearStorage',
        'dispose',
      ]);
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(h.runtime.setEnabledCalls.single.desired, isFalse);
      expect(h.runtime.setEnabledCalls.single.account, 'acc-1');
      expect(
        h.runtime.setEnabledCalls.single.mode,
        OfficialCloseMode.cancelTasks,
      );
      expect(h.runtime.leaveCount, 0);
      expect(h.runtime.openTargets, hasLength(1));

      // Runtime settles to off: state stays closed.
      h.runtime.emit(
        runtimeStatus(phase: OfficialRuntimePhase.off, activeGeneration: null),
      );
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.engineRunning, isFalse);
      expect(h.state.surfaceEpoch, 1);
    });

    test('close is immediate while the stop request is still settling; stopping statuses do not reopen the failed page', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      h.runtime.setEnabledGate = Completer<ServiceReceipt>();
      final Future<void> closing = h.controller.close();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(
        h.runtime.setEnabledCalls.single.mode,
        OfficialCloseMode.saveProgress,
      );
      // The runtime pushes "stopping" while the stop settles: the shell must
      // not fall back to a failed page.
      h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.stopping));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);

      h.runtime.setEnabledGate!.complete(
        ServiceReceipt(generation: 1, enabled: false),
      );
      await closing;
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.surfaceEpoch, 1);
    });

    test('close from the returned state also releases the page and stops the engine', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      await h.controller.close();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(
        h.runtime.setEnabledCalls.single.mode,
        OfficialCloseMode.saveProgress,
      );
      expect(h.runtime.setEnabledCalls.single.account, 'acc-1');
    });

    test(
      'close while opening before a surface attached still stops the engine',
      () async {
        final Harness h = Harness(attachBefore: false);
        addTearDown(h.dispose);
        await h.openWith(exp());
        expect(h.state.phase, OfficialWebPhase.opening);
        await h.controller.close();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.closed);
        expect(h.runtime.setEnabledCalls, hasLength(1));
        expect(h.runtime.setEnabledCalls.single.account, 'acc-1');
        expect(h.runtime.openTargets, hasLength(1));
      },
    );
  });

  group('surface replacement and lifecycle', () {
    test('a replacement surface while ready releases the old page and re-verifies on the new one', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(old.disposeCount, 1);
      expect(fresh.clearStorageCount, 1);
      expect(fresh.loads, hasLength(1));
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.masked, isTrue);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      expect(h.runtime.openTargets, hasLength(2));

      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(fresh.loads, hasLength(1));
    });

    test('a replacement surface while locating continues on the new surface with a fresh page generation', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      final FakeSurface old = h.surface!;
      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(old.disposeCount, 1);
      expect(fresh.clearStorageCount, 1);
      expect(fresh.loads, hasLength(1));
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test('attachSurface before open and after open both work; a duplicate attach is ignored', () async {
      final Harness before = Harness(attachBefore: true);
      addTearDown(before.dispose);
      await before.openWith(exp());
      expect(before.surface!.loads, hasLength(1));
      before.controller.attachSurface(before.surface!);
      await pumpEventQueue();
      expect(before.surface!.loads, hasLength(1));
      expect(before.surface!.disposeCount, 0);

      final Harness after = Harness(attachBefore: false);
      addTearDown(after.dispose);
      await after.openWith(exp());
      expect(after.state.phase, OfficialWebPhase.opening);
      final FakeSurface surface = after.attach();
      await pumpEventQueue();
      expect(after.state.phase, OfficialWebPhase.loading);
      expect(surface.loads, hasLength(1));
    });

    test(
      'dispose releases the surface, stops listening and is idempotent',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.reachReady();
        final FakeSurface surface = h.surface!;
        await h.controller.dispose();
        expect(h.controller.isDisposed, isTrue);
        expect(surface.disposeCount, 1);
        expect(h.controller.surface, isNull);
        // Status events after dispose are not observed.
        h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.failed));
        await pumpEventQueue();
        expect(h.controller.state.phase, OfficialWebPhase.ready);
        await h.controller.dispose();
        expect(surface.disposeCount, 1);
      },
    );
  });

  group('clearSurfaceForIdentityChange', () {
    test('clears the expectation, releases the surface, bumps the epoch and hides the overlay', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      h.controller.clearSurfaceForIdentityChange();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.expectation.accountId, isEmpty);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(old.clearStorageCount, 2);
      expect(old.disposeCount, 1);
      expect(h.state.engineRunning, isTrue);
      expect(h.runtime.leaveCount, 0);
      expect(h.runtime.openTargets, hasLength(1));

      // Opening the new identity builds a fresh page with cleared storage.
      await h.openWith(exp(aiId: 'ai-2', sessionId: 's2'));
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.expectation.requestId, 'req-2');
      expect(h.state.expectation.pageGeneration, 2);
      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.clearStorageCount, 1);
      expect(fresh.loads, hasLength(1));
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's2');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test('cancels an in-flight attempt so its late callbacks cannot reveal', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      final FakeSurface old = h.surface!;
      h.controller.clearSurfaceForIdentityChange();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(old.disposeCount, 1);
      // Even if the old page's messages arrive, the shell is closed and has no
      // expectation to match.
      old.emit(
        OfficialWebSurfaceBridgeMessage(
          'JingyuOfficialWebState',
          jsonEncode(<String, Object?>{
            'kind': 'state',
            'requestId': 'req-1',
            'pageGeneration': 1,
            'actualSessionId': 's1',
            'workspaceReady': true,
            'historyReady': true,
          }),
        ),
      );
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.inputAllowed, isFalse);
    });
  });

  group('redaction and safe state', () {
    test('no recorded state ever exposes the launch token, a full URL or page text', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      // Walk through the failure paths that produce user-visible error text.
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.returned);
      await h.controller.open(exp(accountId: 'acc-1'));
      await pumpEventQueue();
      // Old view was released on the account change while returned; this open
      // fails account validation against the running account.
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);

      for (final OfficialWebState state in h.states) {
        final String detail = state.errorDetail ?? '';
        for (final String secret in <String>[
          kToken,
          kToken2,
          kBaseUrl,
          '127.0.0.1',
          'http://',
          'https://',
          'session:s1',
        ]) {
          expect(
            detail.contains(secret),
            isFalse,
            reason: 'errorDetail leaked "$secret": $detail',
          );
        }
        final String text = state.toString();
        expect(text.contains(kToken), isFalse);
        expect(text.contains('127.0.0.1'), isFalse);
      }
      // The launch URL only ever lives in the surface load call, never state.
      expect(h.state.expectation.toString().contains(kToken), isFalse);
      expect(h.state.expectation.toString().contains('http://'), isFalse);
    });
  });

  group('review hardening: strict ids, activeGeneration, fresh reveal, storage clear', () {
    test(
      'capabilities missing or mistyped requestId/pageGeneration are ignored',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        await h.pageFinished();
        final OfficialUiExpectation current = h.state.expectation;

        // Missing ids.
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
        });
        expect(h.surface!.openSessionScripts, isEmpty);
        expect(h.surface!.goBridgeScripts, isEmpty);
        expect(h.state.phase, OfficialWebPhase.locating);

        // Mistyped, stale or off-by-one ids.
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
          'requestId': 7,
          'pageGeneration': current.pageGeneration,
        });
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
          'requestId': current.requestId,
          'pageGeneration': '${current.pageGeneration}',
        });
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
          'requestId': current.requestId,
          'pageGeneration': current.pageGeneration + 1,
        });
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
          'requestId': 'req-0',
          'pageGeneration': current.pageGeneration,
        });
        expect(h.surface!.openSessionScripts, isEmpty);
        expect(h.surface!.goBridgeScripts, isEmpty);
        expect(h.state.phase, OfficialWebPhase.locating);

        // Exact current ids: the locate call is dispatched.
        await h.sendRawCaps(<String, Object?>{
          'openSession': true,
          'goBridge': false,
          'requestId': current.requestId,
          'pageGeneration': current.pageGeneration,
        });
        expect(h.surface!.openSessionScripts, hasLength(1));
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
      },
    );

    test(
      'a running status without activeGeneration never opens a page or reveals',
      () async {
        final Harness h = Harness(
          status: runtimeStatus(activeGeneration: null, generation: 9),
        );
        addTearDown(h.dispose);
        await h.openWith(exp());
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.engineUnavailable);
        expect(h.state.engineRunning, isTrue);
        expect(h.state.masked, isTrue);
        expect(h.surface!.loads, isEmpty);
        expect(h.runtime.openTargets, isEmpty);
        expect(h.state.expectation.runtimeGeneration, isNull);
        expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
      },
    );

    test('losing activeGeneration while locating rebuilds and fails instead of revealing', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      expect(h.state.phase, OfficialWebPhase.locating);

      h.runtime.emit(runtimeStatus(activeGeneration: null, generation: 9));
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineUnavailable);
      expect(h.state.masked, isTrue);
      expect(h.state.surfaceEpoch, 1);
      expect(h.surface!.disposeCount, 1);
      expect(h.surface!.clearStorageCount, 2);
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
    });

    test('a ready observation is not revealed when the fresh runtime read shows the engine stopping', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);

      // The page reports full evidence, but the live runtime has already moved
      // to stopping (set without pushing a status event).
      h.runtime.current = runtimeStatus(phase: OfficialRuntimePhase.stopping);
      await h.sendState(actualSessionId: 's1');
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.engineRunning, isFalse);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
    });

    test('a ready observation is not revealed when the fresh runtime read shows another account', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);

      h.runtime.current = runtimeStatus(account: 'acc-2');
      await h.sendState(actualSessionId: 's1');
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);
      expect(h.state.engineRunning, isTrue);
      expect(h.state.masked, isTrue);
      expect(h.state.surfaceEpoch, 1);
    });

    test('a failed runtime refresh at the reveal gate keeps the mask up until the locate timeout', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      h.runtime.failRefresh = true;
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.timeout);
      expect(h.state.masked, isTrue);
    });

    test(
      'a failed storage clear blocks loading the next identity page',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.reachReady();
        await h.controller.returnToJingyan();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.returned);
        final int readyBefore = h.states
            .where((s) => s.phase == OfficialWebPhase.ready)
            .length;
        final FakeSurface old = h.surface!;

        // New identity while returned: the old page is released, a new surface
        // is needed and its storage must be cleared before any load.
        await h.openWith(exp(aiId: 'ai-2', aiName: '另一个 AI', sessionId: 's2'));
        expect(h.state.phase, OfficialWebPhase.opening);
        expect(old.disposeCount, 1);
        // The new surface fails to clear its storage: attachSurface starts the
        // pending load immediately, so the failure must be configured up front.
        final FakeSurface fresh = FakeSurface()..failClear = true;
        h.attach(fresh);
        await pumpEventQueue();

        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
        expect(h.state.masked, isTrue);
        expect(h.state.errorDetail, '无法清理官方界面缓存，已停止加载。');
        expect(
          fresh.loads,
          isEmpty,
          reason: 'no URL may be loaded on top of stale storage',
        );
        expect(h.state.errorDetail, isNot(contains(kToken)));
        expect(fresh.clearStorageCount, 1);
        expect(fresh.disposeCount, 0);
        expect(h.controller.surface, same(fresh));
        expect(
          h.states.where((s) => s.phase == OfficialWebPhase.ready).length,
          readyBefore,
        );
        // Old identity's surface was cleared and disposed before the new one.
        expect(old.clearStorageCount, 2);
        expect(old.disposeCount, 1);

        // Retry clears again (now succeeding) before loading the new page.
        fresh.failClear = false;
        await h.controller.retry();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loading);
        expect(fresh.clearStorageCount, 2);
        expect(fresh.loads, hasLength(1));
        expect(fresh.loads.single.toString(), '$kBaseUrl/?token=$kToken');
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's2');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.state.expectation.aiId, 'ai-2');
      },
    );

    test(
      'a failed storage clear blocks the retry after renderer recovery',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.reachReady();
        final int readyBefore = h.states
            .where((s) => s.phase == OfficialWebPhase.ready)
            .length;
        final FakeSurface old = h.surface!;
        old.rendererGone();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);
        expect(h.state.surfaceEpoch, 1);
        expect(old.disposeCount, 1);
        expect(old.clearStorageCount, 2);

        final FakeSurface fresh = h.attach();
        fresh.failClear = true;
        await pumpEventQueue();
        expect(fresh.loads, isEmpty);
        await h.controller.retry();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loadFailed);
        expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
        expect(h.state.errorDetail, '无法清理官方界面缓存，已停止加载。');
        expect(fresh.clearStorageCount, 1);
        expect(fresh.loads, isEmpty);
        expect(h.state.masked, isTrue);
        expect(
          h.states.where((s) => s.phase == OfficialWebPhase.ready).length,
          readyBefore,
        );

        fresh.failClear = false;
        await h.controller.retry();
        await pumpEventQueue();
        expect(h.state.phase, OfficialWebPhase.loading);
        expect(fresh.clearStorageCount, 2);
        expect(fresh.loads, hasLength(1));
        await h.pageFinished();
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
      },
    );
  });

  group('review hardening round 2: mask-first teardown, close ordering, attempt-bound Go bridge, renderer blank surface, document clear', () {
    test('an account change masks the ready page immediately while the teardown is gated', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      final int clearBefore = old.clearStorageCount;
      old.clearGate = Completer<void>();

      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      // Synchronous: the masked failure page is published before any await.
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.state.overlayVisible, isTrue);
      // The teardown is in flight: clear started, dispose not yet.
      expect(old.clearStorageCount, clearBefore + 1);
      expect(old.disposeCount, 0);

      old.clearGate!.complete();
      await pumpEventQueue();
      expect(old.disposeCount, 1);
      expect(h.state.surfaceEpoch, 1);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.identityMismatch);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
    });

    test('a runtime generation change masks the page immediately while the teardown is gated', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      old.clearGate = Completer<void>();

      h.runtime.emit(
        runtimeStatus(
          generation: 2,
          activeGeneration: 2,
          baseUrl: kBaseUrl2,
          launchToken: kToken2,
        ),
      );
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.state.retryReason, isNull);
      expect(old.disposeCount, 0);

      old.clearGate!.complete();
      await pumpEventQueue();
      expect(old.disposeCount, 1);
      expect(h.state.surfaceEpoch, 1);
      // Still masked while the fresh page generation is awaited.
      expect(h.state.phase, OfficialWebPhase.opening);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
    });

    test('engine stopping masks the ready page immediately while the teardown is gated', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      old.clearGate = Completer<void>();

      h.runtime.emit(runtimeStatus(phase: OfficialRuntimePhase.stopping));
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.engineRunning, isFalse);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(old.disposeCount, 0);

      old.clearGate!.complete();
      await pumpEventQueue();
      expect(old.disposeCount, 1);
      expect(h.state.surfaceEpoch, 1);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(h.state.masked, isTrue);
    });

    test('close during a gated teardown waits for the release and cannot be overwritten', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      old.clearGate = Completer<void>();
      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      expect(h.state.phase, OfficialWebPhase.loadFailed);

      final Future<void> closing = h.controller.close();
      await pumpEventQueue();
      // Close owns the state: still closing, engine stop not requested yet.
      expect(h.state.phase, OfficialWebPhase.closing);
      expect(h.state.overlayVisible, isFalse);
      expect(h.state.inputAllowed, isFalse);
      expect(h.runtime.setEnabledCalls, isEmpty);

      old.clearGate!.complete();
      await closing;
      await pumpEventQueue();
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(h.runtime.setEnabledCalls.single.desired, isFalse);
      expect(h.runtime.setEnabledCalls.single.account, 'acc-1');
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(old.disposeCount, 1);

      // No late teardown / status overwrite after close.
      h.runtime.emit(runtimeStatus(account: 'acc-2'));
      h.runtime.emit(runtimeStatus());
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(h.runtime.openTargets, hasLength(1));
    });

    test('close during a gated generation rebuild does not open a new page and is not overwritten', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      old.clearGate = Completer<void>();
      h.runtime.emit(
        runtimeStatus(
          generation: 2,
          activeGeneration: 2,
          baseUrl: kBaseUrl2,
          launchToken: kToken2,
        ),
      );
      expect(h.state.phase, OfficialWebPhase.opening);

      final Future<void> closing = h.controller.close();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closing);
      expect(h.runtime.openTargets, hasLength(1));
      expect(h.runtime.setEnabledCalls, isEmpty);

      old.clearGate!.complete();
      await closing;
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.closed);
      expect(h.state.overlayVisible, isFalse);
      expect(h.runtime.openTargets, hasLength(1));
      expect(h.runtime.setEnabledCalls, hasLength(1));
      expect(old.disposeCount, 1);
    });

    test('a late Go bridge result from a previous attempt is ignored', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: true);
      expect(h.surface!.goBridgeScripts, hasLength(1));
      await h.sendGoState('s1');
      // Attempt 1 times out without history evidence.
      await h.scheduler.advance(const Duration(seconds: 12));
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.timeout);

      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.surface!.loads, hasLength(2));
      // Late failure / state from attempt 1's hop arrives while the new attempt
      // is still loading: it must not fail the new attempt.
      await h.sendGoOpen(ok: false, step: 'session');
      await h.sendGoState('s-old');
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.retryReason, isNull);

      await h.pageFinished();
      await h.sendCaps(openSession: false, goBridge: true);
      expect(h.surface!.goBridgeScripts, hasLength(2));
      await h.sendGoOpen(ok: true);
      await h.sendGoState('s1');
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
    });

    test('an openResult from an older pageGeneration is ignored', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.openWith(exp());
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      final OfficialUiExpectation current = h.state.expectation;
      h.surface!.bridge('JingyuOfficialWebState', <String, Object?>{
        'kind': 'openResult',
        'requestId': current.requestId,
        'pageGeneration': current.pageGeneration - 1,
        'ok': false,
        'step': 'session',
        'via': 'openSession',
      });
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.state.retryReason, isNull);

      // A result without a page generation is still judged by its request id.
      await h.sendOpenResult(ok: false, via: 'openSession', step: 'session');
      expect(h.state.phase, OfficialWebPhase.retry);
      expect(h.state.retryReason, OfficialWebRetryReason.targetMissing);
    });

    test('rendererGone discards even a blank kept surface so the retry never loads a dead view', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface first = h.surface!;
      first.rendererGone();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);
      expect(h.state.surfaceEpoch, 1);
      expect(h.controller.surface, isNull);
      expect(first.disposeCount, 1);

      final FakeSurface blank = h.attach();
      await pumpEventQueue();
      expect(blank.loads, isEmpty);
      blank.rendererGone();
      await pumpEventQueue();
      expect(blank.disposeCount, 1);
      expect(h.state.surfaceEpoch, 2);
      expect(h.controller.surface, isNull);
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);

      final FakeSurface fresh = h.attach();
      await h.controller.retry();
      await pumpEventQueue();
      expect(fresh.loads, hasLength(1));
      expect(fresh.clearStorageCount, 1);
      await h.pageFinished();
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.surfaceEpoch, 2);
    });

    test('a surface discarded without a confirmed clean makes the next surface run the document-clear flow', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      await h.reachReady();
      final FakeSurface old = h.surface!;
      final int oldClearsBefore = old.clearStorageCount;

      // A dead/dropped renderer cannot confirm its origin is clean: its
      // clearStorage reports needsDocumentClear (true).
      old.alwaysNeedsDocumentClear = true;
      old.rendererGone();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.rendererGone);
      expect(h.state.surfaceEpoch, 1);
      expect(old.disposeCount, 1);
      expect(old.clearStorageCount, oldClearsBefore + 1);

      // The new surface's native clear reports clean (false), but the previous
      // release was unconfirmed: never trust it, run load → clear → reload.
      final FakeSurface fresh = h.attach();
      await pumpEventQueue();
      expect(fresh.clearStorageCount, 0);
      await h.controller.retry();
      await pumpEventQueue();
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(fresh.loads, hasLength(1));
      expect(fresh.clearStorageCount, 1);
      expect(h.state.masked, isTrue);

      await h.pageFinished();
      expect(fresh.clearStorageCount, 2);
      expect(fresh.reloadCount, 1);
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.masked, isTrue);
      expect(fresh.capabilityProbes, isEmpty);
      expect(fresh.stateProbes, isEmpty);
      expect(fresh.openSessionScripts, isEmpty);

      fresh.pageStarted();
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(fresh.reloadCount, 1);
    });

    test('needsDocumentClear defers locating until the same-origin clear and one reload', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      // The first clear (before load) reports that a document clear is still
      // needed; the second one (same-origin document present) reports clean.
      h.surface!.needsDocumentClearTimes = 1;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.surface!.loads, hasLength(1));
      expect(h.surface!.clearStorageCount, 1);

      // First PageFinished: clear inside the document and reload once; no
      // probes and no locating on the pre-reload document.
      await h.pageFinished();
      expect(h.surface!.clearStorageCount, 2);
      expect(h.surface!.reloadCount, 1);
      expect(h.state.phase, OfficialWebPhase.loading);
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.surface!.pageContextScripts, isEmpty);
      expect(h.surface!.capabilityProbes, isEmpty);
      expect(h.surface!.stateProbes, isEmpty);
      expect(h.surface!.openSessionScripts, isEmpty);

      // The reloaded document continues the normal flow; only now can it reveal.
      h.surface!.pageStarted();
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.locating);
      expect(h.surface!.reloadCount, 1);
      expect(h.surface!.loads, hasLength(1));
      await h.sendCaps(openSession: true);
      await h.sendState(actualSessionId: 's1');
      expect(h.state.phase, OfficialWebPhase.ready);
      expect(h.state.masked, isFalse);
      expect(h.surface!.reloadCount, 1);
    });

    test('a document clear that still needs clearing after the reload stops on the failure page', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.surface!.alwaysNeedsDocumentClear = true;
      await h.openWith(exp());
      expect(h.state.phase, OfficialWebPhase.loading);
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.errorDetail, '无法清理官方界面缓存，已停止加载。');
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.surface!.reloadCount, 0);
      expect(h.surface!.clearStorageCount, 2);
      expect(h.surface!.capabilityProbes, isEmpty);
      expect(h.surface!.stateProbes, isEmpty);
      // No reload loop: a later PageFinished does not clear or reload again.
      h.surface!.pageStarted();
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.surface!.reloadCount, 0);
      expect(h.surface!.clearStorageCount, 2);
      expect(h.states.any((s) => s.phase == OfficialWebPhase.ready), isFalse);
    });

    test('a document clear that throws inside the document stops on the failure page', () async {
      final Harness h = Harness();
      addTearDown(h.dispose);
      h.surface!.needsDocumentClearTimes = 1;
      await h.openWith(exp());
      h.surface!.failClear = true;
      await h.pageFinished();
      expect(h.state.phase, OfficialWebPhase.loadFailed);
      expect(h.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(h.state.errorDetail, '无法清理官方界面缓存，已停止加载。');
      expect(h.state.masked, isTrue);
      expect(h.state.inputAllowed, isFalse);
      expect(h.surface!.reloadCount, 0);
      expect(h.surface!.stateProbes, isEmpty);
    });

    test(
      'a clean clear result loads and locates without an extra reload',
      () async {
        final Harness h = Harness();
        addTearDown(h.dispose);
        await h.openWith(exp());
        expect(h.surface!.clearStorageCount, 1);
        await h.pageFinished();
        expect(h.surface!.reloadCount, 0);
        expect(h.surface!.clearStorageCount, 1);
        expect(h.state.phase, OfficialWebPhase.locating);
        expect(h.surface!.capabilityProbes, hasLength(1));
        await h.sendCaps(openSession: true);
        await h.sendState(actualSessionId: 's1');
        expect(h.state.phase, OfficialWebPhase.ready);
        expect(h.surface!.reloadCount, 0);
      },
    );
  });

  group('OfficialRuntimeAdapter', () {
    test(
      'delegates every runtime call to the G1 OfficialRuntimeClient',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const MethodChannel channel = MethodChannel(
          OfficialRuntimeClient.channelName,
        );
        final List<MethodCall> calls = <MethodCall>[];
        Map<String, Object?> statusMap() => <String, Object?>{
          'phase': 'running',
          'desiredEnabled': true,
          'account': 'acc-1',
          'generation': 3,
          'activeGeneration': 3,
          'installedVersion': '1.2.3',
          'baseUrl': kBaseUrl,
          'launchToken': kToken,
          'pageOpen': false,
          'pageTarget': null,
          'error': null,
          'exitEvidence': null,
          'stopTimedOut': false,
          'installProgress': null,
          'runningTasks': 1,
          'pendingApprovals': 0,
          'queuedTasks': 2,
          'updatedAtMs': 1234,
        };

        final TestDefaultBinaryMessenger messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
          calls.add(call);
          switch (call.method) {
            case 'status':
              return statusMap();
            case 'openOfficialUi':
              return <String, Object?>{'open': true};
            case 'leaveOfficialUi':
              return <String, Object?>{'open': false};
            case 'setEnabled':
              return <String, Object?>{'generation': 3, 'enabled': false};
            case 'retryStop':
              return <String, Object?>{'generation': 3, 'enabled': false};
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        final OfficialRuntimeClient client = OfficialRuntimeClient(
          channel: channel,
        );
        final OfficialRuntimeAdapter adapter = OfficialRuntimeAdapter(client);
        addTearDown(client.dispose);

        final List<OfficialRuntimeStatus> seen = <OfficialRuntimeStatus>[];
        final StreamSubscription<OfficialRuntimeStatus> sub = adapter.statuses
            .listen(seen.add);
        addTearDown(sub.cancel);

        final OfficialRuntimeStatus refreshed = await adapter.refresh();
        expect(refreshed.phase, OfficialRuntimePhase.running);
        expect(refreshed.account, 'acc-1');
        expect(refreshed.runningTasks, 1);
        expect(refreshed.queuedTasks, 2);
        expect(adapter.lastStatus?.generation, 3);
        await pumpEventQueue();
        expect(seen, hasLength(1));

        final OpenUiReceipt open = await adapter.openOfficialUi('session:s1');
        expect(open.open, isTrue);
        expect(calls.last.method, 'openOfficialUi');
        expect(calls.last.arguments, <String, Object?>{'target': 'session:s1'});
        expect(await adapter.openOfficialUi(), isA<OpenUiReceipt>());
        expect(calls.last.arguments, isNull);

        final LeaveUiReceipt leave = await adapter.leaveOfficialUi();
        expect(leave.open, isFalse);
        expect(calls.last.method, 'leaveOfficialUi');

        final ServiceReceipt stop = await adapter.setEnabled(
          false,
          'acc-1',
          closeMode: OfficialCloseMode.cancelTasks,
        );
        expect(stop.enabled, isFalse);
        expect(calls.last.method, 'setEnabled');
        expect(calls.last.arguments, <String, Object?>{
          'desired': false,
          'account': 'acc-1',
          'closeMode': 'cancel_tasks',
        });

        final ServiceReceipt retried = await adapter.retryStop();
        expect(retried.generation, 3);
        expect(calls.last.method, 'retryStop');
      },
    );
  });
}
