// R3/G2 official web shell widget tests.
//
// Everything runs against a fake runtime port, a fake page surface and a
// manual scheduler: no real platform channel, network or timer is touched.
// The fake surface simulates the trusted DSH client extension closely enough
// (page context, capability/state reports, openSession) that the real
// controller's readiness proof is exercised end to end.
import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

// ---------------------------------------------------------------------------
// Shared fakes (also imported by official_web_entry_test.dart / captures)
// ---------------------------------------------------------------------------

/// Builds a typed G1 runtime status for tests. `desiredEnabled` defaults to
/// the on-phase of the switch; `activeGeneration` defaults to [generation]
/// for running/stopping/starting.
OfficialRuntimeStatus fakeRuntimeStatus({
  String phase = 'off',
  bool? desiredEnabled,
  String? account = 'owner-1',
  int generation = 0,
  int? activeGeneration,
  bool useActiveGeneration = true,
  String? baseUrl = 'http://127.0.0.1:4567/',
  String? launchToken = 'test-launch-token',
  bool pageOpen = false,
  String? pageTarget,
  OfficialRuntimeError? error,
  bool stopTimedOut = false,
  int runningTasks = 0,
  int pendingApprovals = 0,
  int queuedTasks = 0,
}) {
  final bool on =
      phase == 'installing' ||
      phase == 'starting' ||
      phase == 'running' ||
      phase == 'stopping';
  final int? active = !useActiveGeneration
      ? activeGeneration
      : (phase == 'off' || phase == 'failed' || phase == 'interrupted')
      ? null
      : (activeGeneration ?? generation);
  final bool needsLaunch = phase == 'running' || phase == 'stopping';
  return OfficialRuntimeStatus(
    phase: OfficialRuntimePhase.parse(phase),
    desiredEnabled: desiredEnabled ?? on,
    account: account,
    generation: generation,
    activeGeneration: active,
    installedVersion: 'runtime-1',
    baseUrl: needsLaunch ? baseUrl : null,
    launchToken: needsLaunch ? launchToken : null,
    pageOpen: pageOpen,
    pageTarget: pageTarget,
    error: error,
    exitEvidence: null,
    stopTimedOut: stopTimedOut,
    installProgress: null,
    runningTasks: runningTasks,
    pendingApprovals: pendingApprovals,
    queuedTasks: queuedTasks,
    updatedAtMs: 1000,
  );
}

/// Manual clock/timer for the controller. Time only moves on [advance].
class ManualScheduler implements OfficialWebScheduler {
  int _now = 0;
  final List<ManualTimer> timers = <ManualTimer>[];

  @override
  int nowMs() => _now;

  @override
  OfficialWebTimer schedule(Duration delay, void Function() callback) {
    final ManualTimer timer = ManualTimer(_now + delay.inMilliseconds, callback);
    timers.add(timer);
    return timer;
  }

  /// Fires every timer due within [duration], in order; callbacks may schedule
  /// new timers.
  void advance(Duration duration) {
    final int target = _now + duration.inMilliseconds;
    while (true) {
      timers.removeWhere((ManualTimer t) => t.cancelled);
      timers.sort((ManualTimer a, ManualTimer b) => a.at.compareTo(b.at));
      if (timers.isEmpty || timers.first.at > target) break;
      final ManualTimer timer = timers.removeAt(0);
      _now = timer.at;
      timer.callback();
    }
    _now = target;
  }

  /// Fires the single earliest pending timer if it is due within [duration].
  bool fireNext(Duration duration) {
    timers.removeWhere((ManualTimer t) => t.cancelled);
    timers.sort((ManualTimer a, ManualTimer b) => a.at.compareTo(b.at));
    if (timers.isEmpty) return false;
    final ManualTimer timer = timers.first;
    if (timer.at > _now + duration.inMilliseconds) return false;
    timers.removeAt(0);
    _now = timer.at;
    timer.callback();
    return true;
  }

  int get pendingCount => timers.where((ManualTimer t) => !t.cancelled).length;

  void cancelAll() {
    for (final ManualTimer t in timers) {
      t.cancelled = true;
    }
    timers.clear();
  }
}

class ManualTimer implements OfficialWebTimer {
  ManualTimer(this.at, this.callback);

  final int at;
  final void Function() callback;
  bool cancelled = false;

  @override
  void cancel() {
    cancelled = true;
  }
}

typedef SetEnabledCall = ({
  bool desired,
  String account,
  OfficialCloseMode closeMode,
});

/// Fake G1 official runtime port with a realistic enable/stop flow.
class FakeOfficialRuntime implements OfficialWebRuntime {
  FakeOfficialRuntime();

  OfficialRuntimeStatus? _last;
  final StreamController<OfficialRuntimeStatus> _statuses =
      StreamController<OfficialRuntimeStatus>.broadcast();
  final List<SetEnabledCall> setEnabledCalls = <SetEnabledCall>[];
  final List<String?> openTargets = <String?>[];
  int leaveCalls = 0;
  int refreshCalls = 0;
  int retryStopCalls = 0;
  bool openUiAccepted = true;

  /// When set, `refresh()` throws this instead of returning the last status.
  Object? refreshError;

  /// When true, a successful enable settles while the runtime is still
  /// `stopping` with an `enabled: true` receipt (the G1 pitfall).
  bool enableLandsInStopping = false;

  /// When true, enabling ends in `failed` with [enableError].
  bool enableFails = false;
  OfficialRuntimeError enableError = const OfficialRuntimeError(
    code: 'driver_unavailable',
    message: '本机官方运行时驱动不可用',
  );

  /// When true, disabling ends with `stopping` + `stopTimedOut`.
  bool stopTimesOut = false;

  /// When true, `retryStop()` succeeds and takes the runtime `off`.
  bool retryStopSucceeds = true;

  /// When true, `retryStop()` still ends in a timed-out stop.
  bool retryStopTimesOut = false;

  /// Optional scripted `setEnabled` (still recorded in [setEnabledCalls]).
  Future<ServiceReceipt> Function(
    FakeOfficialRuntime runtime,
    bool desired,
    String account,
    OfficialCloseMode closeMode,
  )?
  customSetEnabled;

  @override
  OfficialRuntimeStatus? get lastStatus => _last;

  @override
  Stream<OfficialRuntimeStatus> get statuses => _statuses.stream;

  /// Publishes a status on the stream (and makes it the last status).
  void emit(OfficialRuntimeStatus status) {
    _last = status;
    if (!_statuses.isClosed) _statuses.add(status);
  }

  @override
  Future<OfficialRuntimeStatus> refresh() async {
    refreshCalls++;
    final Object? error = refreshError;
    if (error != null) throw error;
    return _last ?? fakeRuntimeStatus(account: null, generation: 0);
  }

  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) async {
    openTargets.add(target);
    return OpenUiReceipt(open: openUiAccepted);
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
    setEnabledCalls.add((
      desired: desired,
      account: account,
      closeMode: closeMode,
    ));
    final custom = customSetEnabled;
    if (custom != null) return custom(this, desired, account, closeMode);
    if (desired) {
      final int generation = (_last?.generation ?? 0) + 1;
      emit(
        fakeRuntimeStatus(
          phase: 'starting',
          account: account,
          generation: generation,
          activeGeneration: generation,
          desiredEnabled: true,
        ),
      );
      if (enableFails) {
        emit(
          fakeRuntimeStatus(
            phase: 'failed',
            account: account,
            generation: generation,
            activeGeneration: null,
            desiredEnabled: false,
            error: enableError,
          ),
        );
        return ServiceReceipt(generation: generation, enabled: false);
      }
      if (enableLandsInStopping) {
        emit(
          fakeRuntimeStatus(
            phase: 'stopping',
            account: account,
            generation: generation,
            activeGeneration: generation,
            desiredEnabled: true,
            stopTimedOut: false,
          ),
        );
        return ServiceReceipt(generation: generation, enabled: true);
      }
      emit(
        fakeRuntimeStatus(
          phase: 'running',
          account: account,
          generation: generation,
          activeGeneration: generation,
          desiredEnabled: true,
        ),
      );
      return ServiceReceipt(generation: generation, enabled: true);
    }
    final int generation = _last?.activeGeneration ?? _last?.generation ?? 0;
    emit(
      fakeRuntimeStatus(
        phase: 'stopping',
        account: account,
        generation: generation,
        activeGeneration: generation,
        desiredEnabled: false,
        stopTimedOut: false,
      ),
    );
    if (stopTimesOut) {
      emit(
        fakeRuntimeStatus(
          phase: 'stopping',
          account: account,
          generation: generation,
          activeGeneration: generation,
          desiredEnabled: false,
          stopTimedOut: true,
        ),
      );
      return ServiceReceipt(generation: generation, enabled: true);
    }
    emit(
      fakeRuntimeStatus(
        phase: 'off',
        account: account,
        generation: generation,
        activeGeneration: null,
        desiredEnabled: false,
      ),
    );
    return ServiceReceipt(generation: generation, enabled: false);
  }

  @override
  Future<ServiceReceipt> retryStop() async {
    retryStopCalls++;
    final int generation = _last?.generation ?? 0;
    final String account = _last?.account ?? 'owner-1';
    if (!retryStopSucceeds || retryStopTimesOut) {
      emit(
        fakeRuntimeStatus(
          phase: 'stopping',
          account: account,
          generation: generation,
          activeGeneration: generation,
          desiredEnabled: false,
          stopTimedOut: true,
        ),
      );
      return ServiceReceipt(generation: generation, enabled: true);
    }
    emit(
      fakeRuntimeStatus(
        phase: 'off',
        account: account,
        generation: generation,
        activeGeneration: null,
        desiredEnabled: false,
      ),
    );
    return ServiceReceipt(generation: generation, enabled: false);
  }

  Future<void> close() async {
    await _statuses.close();
  }
}

/// Fake WebView surface plus a tiny simulation of the trusted DSH client
/// extension (page context, capability/state reports, openSession).
///
/// The in-page [draft] is deliberately never cleared by a return/re-enter:
/// if the shell rebuilt or reloaded the page the test would lose it.
class FakeOfficialWebSurface implements OfficialWebSurface {
  FakeOfficialWebSurface({this.label = 'fake-surface'});

  final String label;

  /// Single-subscription, like the real Android surface stream (the controller
  /// listens for the surface's whole life).
  final StreamController<OfficialWebSurfaceEvent> _events =
      StreamController<OfficialWebSurfaceEvent>();
  final List<Uri> loads = <Uri>[];
  final List<String> evaluates = <String>[];
  int reloads = 0;
  int pauses = 0;
  int resumes = 0;
  int clearStorages = 0;
  Completer<void>? clearGate;
  int disposes = 0;
  int systemBacks = 0;
  OfficialWebBackOutcome backOutcome = OfficialWebBackOutcome.unhandled;

  /// In-page draft content; untouched across return/re-enter.
  String draft = '';

  bool autoFinishLoads = true;
  bool answerProbes = true;
  bool openSessionSupported = true;
  bool goBridgeSupported = false;
  bool openSessionSucceeds = true;
  bool goBridgeSucceeds = true;

  /// The session the simulated page currently shows.
  String? pageSessionId;
  bool workspaceReady = true;
  bool historyReady = true;
  int observedBoundary = 0;

  /// G3b: session generation reported with the page state (target readiness);
  /// null keeps the G2 tests unchanged.
  int? sessionGeneration;

  /// When true, the next [clearStorage] reports that a second pass is needed
  /// (the platform has no same-origin document yet); later calls report false.
  bool storageNeedsSecondPass = false;

  final List<String> openSessionCalls = <String>[];
  final List<String> goBridgeCalls = <String>[];
  String? requestId;
  int? pageGeneration;

  bool get isDisposed => disposes > 0;

  @override
  Stream<OfficialWebSurfaceEvent> get events => _events.stream;

  void _emit(OfficialWebSurfaceEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  Future<void> load(Uri launchUri) async {
    loads.add(launchUri);
    if (autoFinishLoads) {
      scheduleMicrotask(() => _emit(OfficialWebPageFinished(launchUri)));
    }
  }

  /// Simulates the main frame finishing (used when [autoFinishLoads] is off).
  void finishLoad({Uri? uri}) {
    _emit(
      OfficialWebPageFinished(
        uri ?? (loads.isEmpty ? Uri.parse('http://127.0.0.1:4567/') : loads.last),
      ),
    );
  }

  void pageFailed({String code = 'net::ERR_FAILED', String description = 'load failed'}) {
    _emit(
      OfficialWebPageFailed(
        code: code,
        description: description,
        uri: loads.isEmpty ? null : loads.last,
      ),
    );
  }

  void rendererGone({bool crashed = true}) {
    _emit(OfficialWebRendererGone(crashed: crashed));
  }

  void post(String channel, Map<String, Object?> payload) {
    _emit(OfficialWebSurfaceBridgeMessage(channel, jsonEncode(payload)));
  }

  /// Posts a page-state report for the current request context.
  void postState({
    bool? workspace,
    bool? history,
    int? boundary,
    String? sessionId,
    bool echoContext = true,
  }) {
    post('JingyuOfficialWebState', <String, Object?>{
      'kind': 'state',
      if (echoContext) 'requestId': requestId,
      if (echoContext) 'pageGeneration': pageGeneration,
      'actualSessionId': sessionId ?? pageSessionId,
      if (sessionGeneration != null) 'sessionGeneration': sessionGeneration,
      'workspaceReady': workspace ?? workspaceReady,
      'historyReady': history ?? historyReady,
      'observedBoundary': boundary ?? observedBoundary,
    });
  }

  @override
  Future<void> reload() async {
    reloads++;
    final Uri uri = loads.isEmpty
        ? Uri.parse('http://127.0.0.1:4567/')
        : loads.last;
    loads.add(uri);
    if (autoFinishLoads) {
      scheduleMicrotask(() => _emit(OfficialWebPageFinished(uri)));
    }
  }

  @override
  Future<void> evaluate(String script) async {
    evaluates.add(script);
    // The page context is written before the probes; remember it even when
    // probes are muted so a later poll reports the right request/page.
    final RegExpMatch? ctx = RegExp(
      r'__jingyuPage\s*=\s*\{\s*requestId:\s*"([^"]+)",\s*pageGeneration:\s*(\d+)\s*\}',
    ).firstMatch(script);
    if (ctx != null) {
      requestId = ctx.group(1);
      pageGeneration = int.parse(ctx.group(2)!);
      return;
    }
    if (!answerProbes) return;
    if (script.contains("kind: 'standaloneHome'")) {
      post('JingyuOfficialWebState', <String, Object?>{
        'kind': 'standaloneHome',
        'requestId': requestId,
        'pageGeneration': pageGeneration,
        'pageLoaded': true,
        'interactive': true,
        'tokenCleared': true,
      });
      return;
    }
    if (script.contains("kind: 'capabilities'")) {
      post('JingyuOfficialWebState', <String, Object?>{
        'kind': 'capabilities',
        'openSession': openSessionSupported,
        'goBridge': goBridgeSupported,
        'requestId': requestId,
        'pageGeneration': pageGeneration,
      });
      return;
    }
    if (script.contains('__jyNormalizeState')) {
      postState();
      return;
    }
    if (script.contains('ext.openSession(sessionId, requestId)')) {
      final RegExpMatch? m = RegExp(
        r'var sessionId = "([^"]*)";',
      ).firstMatch(script);
      final String id = m?.group(1) ?? '';
      openSessionCalls.add(id);
      if (openSessionSucceeds) {
        pageSessionId = id;
        post('JingyuOfficialWebState', <String, Object?>{
          'kind': 'openResult',
          'requestId': requestId,
          'ok': true,
          'step': 'session',
          'via': 'openSession',
        });
        postState(sessionId: id);
      } else {
        post('JingyuOfficialWebState', <String, Object?>{
          'kind': 'openResult',
          'requestId': requestId,
          'ok': false,
          'step': 'session',
          'via': 'openSession',
          'reason': 'session',
        });
      }
      return;
    }
    if (script.contains('window.__dshAppOpen') &&
        script.contains('open({ session: sessionId })')) {
      final RegExpMatch? m = RegExp(
        r'var sessionId = "([^"]*)";',
      ).firstMatch(script);
      final String id = m?.group(1) ?? '';
      goBridgeCalls.add(id);
      post('DshAppOpen', <String, Object?>{'ok': goBridgeSucceeds});
      if (goBridgeSucceeds) {
        pageSessionId = id;
        post('DshAppState', <String, Object?>{'session': id});
      }
      return;
    }
  }

  @override
  Future<void> pause() async {
    pauses++;
  }

  @override
  Future<void> resume() async {
    resumes++;
  }

  @override
  Future<bool> clearStorage() async {
    clearStorages++;
    final gate = clearGate;
    if (gate != null) await gate.future;
    // `true` = the platform needs a second pass (no same-origin document yet);
    // by default the fake reports the origin storage already cleared.
    final bool needsSecondPass = storageNeedsSecondPass;
    storageNeedsSecondPass = false;
    return needsSecondPass;
  }

  @override
  Future<OfficialWebBackOutcome> handleSystemBack() async {
    systemBacks++;
    return backOutcome;
  }

  @override
  Future<void> dispose() async {
    disposes++;
    if (!_events.isClosed) unawaited(_events.close());
  }
}

/// Hosts a [FakeOfficialWebSurface] the way the Android platform view creates
/// its surface: onSurfaceCreated fires after the first frame (never during
/// build), and the fake is attached through the screen's builder.
class FakeSurfaceHost extends StatefulWidget {
  const FakeSurfaceHost({
    super.key,
    required this.onSurfaceCreated,
    required this.onCreated,
    this.label = '官方 DSH 界面（注入占位）',
    this.configure,
  });

  final ValueChanged<OfficialWebSurface> onSurfaceCreated;
  final void Function(FakeOfficialWebSurface surface) onCreated;

  /// Runs once on the fresh fake surface before it is attached (lets a test
  /// disable auto-finish / probe answers from the very first load).
  final void Function(FakeOfficialWebSurface surface)? configure;
  final String label;

  @override
  State<FakeSurfaceHost> createState() => _FakeSurfaceHostState();
}

class _FakeSurfaceHostState extends State<FakeSurfaceHost> {
  late final FakeOfficialWebSurface surface;

  @override
  void initState() {
    super.initState();
    surface = FakeOfficialWebSurface(label: widget.label);
    widget.configure?.call(surface);
    widget.onCreated(surface);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onSurfaceCreated(surface);
    });
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return ColoredBox(
      color: palette.canvas,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.web_asset_rounded, size: 40, color: palette.text3),
              const SizedBox(height: 8),
              Text(
                widget.label,
                textAlign: TextAlign.center,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: palette.text2),
              ),
              Text(
                '测试替身：不代表真实官方页面',
                textAlign: TextAlign.center,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: palette.text3),
              ),
              if (surface.draft.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  '页面内草稿：${surface.draft}',
                  key: const ValueKey<String>('fake-surface-draft'),
                  textAlign: TextAlign.center,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: palette.signal),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Builds the shell-like app around an [OfficialWebScreen] with either an
/// auto-attaching fake surface host or a manually attached surface.
Widget officialWebTestApp({
  required OfficialWebController controller,
  required List<FakeOfficialWebSurface> surfaces,
  bool reduceMotion = true,
  VoidCallback? onCloseAgent,
  ValueChanged<ValueChanged<OfficialWebSurface>>? captureOnSurfaceCreated,
  void Function(FakeOfficialWebSurface surface)? configureSurface,
  String label = '官方 DSH 界面（注入占位）',
}) {
  final Widget screen = OfficialWebScreen(
    controller: controller,
    onCloseAgent: onCloseAgent,
    surfaceBuilder: (BuildContext context, ValueChanged<OfficialWebSurface> onCreated) {
      final ValueChanged<ValueChanged<OfficialWebSurface>>? capture =
          captureOnSurfaceCreated;
      if (capture != null) {
        capture(onCreated);
        return ColoredBox(
          key: const ValueKey<String>('manual-surface-placeholder'),
          color: JyPalette.of(context).canvas,
        );
      }
      return FakeSurfaceHost(
        onSurfaceCreated: onCreated,
        onCreated: surfaces.add,
        configure: configureSurface,
        label: label,
      );
    },
  );
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(Brightness.light),
    darkTheme: buildAppTheme(Brightness.dark),
    themeMode: ThemeMode.light,
    home: Builder(
      builder: (BuildContext context) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(disableAnimations: reduceMotion),
        child: screen,
      ),
    ),
  );
}

/// Pumps [count] frames worth of [step]; microtasks (fake page events,
/// runtime stream events, immediate futures) flush between frames.
Future<void> pumpFrames(
  WidgetTester tester, {
  int count = 8,
  Duration step = const Duration(milliseconds: 20),
}) async {
  for (int i = 0; i < count; i++) {
    await tester.pump(step);
  }
}

/// Pumps until [controller] reaches [phase] (fails the test otherwise).
Future<void> pumpUntilPhase(
  WidgetTester tester,
  OfficialWebController controller,
  OfficialWebPhase phase, {
  int maxFrames = 120,
}) async {
  for (int i = 0; i < maxFrames; i++) {
    if (controller.state.phase == phase) {
      await tester.pump();
      return;
    }
    await tester.pump(const Duration(milliseconds: 20));
  }
  fail(
    'expected phase $phase but was ${controller.state.phase} '
    '(${controller.state.retryReason}, ${controller.state.errorDetail})',
  );
}

/// An expectation with honest placeholder identity.
OfficialUiExpectation officialExpectation({
  String accountId = 'owner-1',
  String aiId = 'ai-1',
  String aiName = '小鲸',
  int authGeneration = 0,
  int? runtimeGeneration,
  String? sessionId,
  int expectedBoundary = 0,
}) => OfficialUiExpectation(
  accountId: accountId,
  aiId: aiId,
  aiName: aiName,
  authGeneration: authGeneration,
  runtimeGeneration: runtimeGeneration,
  sessionId: sessionId,
  expectedBoundary: expectedBoundary,
);

/// A rig with a running runtime, manual scheduler and fake surfaces.
class ScreenRig {
  ScreenRig({
    String phase = 'running',
    String account = 'owner-1',
    int generation = 7,
    FakeOfficialRuntime? runtime,
    ManualScheduler? scheduler,
  }) : runtime = runtime ?? FakeOfficialRuntime(),
       scheduler = scheduler ?? ManualScheduler() {
    this.runtime.emit(
      fakeRuntimeStatus(
        phase: phase,
        account: account,
        generation: generation,
        activeGeneration: phase == 'running' ? generation : null,
      ),
    );
    controller = OfficialWebController(
      runtime: this.runtime,
      scheduler: this.scheduler,
    );
  }

  final FakeOfficialRuntime runtime;
  final ManualScheduler scheduler;
  late final OfficialWebController controller;
  final List<FakeOfficialWebSurface> surfaces = <FakeOfficialWebSurface>[];

  /// The latest surface the screen attached.
  FakeOfficialWebSurface get surface => surfaces.last;

  void dispose() {
    scheduler.cancelAll();
    unawaited(controller.dispose());
  }
}

Widget lightOrDarkApp({
  required Widget home,
  Brightness brightness = Brightness.light,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(brightness),
  // The app switches palettes instantly; keep the test theme switch instant
  // too so a colour assertion sees the final palette, not a lerp.
  themeAnimationDuration: Duration.zero,
  home: Builder(
    builder: (BuildContext context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: home,
    ),
  ),
);

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('official web screen', () {
    testWidgets('open → overlay → return → re-enter → close keeps the page and draft', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });

      await tester.pumpWidget(
        officialWebTestApp(controller: rig.controller, surfaces: rig.surfaces),
      );
      await tester.pump();
      expect(find.byKey(OfficialWebKeys.screen), findsNothing,
          reason: 'closed shell renders nothing');

      // 1) Open: the overlay state comes up immediately with the mask, before
      //    the surface is attached (the mask widget itself is covered by the
      //    dedicated mask-stages test, which holds the surface back).
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      expect(rig.controller.state.phase, OfficialWebPhase.opening);
      expect(rig.controller.state.overlayVisible, isTrue);
      expect(rig.controller.state.masked, isTrue);
      await tester.pump();
      expect(find.byKey(OfficialWebKeys.screen), findsOneWidget);

      // Surface attaches after the first frame and the page loads.
      await opened;
      await pumpUntilPhase(
        tester,
        rig.controller,
        OfficialWebPhase.ready,
      );
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
      expect(find.text('返回鲸言'), findsWidgets);
      expect(find.text('Agent 运行中'), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.aiName), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
        '小鲸',
        reason: 'top bar shows the bound AI display name, never the preset id',
      );
      expect(find.textContaining('jingyu-persona'), findsNothing);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(rig.surfaces, hasLength(1));
      expect(rig.surface.loads, hasLength(1));
      expect(find.textContaining('官方 DSH 界面（注入占位）'), findsOneWidget);

      // The draft lives in the page; a return must not reload or dispose it.
      rig.surface.draft = '还没发出去的草稿';
      expect(rig.surface.draft, '还没发出去的草稿');

      // 2) Return to 鲸言: kept alive, paused, not disposed, route left.
      await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
      await tester.pump();
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.returned);
      expect(rig.controller.state.overlayVisible, isFalse);
      expect(rig.surface.pauses, 1);
      expect(rig.surface.disposes, 0);
      expect(rig.surface.loads, hasLength(1));
      expect(rig.surface.draft, '还没发出去的草稿');
      expect(rig.runtime.leaveCalls, 1);
      expect(find.byKey(OfficialWebKeys.screen), findsOneWidget,
          reason: 'the standalone screen keeps its page widget; the shell hides it offstage');

      // 3) Re-enter: resume + re-verify only; same surface, no reload, draft kept.
      final FakeOfficialWebSurface before = rig.surface;
      final Future<void> reentered = rig.controller.reenter();
      expect(rig.controller.state.phase, OfficialWebPhase.opening);
      expect(rig.controller.state.overlayVisible, isTrue);
      expect(rig.controller.state.masked, isTrue);
      await tester.pump();
      await reentered;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(identical(rig.controller.surface, before), isTrue);
      expect(identical(rig.surface, before), isTrue);
      expect(rig.surface.resumes, 1);
      expect(rig.surface.loads, hasLength(1), reason: 'no reload on re-entry');
      expect(rig.surface.disposes, 0);
      expect(rig.surface.draft, '还没发出去的草稿');
      expect(rig.runtime.leaveCalls, 1);
      expect(rig.surfaces, hasLength(1));
      expect(find.byKey(OfficialWebKeys.aiName), findsOneWidget);

      // 4) Close: overlay removed, surface disposed, engine stop requested.
      await rig.controller.close();
      await pumpFrames(tester, count: 6);
      expect(rig.controller.state.phase, OfficialWebPhase.closed);
      expect(find.byKey(OfficialWebKeys.screen), findsNothing);
      expect(rig.surface.disposes, 1);
      expect(rig.runtime.setEnabledCalls, hasLength(1));
      expect(rig.runtime.setEnabledCalls.single.desired, isFalse);
      expect(rig.runtime.setEnabledCalls.single.account, 'owner-1');
      expect(
        rig.runtime.setEnabledCalls.single.closeMode,
        OfficialCloseMode.saveProgress,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('mask stages: opening → loading → locating, removed only when ready', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      // Manual attach: the surface only appears when the test says so, which
      // lets us observe the opening stage.
      ValueChanged<OfficialWebSurface>? attach;
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          captureOnSurfaceCreated: (ValueChanged<OfficialWebSurface> onCreated) {
            attach = onCreated;
          },
        ),
      );
      await tester.pump();
      unawaited(rig.controller.open(officialExpectation(runtimeGeneration: 7)));
      await tester.pump();
      expect(rig.controller.state.phase, OfficialWebPhase.opening);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在打开官方界面',
      );
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);

      final FakeOfficialWebSurface surface = FakeOfficialWebSurface()
        ..autoFinishLoads = false;
      rig.surfaces.add(surface);
      attach!(surface);
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.loading);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在加载官方界面',
      );

      // Page finished: locating starts, but without page evidence the mask
      // stays up.
      surface.answerProbes = false;
      surface.finishLoad();
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.locating);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.maskStage)).data,
        '正在定位会话并校验就绪',
      );
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);

      // A poll with full evidence reveals the page: mask fades out (100 ms
      // under reduced motion) and is gone.
      surface.answerProbes = true;
      rig.scheduler.advance(const Duration(milliseconds: 400));
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(rig.controller.state.inputAllowed, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('top-bar return while masked returns without disposing the page', (
      tester,
    ) async {
      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          configureSurface: (FakeOfficialWebSurface surface) {
            surface.autoFinishLoads = false;
            surface.answerProbes = false;
          },
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      // Surface attaches and loads; the page never finishes locating.
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.loading);
      final FakeOfficialWebSurface surface = rig.surface;
      surface.finishLoad();
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.locating);
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);

      await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.returned);
      expect(surface.pauses, 1);
      expect(surface.disposes, 0);
      expect(surface.loads, hasLength(1));
      expect(rig.runtime.leaveCalls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('retry page explains the reason, offers retry and return, and retry recovers', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          // The page provides neither locating capability: bridge unavailable.
          configureSurface: (FakeOfficialWebSurface surface) {
            surface.openSessionSupported = false;
            surface.goBridgeSupported = false;
          },
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(sessionId: 'session-A', runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.retry);
      await pumpFrames(tester, count: 6);

      expect(rig.controller.state.retryReason, OfficialWebRetryReason.bridgeUnavailable);
      expect(find.byKey(OfficialWebKeys.retryPage), findsOneWidget);
      expect(find.text('会话暂时无法定位'), findsOneWidget);
      expect(find.textContaining('没有提供会话定位能力'), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryButton), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryReturn), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget,
          reason: 'masked stays true on the retry page; the page covers it');
      // The top bar stays visible above the retry page.
      expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.aiName), findsOneWidget);
      expect(tester.takeException(), isNull);

      // The trusted extension becomes available: retry locates through
      // openSession only (never the Go bridge) and reveals the page.
      rig.surface.openSessionSupported = true;
      await tester.tap(find.byKey(OfficialWebKeys.retryButton));
      await pumpFrames(tester, count: 4);
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.retryPage), findsNothing);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(rig.surface.openSessionCalls, contains('session-A'));
      expect(rig.surface.goBridgeCalls, isEmpty);
      expect(rig.surface.pageSessionId, 'session-A');
      expect(tester.takeException(), isNull);
    });

    testWidgets('locate timeout shows the timeout retry page and can return', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          configureSurface: (FakeOfficialWebSurface surface) =>
              surface.answerProbes = false,
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpFrames(tester, count: 6);
      expect(rig.controller.state.phase, OfficialWebPhase.locating);

      // Nothing proves readiness within the locate timeout.
      rig.scheduler.advance(const Duration(seconds: 12));
      await pumpFrames(tester, count: 6);
      expect(rig.controller.state.phase, OfficialWebPhase.retry);
      expect(rig.controller.state.retryReason, OfficialWebRetryReason.timeout);
      expect(find.text('会话暂时无法定位'), findsOneWidget);
      expect(find.textContaining('没有完成会话就绪校验'), findsOneWidget);
      final FakeOfficialWebSurface surface = rig.surface;

      await tester.tap(find.byKey(OfficialWebKeys.retryReturn));
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.returned);
      expect(surface.pauses, 1);
      expect(surface.disposes, 0);
      expect(rig.runtime.leaveCalls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('failed page: Agent not running is distinct, retry recovers, close callback works', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig(phase: 'off', generation: 7);
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      int closeTaps = 0;
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          onCloseAgent: () => closeTaps++,
        ),
      );
      await rig.controller.open(officialExpectation(runtimeGeneration: 7));
      await pumpFrames(tester, count: 6);
      expect(rig.controller.state.phase, OfficialWebPhase.loadFailed);
      expect(rig.controller.state.retryReason, OfficialWebRetryReason.engineNotRunning);
      expect(rig.controller.state.engineRunning, isFalse);
      expect(find.byKey(OfficialWebKeys.failedPage), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.failedTitle)).data,
        'Agent 未运行',
      );
      expect(find.textContaining('本机 Agent 未在运行'), findsOneWidget);
      // The top bar must not claim a running Agent while the engine is off.
      expect(find.text('Agent 运行中'), findsNothing);
      expect(find.byKey(OfficialWebKeys.agentStatus), findsOneWidget);
      expect(find.text('Agent 未运行'), findsWidgets);
      expect(find.byKey(OfficialWebKeys.failedRetry), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.failedReturn), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.failedClose), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(OfficialWebKeys.failedClose));
      await tester.pump();
      expect(closeTaps, 1);

      // The engine starts and the user retries: the page loads and proves
      // ready, and the top bar now reports the running Agent.
      rig.runtime.emit(
        fakeRuntimeStatus(phase: 'running', account: 'owner-1', generation: 8),
      );
      await tester.tap(find.byKey(OfficialWebKeys.failedRetry));
      await pumpFrames(tester, count: 4);
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.failedPage), findsNothing);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(find.text('Agent 运行中'), findsOneWidget);
      expect(rig.surfaces.last.loads, isNotEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('failed page: page load failure while running retries and returns', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          configureSurface: (FakeOfficialWebSurface surface) =>
              surface.autoFinishLoads = false,
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.loading);
      rig.surface.pageFailed(code: 'net::ERR_NAME_NOT_RESOLVED');
      await pumpFrames(tester, count: 6);
      expect(rig.controller.state.phase, OfficialWebPhase.loadFailed);
      expect(rig.controller.state.retryReason, OfficialWebRetryReason.pageLoadFailed);
      expect(rig.controller.state.engineRunning, isTrue);
      expect(find.byKey(OfficialWebKeys.failedPage), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.failedTitle)).data,
        '官方界面加载失败',
      );
      expect(find.textContaining('net::ERR_NAME_NOT_RESOLVED'), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.failedClose), findsNothing,
          reason: 'no close callback was provided to this standalone screen');
      expect(tester.takeException(), isNull);

      // Retry with a healthy page: reveals and keeps the same surface.
      final FakeOfficialWebSurface surface = rig.surface;
      surface.autoFinishLoads = true;
      surface.answerProbes = true;
      await tester.tap(find.byKey(OfficialWebKeys.failedRetry));
      await pumpFrames(tester, count: 4);
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      expect(find.byKey(OfficialWebKeys.failedPage), findsNothing);
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(surface.disposes, 0);
      expect(tester.takeException(), isNull);

      // A later renderer loss is recoverable: new surface epoch, new surface,
      // failed page with `rendererGone` while the engine still runs.
      expect(rig.surfaces, hasLength(1),
          reason: 'retry reused the kept surface');
      rig.surface.rendererGone();
      await pumpFrames(tester, count: 10);
      expect(rig.controller.state.phase, OfficialWebPhase.loadFailed);
      expect(rig.controller.state.retryReason, OfficialWebRetryReason.rendererGone);
      expect(rig.controller.state.engineRunning, isTrue);
      expect(rig.controller.state.surfaceEpoch, greaterThan(0));
      expect(find.byKey(OfficialWebKeys.failedPage), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.failedTitle)).data,
        '官方界面加载失败',
      );
      expect(find.textContaining('渲染进程已退出'), findsOneWidget);
      expect(surface.disposes, 1);
      expect(rig.surfaces, hasLength(2), reason: 'a new surface is built for the new epoch');
      expect(tester.takeException(), isNull);
    });

    testWidgets('system back is layered: IME → in-page modal → return to 鲸言', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(controller: rig.controller, surfaces: rig.surfaces),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 6);
      final FakeOfficialWebSurface surface = rig.surface;

      surface.backOutcome = OfficialWebBackOutcome.imeHidden;
      expect(await rig.controller.handleSystemBack(), isTrue);
      await pumpFrames(tester, count: 2);
      expect(rig.controller.state.phase, OfficialWebPhase.ready);
      expect(surface.systemBacks, 1);
      expect(surface.pauses, 0);

      surface.backOutcome = OfficialWebBackOutcome.webLayerClosed;
      expect(await rig.controller.handleSystemBack(), isTrue);
      await pumpFrames(tester, count: 2);
      expect(rig.controller.state.phase, OfficialWebPhase.ready);
      expect(surface.systemBacks, 2);
      expect(surface.pauses, 0);
      expect(rig.runtime.leaveCalls, 0);

      surface.backOutcome = OfficialWebBackOutcome.unhandled;
      expect(await rig.controller.handleSystemBack(), isTrue);
      await pumpFrames(tester, count: 4);
      expect(rig.controller.state.phase, OfficialWebPhase.returned);
      expect(surface.systemBacks, 3);
      expect(surface.pauses, 1);
      expect(surface.disposes, 0);
      expect(surface.loads, hasLength(1));
      expect(rig.runtime.leaveCalls, 1);

      // Not visible any more: the controller does not consume the event, so
      // the shell can run its own back handling.
      expect(await rig.controller.handleSystemBack(), isFalse);
      expect(surface.systemBacks, 3);
      expect(tester.takeException(), isNull);
    });

    testWidgets('portrait, landscape, wide and large text never overflow', (
      tester,
    ) async {
      addTearDown(tester.view.reset);

      Future<void> checkReadyAt(Size size, {double textScale = 1}) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        final rig = ScreenRig();
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: buildAppTheme(Brightness.light),
            home: Builder(
              builder: (BuildContext context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  disableAnimations: true,
                  textScaler: TextScaler.linear(textScale),
                ),
                child: OfficialWebScreen(
                  controller: rig.controller,
                  surfaceBuilder: (context, onCreated) => FakeSurfaceHost(
                    onSurfaceCreated: onCreated,
                    onCreated: rig.surfaces.add,
                  ),
                ),
              ),
            ),
          ),
        );
        final Future<void> opened = rig.controller.open(
          officialExpectation(runtimeGeneration: 7),
        );
        await tester.pump();
        await opened;
        await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
        await pumpFrames(tester, count: 8);
        expect(tester.takeException(), isNull, reason: 'ready at $size x$textScale');
        expect(find.byKey(OfficialWebKeys.returnToJingyan), findsOneWidget);
        expect(find.byKey(OfficialWebKeys.aiName), findsOneWidget);
        expect(find.byKey(OfficialWebKeys.agentStatus), findsOneWidget);
        expect(
          tester.getSize(find.byKey(OfficialWebKeys.screen)),
          size,
          reason: 'the shell fills the viewport',
        );
        final Size returnSize = tester.getSize(
          find.byKey(OfficialWebKeys.returnToJingyan),
        );
        expect(returnSize.height, greaterThanOrEqualTo(48),
            reason: 'the return control keeps a 48dp touch target');
        expect(returnSize.width, greaterThanOrEqualTo(48));
      }

      await checkReadyAt(const Size(390, 844));
      await checkReadyAt(const Size(844, 390));
      await checkReadyAt(const Size(1280, 800));
      await checkReadyAt(const Size(390, 844), textScale: 1.6);

      // The retry page in landscape with large text, plus the failed page.
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1;
      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: Builder(
            builder: (BuildContext context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: true,
                textScaler: const TextScaler.linear(1.6),
              ),
              child: OfficialWebScreen(
                controller: rig.controller,
                onCloseAgent: () {},
                surfaceBuilder: (context, onCreated) => FakeSurfaceHost(
                  onSurfaceCreated: onCreated,
                  onCreated: rig.surfaces.add,
                  configure: (FakeOfficialWebSurface surface) {
                    surface.openSessionSupported = false;
                    surface.goBridgeSupported = false;
                  },
                ),
              ),
            ),
          ),
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(sessionId: 'session-A', runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.retry);
      await pumpFrames(tester, count: 6);
      expect(tester.takeException(), isNull, reason: 'retry page 844x390 at 1.6x text');
      expect(find.byKey(OfficialWebKeys.retryPage), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryButton).hitTestable(), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.retryReturn).hitTestable(), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.returnToJingyan).hitTestable(), findsOneWidget);
      // The card scrolls if needed instead of overflowing.
      await tester.ensureVisible(find.byKey(OfficialWebKeys.retryReturn));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('keyboard inset shrinks the page instead of covering or overflowing it', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(tester.view.resetViewInsets);

      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(controller: rig.controller, surfaces: rig.surfaces),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      final double before = tester.getSize(find.byType(FakeSurfaceHost)).height;

      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await pumpFrames(tester, count: 4);
      expect(tester.takeException(), isNull);
      expect(find.byKey(OfficialWebKeys.returnToJingyan).hitTestable(), findsOneWidget);
      expect(find.byKey(OfficialWebKeys.aiName).hitTestable(), findsOneWidget);
      final double after = tester.getSize(find.byType(FakeSurfaceHost)).height;
      expect(after, lessThan(before), reason: 'the WebView shrinks above the keyboard');
      expect(after, greaterThan(0));
      expect(tester.takeException(), isNull);

      // A masked retry page with the keyboard open still scrolls, not overflows.
      rig.surface.answerProbes = false;
      tester.view.resetViewInsets();
      await pumpFrames(tester, count: 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('reduced motion uses a ≤120ms mask fade; dark theme follows the app', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // Normal motion: mask fade is the standard 220ms, then gone.
      final rig = ScreenRig();
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: rig.controller,
          surfaces: rig.surfaces,
          reduceMotion: false,
        ),
      );
      final Future<void> opened = rig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await opened;
      await pumpUntilPhase(tester, rig.controller, OfficialWebPhase.ready);
      await tester.pump();
      // Right after becoming ready the mask is still fading out.
      expect(find.byKey(OfficialWebKeys.mask), findsOneWidget);
      expect(
        tester.widget<AnimatedSwitcher>(find.byType(AnimatedSwitcher)).duration,
        const Duration(milliseconds: 220),
      );
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);

      // Reduced motion: the same fade is capped at 100ms (≤120ms).
      final reducedRig = ScreenRig();
      addTearDown(() async {
        reducedRig.dispose();
        await reducedRig.runtime.close();
      });
      await tester.pumpWidget(
        officialWebTestApp(
          controller: reducedRig.controller,
          surfaces: reducedRig.surfaces,
          reduceMotion: true,
        ),
      );
      final Future<void> openedReduced = reducedRig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await openedReduced;
      await pumpUntilPhase(tester, reducedRig.controller, OfficialWebPhase.ready);
      await tester.pump();
      expect(
        tester.widget<AnimatedSwitcher>(find.byType(AnimatedSwitcher)).duration,
        const Duration(milliseconds: 100),
      );
      await tester.pump(const Duration(milliseconds: 105));
      await tester.pump();
      expect(find.byKey(OfficialWebKeys.mask), findsNothing);
      expect(tester.takeException(), isNull);

      // Dark theme: the shell follows the app palette.
      final darkRig = ScreenRig();
      addTearDown(() async {
        darkRig.dispose();
        await darkRig.runtime.close();
      });
      await tester.pumpWidget(
        lightOrDarkApp(
          brightness: Brightness.dark,
          home: OfficialWebScreen(
            controller: darkRig.controller,
            surfaceBuilder: (context, onCreated) => FakeSurfaceHost(
              onSurfaceCreated: onCreated,
              onCreated: darkRig.surfaces.add,
            ),
          ),
        ),
      );
      final Future<void> darkOpened = darkRig.controller.open(
        officialExpectation(runtimeGeneration: 7),
      );
      await tester.pump();
      await darkOpened;
      await pumpUntilPhase(tester, darkRig.controller, OfficialWebPhase.ready);
      await pumpFrames(tester, count: 8);
      final Material root = tester.widget<Material>(
        find.byKey(OfficialWebKeys.screen),
      );
      expect(root.color, JyPalette.dark.canvas);
      expect(find.text('返回鲸言'), findsOneWidget);
      expect(find.text('Agent 运行中'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(OfficialWebKeys.aiName)).data,
        '小鲸',
      );
      expect(tester.takeException(), isNull);
    });
  });
}
