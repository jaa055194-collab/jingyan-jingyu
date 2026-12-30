import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'official_identity_gate.dart';
import 'official_runtime_client.dart';
import 'official_runtime_models.dart';
import 'official_settings_policy.dart';
import 'official_web_models.dart' as models;
import 'official_web_scripts.dart';
import 'official_web_surface.dart';

// The controller is the facade of the shell state machine: re-export the
// contract types so the screen, the entry and tests only need one import.
export 'official_web_models.dart';
export 'official_web_scripts.dart';
export 'official_web_surface.dart';

/// Runtime port used by the official web shell controller.
///
/// Mirrors the `jingyu/official_runtime` client (R3/G1). Opening or leaving
/// the page never starts or stops the engine; only [setEnabled] does, and
/// [retryStop] retries a stop whose exit was not verified in time.
abstract interface class OfficialWebRuntime {
  OfficialRuntimeStatus? get lastStatus;
  Stream<OfficialRuntimeStatus> get statuses;
  Future<OfficialRuntimeStatus> refresh();
  Future<OpenUiReceipt> openOfficialUi([String? target]);
  Future<LeaveUiReceipt> leaveOfficialUi();
  Future<ServiceReceipt> setEnabled(
    bool desired,
    String account, {
    OfficialCloseMode closeMode = OfficialCloseMode.saveProgress,
  });
  Future<ServiceReceipt> retryStop();
}

/// Adapts the G1 [OfficialRuntimeClient] to [OfficialWebRuntime] without
/// changing any of its behaviour.
class OfficialRuntimeAdapter implements OfficialWebRuntime {
  OfficialRuntimeAdapter(this.client);

  final OfficialRuntimeClient client;

  @override
  OfficialRuntimeStatus? get lastStatus => client.lastStatus;

  @override
  Stream<OfficialRuntimeStatus> get statuses => client.statuses;

  @override
  Future<OfficialRuntimeStatus> refresh() => client.refresh();

  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) =>
      client.openOfficialUi(target);

  @override
  Future<LeaveUiReceipt> leaveOfficialUi() => client.leaveOfficialUi();

  @override
  Future<ServiceReceipt> setEnabled(
    bool desired,
    String account, {
    OfficialCloseMode closeMode = OfficialCloseMode.saveProgress,
  }) => client.setEnabled(desired, account, closeMode: closeMode);

  @override
  Future<ServiceReceipt> retryStop() => client.retryStop();
}

/// One scheduled callback; [cancel] makes sure it never fires.
abstract interface class OfficialWebTimer {
  void cancel();
}

/// Injectable clock/timer port so the state machine is fully testable without
/// real timers. Tests implement this with a manual scheduler.
abstract interface class OfficialWebScheduler {
  OfficialWebTimer schedule(Duration delay, void Function() callback);
  int nowMs();
}

/// Default production scheduler backed by `dart:async` [Timer].
class OfficialWebTimerScheduler implements OfficialWebScheduler {
  const OfficialWebTimerScheduler();

  @override
  OfficialWebTimer schedule(Duration delay, void Function() callback) =>
      _TimerHandle(Timer(delay, callback));

  @override
  int nowMs() => DateTime.now().millisecondsSinceEpoch;
}

class _TimerHandle implements OfficialWebTimer {
  _TimerHandle(this._timer);

  final Timer _timer;

  @override
  void cancel() => _timer.cancel();
}

/// Timeouts of the shell state machine.
class OfficialWebTimings {
  const OfficialWebTimings({
    this.pageLoadTimeout = const Duration(seconds: 20),
    this.standalonePageLoadTimeout = const Duration(seconds: 60),
    this.locateTimeout = const Duration(seconds: 12),
    this.statePollInterval = const Duration(milliseconds: 400),
  });

  /// How long a page load may take before the load-failed page is shown.
  final Duration pageLoadTimeout;

  /// The local runtime announces its port before its first document is ready.
  final Duration standalonePageLoadTimeout;

  /// How long locating + readiness verification may take before the retry
  /// page is shown.
  final Duration locateTimeout;

  /// How often the read-only state probe is re-evaluated while locating.
  final Duration statePollInterval;
}

/// Phases of the official web shell.
enum OfficialWebPhase {
  /// Nothing is shown; no page is held.
  closed,

  /// The overlay and mask are up; the runtime is being asked for the page.
  opening,

  /// The root page is loading in the surface.
  loading,

  /// The page loaded; the target is being located and verified.
  locating,

  /// Every expectation is proven; the mask is gone and input is allowed.
  ready,

  /// Locating failed (missing/expired/timeout/mismatch/...); retry page.
  retry,

  /// Page load / engine / renderer failure; load-failed page.
  loadFailed,

  /// Returned to 鲸言; the page stays paused and alive for re-entry.
  returned,

  /// Closing: overlay removed, page being released, engine stopping.
  closing,
}

/// Why the shell is on the retry or load-failed page.
enum OfficialWebRetryReason {
  targetMissing,
  targetExpired,
  timeout,
  bridgeUnavailable,
  identityMismatch,

  /// R3/G7: the identity/permission gate refused the open target (stale
  /// generation, revoked/retired mapping, cross-account/AI or no active
  /// identity). The page is never loaded/revealed for a refusal.
  identityGateRefused,
  historyMismatch,
  pageLoadFailed,
  engineNotRunning,
  engineUnavailable,
  rendererGone,
}

const models.OfficialUiExpectation _emptyExpectation =
    models.OfficialUiExpectation(accountId: '', aiId: '', aiName: '');

const Object _unset = Object();

/// Immutable view of the official web shell.
class OfficialWebState {
  const OfficialWebState({
    this.phase = OfficialWebPhase.closed,
    this.expectation = _emptyExpectation,
    this.retryReason,
    this.errorDetail,
    this.engineRunning = false,
    this.generation = 0,
    this.runningTasks = 0,
    this.pendingApprovals = 0,
    this.queuedTasks = 0,
    this.surfaceEpoch = 0,
    this.policyEvents = const <models.OfficialWebPolicyEvent>[],
    this.lastGuardResult,
  });

  final OfficialWebPhase phase;

  /// The current expectation (identity, target, request/page generation). A
  /// placeholder when [phase] is `closed`.
  final models.OfficialUiExpectation expectation;

  /// Set on the retry and load-failed pages; `null` otherwise.
  final OfficialWebRetryReason? retryReason;

  /// Safe, user-readable explanation; never contains a token, full URL or
  /// page content.
  final String? errorDetail;

  /// Whether the engine is running (`phase == running` in the runtime).
  final bool engineRunning;

  /// The running instance's `activeGeneration`; 0 when no instance is running.
  /// Never derived from the last-allocated `generation` counter.
  final int generation;

  final int runningTasks;
  final int pendingApprovals;
  final int queuedTasks;

  /// Bumped whenever the controller releases the current surface and the UI
  /// must build a fresh one (identity/generation change, renderer gone).
  final int surfaceEpoch;

  /// R3/G7 settings-policy evidence: `applied` / `blocked` events from the page
  /// allowlist script (bounded list, newest last).
  final List<models.OfficialWebPolicyEvent> policyEvents;

  /// R3/G7 last identity-guard evaluation. Never null is *not* required; the
  /// field is only populated after an `identityGuard` bridge request (or an
  /// explicit [guardX] call) completes.
  final models.OfficialWebGuardResult? lastGuardResult;

  /// Whether the full-screen overlay should be shown. `closing`, `closed` and
  /// `returned` do not show the page.
  bool get overlayVisible => switch (phase) {
    OfficialWebPhase.opening ||
    OfficialWebPhase.loading ||
    OfficialWebPhase.locating ||
    OfficialWebPhase.ready ||
    OfficialWebPhase.retry ||
    OfficialWebPhase.loadFailed => true,
    OfficialWebPhase.closed ||
    OfficialWebPhase.returned ||
    OfficialWebPhase.closing => false,
  };

  /// Whether the scrim mask must cover the page. Input is only allowed in
  /// `ready`.
  bool get masked => switch (phase) {
    OfficialWebPhase.opening ||
    OfficialWebPhase.loading ||
    OfficialWebPhase.locating ||
    OfficialWebPhase.retry ||
    OfficialWebPhase.loadFailed => true,
    OfficialWebPhase.closed ||
    OfficialWebPhase.ready ||
    OfficialWebPhase.returned ||
    OfficialWebPhase.closing => false,
  };

  /// Only a proven, verified page accepts input.
  bool get inputAllowed => phase == OfficialWebPhase.ready;

  /// Whether the retry button can meaningfully be offered.
  bool get canRetry =>
      phase == OfficialWebPhase.retry ||
      (phase == OfficialWebPhase.loadFailed && engineRunning);

  OfficialWebState copyWith({
    OfficialWebPhase? phase,
    Object? expectation = _unset,
    Object? retryReason = _unset,
    Object? errorDetail = _unset,
    bool? engineRunning,
    int? generation,
    int? runningTasks,
    int? pendingApprovals,
    int? queuedTasks,
    int? surfaceEpoch,
    List<models.OfficialWebPolicyEvent>? policyEvents,
    Object? lastGuardResult = _unset,
  }) => OfficialWebState(
    phase: phase ?? this.phase,
    expectation: identical(expectation, _unset)
        ? this.expectation
        : expectation as models.OfficialUiExpectation,
    retryReason: identical(retryReason, _unset)
        ? this.retryReason
        : retryReason as OfficialWebRetryReason?,
    errorDetail: identical(errorDetail, _unset)
        ? this.errorDetail
        : errorDetail as String?,
    engineRunning: engineRunning ?? this.engineRunning,
    generation: generation ?? this.generation,
    runningTasks: runningTasks ?? this.runningTasks,
    pendingApprovals: pendingApprovals ?? this.pendingApprovals,
    queuedTasks: queuedTasks ?? this.queuedTasks,
    surfaceEpoch: surfaceEpoch ?? this.surfaceEpoch,
    policyEvents: policyEvents ?? this.policyEvents,
    lastGuardResult: identical(lastGuardResult, _unset)
        ? this.lastGuardResult
        : lastGuardResult as models.OfficialWebGuardResult?,
  );

  @override
  String toString() =>
      'OfficialWebState(${phase.name}, engineRunning: $engineRunning, '
      'generation: $generation, retry: ${retryReason?.name}, '
      'error: $errorDetail, epoch: $surfaceEpoch)';
}

/// State machine of the R3/G2 official web shell.
///
/// Owns one page at a time: launching the loopback root page from the running
/// instance's `baseUrl` + in-memory launch token, locating the target session
/// through exactly one bridge (trusted extension `openSession` preferred, Go
/// bridge only when the extension is confirmed absent), verifying every
/// readiness expectation before the mask is removed, returning to 鲸言 without
/// disposing the page, re-entering, rebuilding on identity/generation changes
/// and closing (stopping the engine through the runtime).
///
/// Safety invariants:
/// - Locating never types, clicks, sends a message or triggers a model call.
/// - Callbacks from an older request/page are ignored as stale.
/// - The mask is only removed when the page proves the target session,
///   workspace, history and boundary AND the live runtime still proves
///   `running`, the expected account and the expected `activeGeneration`.
/// - Errors/state never contain the launch token, a full URL or page content.
class OfficialWebController extends ChangeNotifier {
  OfficialWebController({
    required OfficialWebRuntime runtime,
    OfficialWebScheduler? scheduler,
    OfficialWebScripts scripts = const OfficialWebScripts(),
    OfficialWebTimings timings = const OfficialWebTimings(),
    this.settingsPolicy,
    this.identityGate,
  }) : _runtime = runtime, // ignore: prefer_initializing_formals
       _scheduler = scheduler ?? const OfficialWebTimerScheduler(),
       _scripts = scripts, // ignore: prefer_initializing_formals
       _timings = timings { // ignore: prefer_initializing_formals
    // ignore: prefer_initializing_formals
    final OfficialRuntimeStatus? last = _runtime.lastStatus;
    if (last != null) {
      _lastStatus = last;
      _state = _withRuntime(_state);
    }
    _runtimeStatusSub = _runtime.statuses.listen(
      _onRuntimeStatus,
      onError: (Object _, StackTrace _) {},
    );
  }

  final OfficialWebRuntime _runtime;
  final OfficialWebScheduler _scheduler;
  final OfficialWebScripts _scripts;
  final OfficialWebTimings _timings;

  /// R3/G7 official settings allowlist injection. Null (default) keeps the
  /// legacy page behaviour for existing tests; production wiring must pass
  /// [OfficialSettingsPolicy.standard] so managed entries are hidden/disabled
  /// and managed/unknown `/settings/...` routes are refused.
  final OfficialSettingsPolicy? settingsPolicy;

  /// R3/G7 runtime identity/permission gate injection. Null (default) keeps the
  /// legacy page behaviour for existing tests; production wiring must pass a
  /// gate bound to the active identity and the G3b mapping store. New
  /// gate-guarded entry points fail closed when it is absent.
  final OfficialIdentityGate? identityGate;

  OfficialWebState _state = const OfficialWebState();
  OfficialWebSurface? _surface;
  StreamSubscription<OfficialWebSurfaceEvent>? _surfaceEventsSub;
  StreamSubscription<OfficialRuntimeStatus>? _runtimeStatusSub;
  OfficialRuntimeStatus? _lastStatus;

  /// The current expectation, including the request/page generation this
  /// controller assigned and the runtime generation it bound.
  models.OfficialUiExpectation _expectation = _emptyExpectation;

  /// What the page currently loaded on [_surface] was opened for. Used to
  /// decide whether a live page may be kept, and to check that the expected
  /// identity did not change before revealing.
  models.OfficialUiExpectation? _viewExpectation;
  int? _viewGeneration;
  String? _viewBaseUrl;
  String? _viewToken;
  int _viewPageGeneration = 0;

  /// True only after a same-origin document and any required document clear.
  /// Android's load() returns as soon as navigation is submitted.
  bool _pageLoaded = false;
  bool _standaloneNavigationStarted = false;

  /// The launch origin/URL of the current page.
  Uri? _origin;
  Uri? _launchUri;

  /// Whether the next loaded page must clear storage first (identity or
  /// generation changed, or a page was released).
  bool _needsStorageClear = false;

  /// Whether an attempt is waiting for a surface to be attached.
  bool _awaitingSurface = false;

  /// Last observation that proved `ready`; pinned into the expectation on
  /// re-entry so an older session/generation/boundary can never be revealed.
  models.OfficialUiObservation? _lastReadyObservation;

  // Per-attempt / per-page tracking.
  int _attempt = 0;
  int _requestSeq = 0;
  int _pageGeneration = 0;
  int _surfaceEpoch = 0;
  models.OfficialUiObservation _observation =
      models.OfficialUiObservation.empty;
  bool _observationReported = false;
  ({bool openSession, bool goBridge})? _capabilities;
  bool _capsSeen = false;
  bool _openDispatched = false;
  String? _locateVia;
  bool _hopUsed = false;
  String? _goStateSession;

  /// The attempt the Go bridge was dispatched in; callbacks from an older
  /// attempt are ignored.
  int? _goAttempt;

  /// The first clearStorage call still needs a same-origin document clear
  /// (API < 33); after the next PageFinished the controller clears inside the
  /// document and reloads once before locating.
  bool _pendingDocumentClear = false;
  bool _documentClearInFlight = false;
  bool _awaitingCleanNavigation = false;

  /// A surface was released without its clearStorage confirming clean (it
  /// returned needsDocumentClear or threw). The next surface is not trusted
  /// to be clean even if its native clear reports false: the controller runs
  /// the load → document clear → reload flow before locating/revealing.
  bool _assumeDirtyNextSurface = false;

  /// True during a same-page re-entry: the page must not be reloaded, and a
  /// different current session triggers a locate instead of an immediate
  /// mismatch.
  bool _reenterLocate = false;

  /// R3/G7: an async identity-gate check for the locate hook is in flight.
  bool _locateGateInFlight = false;

  /// Guards the fresh-runtime reveal check so concurrent ready observations do
  /// not stack refresh calls; [_revealSeq] invalidates an in-flight check as
  /// soon as the attempt/page changes.
  bool _revealInFlight = false;
  int _revealSeq = 0;

  // Timers.
  OfficialWebTimer? _pageLoadTimer;
  OfficialWebTimer? _locateTimer;
  OfficialWebTimer? _pollTimer;

  /// Suppresses the runtime-status listener's rebuild/failure logic while an
  /// attempt is reading the status itself (the attempt handles that status).
  int _statusSuppress = 0;

  bool _closing = false;
  bool _disposed = false;
  Future<void>? _closeInFlight;

  /// The page-release teardown(s) currently running (clearStorage + dispose).
  /// Close must wait for them before stopping the engine.
  Future<void>? _releaseInFlight;

  /// Current shell state (safe to read at any time; `closed` before any open).
  OfficialWebState get state => _state;

  /// The attached page surface, if any.
  OfficialWebSurface? get surface => _surface;

  // The local page has no host history. The explicit selection is an
  // additional gate on that page, retained across retries, never a host route.
  models.OfficialUiExpectation? _localSelection;
  bool Function()? _selectionCurrent;

  bool _localSelectionAllowed(models.OfficialUiExpectation target) {
    try {
      return _expectation.isStandaloneHome &&
          _expectation.accountId == target.accountId &&
          _expectation.runtimeGeneration == target.runtimeGeneration &&
          (target.sessionGeneration ?? 0) > 0 &&
          target.sessionId?.isNotEmpty == true &&
          _selectionCurrent?.call() == true &&
          _runtimeConfirms() &&
          _standaloneRuntimeUsable(_lastStatus!);
    } catch (_) {
      return false;
    }
  }

  Future<void> _restoreLocalSession(models.OfficialUiExpectation target) async {
    final surface = _surface;
    final attempt = _attempt;
    if (surface == null || _openDispatched || _locateGateInFlight) return;
    _locateGateInFlight = true;
    bool allowed = false;
    try {
      allowed = (await _gateCheckFor(target))?.allowed == true;
    } catch (_) {
      // A missing or unreadable mapping is not authorization to navigate.
    }
    if (_disposed ||
        attempt != _attempt ||
        !identical(surface, _surface) ||
        _state.phase != OfficialWebPhase.locating) {
      return;
    }
    _locateGateInFlight = false;
    if (!allowed || !_localSelectionAllowed(target)) {
      _enterRetry(OfficialWebRetryReason.identityGateRefused);
      return;
    }
    if (_observation.historyReady) return; // Already on the requested page.
    _openDispatched = true;
    _cancelTimers();
    _standaloneNavigationStarted = false;
    _pageLoaded = false;
    _observation = models.OfficialUiObservation.empty;
    _observationReported = false;
    // Restoring a local selection performs a same-origin full-document hop.
    // Keep that hop under the page-load budget instead of spending the
    // remaining locate budget while the new DSH document is still booting.
    _setState(_state.copyWith(phase: OfficialWebPhase.loading));
    _startPageLoadTimer(attempt);
    // One same-origin document hop, just like DSH Go. No click, message,
    // model request, or retry loop. Re-probe the rendered conversation after
    // the hop instead of accepting the stored selection as evidence.
    try {
      await surface.evaluate(
        _scripts.restoreLocalSessionScript(
          target.sessionId!,
          requestId: _expectation.requestId,
          pageGeneration: _expectation.pageGeneration,
          origin: _origin!.origin,
        ),
      );
    } catch (_) {
      if (!_disposed && attempt == _attempt) {
        _enterRetry(OfficialWebRetryReason.bridgeUnavailable);
      }
    }
  }

  /// Whether the controller has been disposed.
  bool get isDisposed => _disposed;

  // ---------------------------------------------------------------------
  // Surface lifecycle
  // ---------------------------------------------------------------------

  /// Attaches the page surface. May be called before [open] (the surface is
  /// stored and used when the page is ready to load) or after [open] (the
  /// pending launch continues immediately). Calling it with a replacement
  /// surface releases the old one and continues the pending attempt on the
  /// new page; it never throws.
  void attachSurface(OfficialWebSurface surface) {
    if (_disposed || _closing) {
      // Late surface creation during teardown: release it, never load.
      unawaited(_trackRelease(_disposeQuietly(surface)));
      return;
    }
    if (identical(_surface, surface)) return;
    final OfficialWebSurface? previous = _surface;
    _surface = surface;
    final StreamSubscription<OfficialWebSurfaceEvent>? oldSub =
        _surfaceEventsSub;
    _surfaceEventsSub = surface.events.listen((OfficialWebSurfaceEvent event) {
      if (identical(surface, _surface)) _onSurfaceEvent(event);
    }, onError: (Object _, StackTrace _) {});
    unawaited(oldSub?.cancel());
    if (previous != null) {
      // A replacement surface: release the old page and reload on the new one.
      unawaited(_trackRelease(_disposeQuietly(previous)));
      _needsStorageClear = true;
      _pageLoaded = false;
      final OfficialWebPhase phase = _state.phase;
      if (_launchUri != null &&
          (phase == OfficialWebPhase.opening ||
              phase == OfficialWebPhase.loading ||
              phase == OfficialWebPhase.locating)) {
        final int attempt = ++_attempt;
        _cancelTimers();
        _resetPageTracking();
        _reenterLocate = false;
        _awaitingSurface = false;
        _lastReadyObservation = null;
        _expectation = _expectation.withLocateRequest(
          requestId: 'req-${++_requestSeq}',
          pageGeneration: ++_pageGeneration,
          runtimeGeneration: _expectation.runtimeGeneration,
        );
        _viewExpectation = _expectation;
        _viewPageGeneration = _expectation.pageGeneration;
        _setState(_state);
        unawaited(_loadPage(attempt));
        return;
      }
      if (phase == OfficialWebPhase.ready &&
          _expectation.accountId.isNotEmpty) {
        unawaited(_runOpenAttempt(_expectation));
        return;
      }
      return;
    }
    if (_awaitingSurface && _launchUri != null) {
      _awaitingSurface = false;
      unawaited(_loadPage(_attempt));
    }
  }

  // ---------------------------------------------------------------------
  // Public commands
  // ---------------------------------------------------------------------

  /// Opens (or replaces) the official shell for [expectation].
  ///
  /// Same expectation while returned re-enters (keeping the page and draft);
  /// same expectation while opening/ready is a no-op (only the display name is
  /// refreshed); same expectation on the retry/load-failed page retries. Any
  /// other request starts a fresh attempt: new request id, new page
  /// generation, runtime generation bound from the live status.
  Future<void> open(
    models.OfficialUiExpectation expectation, {
    models.OfficialUiExpectation? localSelection,
    bool Function()? selectionCurrent,
  }) async {
    if (_disposed || _closing) return;
    _localSelection = localSelection;
    _selectionCurrent = selectionCurrent;
    final models.OfficialUiExpectation stored = _expectation;
    final OfficialWebPhase phase = _state.phase;
    if (localSelection != null && phase != OfficialWebPhase.returned) {
      await _runOpenAttempt(expectation);
      return;
    }
    final bool hasStored = stored.accountId.isNotEmpty;
    final models.OfficialUiObservation? readyObs = _lastReadyObservation;
    final bool sameIdentity = hasStored && stored.sameIdentity(expectation);
    final bool compatibleTarget =
        stored.sameTarget(expectation) ||
        (expectation.sessionId == null &&
            expectation.expectedBoundary == 0 &&
            readyObs != null &&
            stored.sessionId == readyObs.actualSessionId);
    if (sameIdentity && compatibleTarget) {
      switch (phase) {
        case OfficialWebPhase.returned:
          _expectation = _renamed(stored, expectation);
          _viewExpectation = _viewExpectation == null
              ? null
              : _renamed(_viewExpectation!, expectation);
          await reenter();
          return;
        case OfficialWebPhase.ready:
          _expectation = _renamed(stored, expectation);
          _viewExpectation = _viewExpectation == null
              ? null
              : _renamed(_viewExpectation!, expectation);
          _setState(_state);
          // R3/G7: even an already-proven page is re-checked against the live
          // identity/mapping state on every open. A refusal never keeps the
          // page revealed: the mask returns with the structured retry page.
          unawaited(_reverifyReadyGate());
          return;
        case OfficialWebPhase.opening:
        case OfficialWebPhase.loading:
        case OfficialWebPhase.locating:
          _expectation = _renamed(stored, expectation);
          _setState(_state);
          return;
        case OfficialWebPhase.retry:
        case OfficialWebPhase.loadFailed:
          _expectation = _renamed(stored, expectation);
          _setState(_state);
          await retry();
          return;
        case OfficialWebPhase.closed:
        case OfficialWebPhase.closing:
          break;
      }
    }
    await _runOpenAttempt(expectation);
  }

  /// R3/G7: async identity re-verification for a page that is already `ready`.
  /// No-op without a gate. A refusal returns the shell to the retry page with
  /// the structured code; the mask stays up until the user re-enters/rebuilds.
  Future<void> _reverifyReadyGate() async {
    final OfficialIdentityGate? gate = identityGate;
    if (gate == null || _expectation.isStandaloneHome) return;
    if (_disposed || _closing) return;
    final int attempt = _attempt;
    final models.OfficialUiExpectation working = _expectation;
    OfficialIdentityDecision? decision;
    try {
      decision = await _gateCheckFor(working);
    } catch (_) {
      decision = OfficialIdentityDecision.deny(
        OfficialIdentityDenial.mappingUnavailable,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    }
    if (_disposed || attempt != _attempt) return;
    if (_state.phase != OfficialWebPhase.ready) return;
    if (decision != null && !decision.allowed) {
      _enterRetry(OfficialWebRetryReason.identityGateRefused);
      _setState(
        _state.copyWith(
          lastGuardResult: _guardResultFor('ready-reverify', decision),
        ),
      );
    }
  }

  /// Retries locating / page loading from the retry or load-failed page.
  /// Reloads the page and locates again with a fresh request id and page
  /// generation. Ignored in every other phase.
  Future<void> retry() async {
    if (_disposed || _closing) return;
    final OfficialWebPhase phase = _state.phase;
    if (phase != OfficialWebPhase.retry &&
        phase != OfficialWebPhase.loadFailed) {
      return;
    }
    if (_expectation.accountId.isEmpty) return;
    if (_surface == null &&
        _state.retryReason == OfficialWebRetryReason.pageLoadFailed) {
      // Recreate a platform view whose creation never completed.
      _surfaceEpoch++;
    }
    _reenterLocate = false;
    await _runOpenAttempt(_expectation);
  }

  /// One-tap return to 鲸言 (also the unhandled system-back landing).
  ///
  /// Cancels timers, marks the shell `returned`, pauses the surface and tells
  /// the runtime the page route was left. The surface is never disposed: the
  /// engine, tasks and the page (draft/scroll) keep running for re-entry.
  Future<void> returnToJingyan() async {
    if (_disposed) return;
    if (!_state.overlayVisible) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _reenterLocate = false;
    _awaitingSurface = false;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.returned,
        retryReason: null,
        errorDetail: null,
      ),
    );
    final OfficialWebSurface? surface = _surface;
    if (surface != null) {
      try {
        await surface.pause();
      } catch (_) {
        // Best effort: the page stays alive either way.
      }
    }
    // A new open or close can overtake a delayed platform pause. Never
    // send a stale leave for the now-current page.
    if (_disposed || attempt != _attempt) return;
    try {
      await _runtime.leaveOfficialUi();
    } catch (_) {
      // Leaving the route is best effort; the engine keeps running.
    }
  }

  /// Re-enters the official shell after [returnToJingyan].
  ///
  /// Only valid in `returned`; any other phase is a no-op. Pins the last ready
  /// observation into the expectation (same session, same session generation,
  /// at least the same boundary), generates a fresh request id, resumes the
  /// page without reloading when the page is still the proven one for the
  /// same identity/generation/origin/target, and re-verifies readiness before
  /// revealing the mask again. If the identity, runtime generation, base URL,
  /// token, target or page changed, the old surface is released (storage
  /// cleared) and a new page generation is loaded and located from scratch.
  Future<void> reenter() async {
    if (_disposed || _closing) return;
    if (_state.phase != OfficialWebPhase.returned) return;
    if (_expectation.accountId.isEmpty) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _launchUri = null;
    _origin = null;
    models.OfficialUiExpectation working = _expectation;
    final models.OfficialUiObservation? readyObs = _lastReadyObservation;
    if (readyObs != null) working = working.pinnedToObservation(readyObs);
    working = working.withLocateRequest(
      requestId: 'req-${++_requestSeq}',
      pageGeneration: _pageGeneration,
      runtimeGeneration: working.runtimeGeneration,
    );
    _expectation = working;
    _statusSuppress++;
    bool held = true;
    void release() {
      if (held) {
        held = false;
        _statusSuppress--;
      }
    }

    try {
      _setState(
        _state.copyWith(
          phase: OfficialWebPhase.opening,
          expectation: working,
          retryReason: null,
          errorDetail: null,
        ),
      );
      OfficialRuntimeStatus? status;
      try {
        status = await _runtime.refresh();
      } catch (_) {
        status = null;
      }
      if (_disposed || attempt != _attempt) return;
      if (status != null) _lastStatus = status;
      _setState(_state);
      if (status == null) {
        release();
        await _failEngineUnavailable();
        return;
      }
      if (status.phase != OfficialRuntimePhase.running) {
        release();
        await _failEngineStopped();
        return;
      }
      if (status.account != working.accountId) {
        release();
        await _failAccountMismatch();
        return;
      }
      // A running phase without an active generation is not a usable engine
      // instance: there is no generation to bind the page to.
      if (status.activeGeneration == null) {
        release();
        await _failEngineUnavailable(detail: '官方界面运行代次不可用。');
        return;
      }
      if (working.isStandaloneHome &&
          (!_standaloneRuntimeUsable(status) || working.sessionId != null)) {
        release();
        await _failEngineUnavailable(detail: '本机独立界面当前未声明可用隔离。');
        return;
      }
      // R3/G7: identity/permission gate re-check before the page route is
      // opened or loaded. A refusal is a structured stop: no openOfficialUi,
      // no page load, no locate dispatch and no reveal.
      final OfficialIdentityDecision? gateDecision = working.isStandaloneHome
          ? null
          : await _gateCheckFor(working);
      if (_disposed || attempt != _attempt) return;
      if (gateDecision != null && !gateDecision.allowed) {
        release();
        _enterRetry(OfficialWebRetryReason.identityGateRefused);
        _setState(
          _state.copyWith(
            lastGuardResult: _guardResultFor('open', gateDecision),
          ),
        );
        return;
      }
      OpenUiReceipt? receipt;
      try {
        receipt = await _runtime.openOfficialUi(working.routeTarget);
      } catch (_) {
        receipt = null;
      }
      if (_disposed || attempt != _attempt) return;
      if (receipt == null || !receipt.open) {
        release();
        await _failEngineUnavailable(
          detail: receipt == null ? '无法打开官方界面。' : '官方界面当前不可用。',
        );
        return;
      }
      OfficialRuntimeStatus effective = _lastStatus ?? status;
      if (effective.phase != OfficialRuntimePhase.running) {
        release();
        await _failEngineStopped();
        return;
      }
      if (effective.account != working.accountId) {
        release();
        await _failAccountMismatch();
        return;
      }
      if (working.isStandaloneHome &&
          (!_standaloneRuntimeUsable(effective) || working.sessionId != null)) {
        release();
        await _failEngineUnavailable(detail: '本机独立界面当前未声明可用隔离。');
        return;
      }
      if (effective.baseUrl == null || effective.launchToken == null) {
        try {
          final OfficialRuntimeStatus again = await _runtime.refresh();
          if (_disposed || attempt != _attempt) return;
          _lastStatus = again;
          effective = again;
        } catch (_) {
          // Fall through: the missing URL/token is reported below.
        }
        if (_disposed || attempt != _attempt) return;
        if (effective.phase != OfficialRuntimePhase.running) {
          release();
          await _failEngineStopped();
          return;
        }
        if (effective.account != working.accountId) {
          release();
          await _failAccountMismatch();
          return;
        }
      }
      // The runtime generation is bound strictly from the live
      // activeGeneration; without a running instance there is nothing to
      // bind and the page must not be shown.
      final int? activeGeneration = effective.activeGeneration;
      if (activeGeneration == null) {
        release();
        await _failEngineUnavailable(detail: '官方界面运行代次不可用。');
        return;
      }
      final int runtimeGeneration = activeGeneration;
      working = working.copyWith(runtimeGeneration: runtimeGeneration);
      _expectation = working;
      final String? baseUrl = effective.baseUrl?.trim();
      final String? token = effective.launchToken?.trim();
      if (baseUrl == null ||
          baseUrl.isEmpty ||
          token == null ||
          token.isEmpty) {
        release();
        await _failEngineUnavailable(detail: '官方界面地址不可用。');
        return;
      }
      final Uri origin;
      final Uri launch;
      try {
        origin = models.OfficialUiUrl.root(baseUrl);
        launch = models.OfficialUiUrl.launchUri(baseUrl, token);
      } catch (_) {
        release();
        await _failEngineUnavailable(detail: '官方界面地址不可用。');
        return;
      }
      final int liveGen = runtimeGeneration;
      final bool sameView =
          _surface != null &&
          _pageLoaded &&
          _viewExpectation != null &&
          _viewExpectation!.sameIdentity(working) &&
          _viewGeneration == liveGen &&
          _viewBaseUrl == baseUrl &&
          _viewToken == token &&
          _viewPageGeneration == _pageGeneration;
      if (sameView) {
        _origin = origin;
        _launchUri = launch;
        _viewExpectation = working;
        _reenterLocate = true;
        _setState(
          _state.copyWith(
            phase: OfficialWebPhase.locating,
            expectation: working,
            retryReason: null,
            errorDetail: null,
          ),
        );
        final OfficialWebSurface surface = _surface!;
        release();
        try {
          await surface.resume();
        } catch (_) {
          // Best effort; the probe below still verifies the page.
        }
        if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
          return;
        }
        _startLocateTimer(attempt);
        _schedulePoll(attempt);
        await _safeEvaluate(
          surface,
          _scripts.pageContextScript(
            requestId: working.requestId,
            pageGeneration: working.pageGeneration,
          ),
        );
        if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
          return;
        }
        if (!working.isStandaloneHome) {
          await _safeEvaluate(surface, _scripts.probeStateScript());
          if (_disposed ||
              attempt != _attempt ||
              !identical(surface, _surface)) {
            return;
          }
        }
        await _applySettingsPolicyScript(surface);
        if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
          return;
        }
        if (_expectation.isStandaloneHome) {
          await _safeEvaluate(surface, _standaloneProbe());
        } else {
          await _safeEvaluate(surface, _scripts.probeCapabilitiesScript());
        }
        return;
      }
      // Rebuild: a new page generation, storage cleared on the new surface.
      final int page = ++_pageGeneration;
      working = working.withLocateRequest(
        requestId: working.requestId,
        pageGeneration: page,
        runtimeGeneration: runtimeGeneration,
      );
      _expectation = working;
      _lastReadyObservation = null;
      if (_surface != null) {
        if (_viewExpectation == null && !_pageLoaded) {
          // A blank surface was attached for the previous attempt; reuse it
          // but clear any storage before loading.
          _needsStorageClear = true;
        } else {
          await _discardSurface(expectNewSurface: true);
          if (_disposed || attempt != _attempt) return;
        }
      }
      _origin = origin;
      _launchUri = launch;
      _viewExpectation = working;
      _viewGeneration = liveGen;
      _viewBaseUrl = baseUrl;
      _viewToken = token;
      _viewPageGeneration = page;
      _pageLoaded = false;
      _awaitingSurface = _surface == null;
      release();
      if (_surface != null) {
        await _loadPage(attempt);
      } else {
        // Platform-view creation can fail without calling attachSurface.
        _startPageLoadTimer(attempt);
        _setState(
          _state.copyWith(
            phase: OfficialWebPhase.opening,
            expectation: working,
            retryReason: null,
            errorDetail: null,
          ),
        );
      }
    } finally {
      release();
    }
  }

  /// Layered system back. Returns `true` when the overlay is visible and the
  /// event was consumed (IME dismissed, in-page modal closed, or returned to
  /// 鲸言); returns `false` when the overlay is not visible so the host can
  /// run its normal back handling. Never navigates Web history.
  Future<bool> handleSystemBack() async {
    if (_disposed) return true;
    if (!_state.overlayVisible) return false;
    final int attempt = _attempt;
    final OfficialWebSurface? surface = _surface;
    if (surface != null) {
      OfficialWebBackOutcome outcome;
      try {
        outcome = await surface.handleSystemBack();
      } catch (_) {
        outcome = OfficialWebBackOutcome.unhandled;
      }
      if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
        return true;
      }
      if (outcome != OfficialWebBackOutcome.unhandled) return true;
    }
    await returnToJingyan();
    return true;
  }

  /// Closes the shell and stops the engine.
  ///
  /// Hides the overlay immediately (`closing`, then `closed`), cancels timers,
  /// releases the page (storage cleared before disposal), then awaits
  /// `runtime.setEnabled(false, account, closeMode: mode)`. Stop verification
  /// (exit evidence / `stopTimedOut` / `retryStop`) stays with the runtime and
  /// the entry, which can read `lastStatus` after this future completes.
  Future<void> close({
    OfficialCloseMode mode = OfficialCloseMode.saveProgress,
  }) {
    if (_disposed) return Future<void>.value();
    final Future<void>? existing = _closeInFlight;
    if (existing != null) return existing;
    final Future<void> future = _doClose(mode);
    _closeInFlight = future;
    return future.whenComplete(() {
      if (identical(_closeInFlight, future)) _closeInFlight = null;
    });
  }

  Future<void> _doClose(OfficialCloseMode mode) async {
    final String? account = _expectation.accountId.isNotEmpty
        ? _expectation.accountId
        : _lastStatus?.account;
    _closing = true;
    _attempt++;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    _expectation = _emptyExpectation;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.closing,
        expectation: _emptyExpectation,
        retryReason: null,
        errorDetail: null,
      ),
    );
    await _discardSurface(expectNewSurface: false);
    // Wait for any teardown release that was already in flight (identity /
    // generation / renderer changes, surface replacements): the engine must
    // not be asked to stop before the old page is actually released.
    final Future<void>? pendingRelease = _releaseInFlight;
    if (pendingRelease != null) {
      try {
        await pendingRelease;
      } catch (_) {
        // A failed release is surfaced by the page lifecycle events; close
        // still proceeds once the teardown settled.
      }
    }
    if (!_disposed) {
      _setState(
        _state.copyWith(
          phase: OfficialWebPhase.closed,
          expectation: _emptyExpectation,
          retryReason: null,
          errorDetail: null,
        ),
      );
    }
    try {
      if (account != null && account.trim().isNotEmpty) {
        await _runtime.setEnabled(false, account, closeMode: mode);
      }
    } catch (_) {
      // The entry reports stop failures through the runtime statuses.
    }
    _closing = false;
    if (!_disposed) {
      // Publish the settled runtime fields (engineRunning / task counts).
      _setState(_state);
    }
  }

  /// Drops the current page and identity expectation when the account/AI
  /// changed: cancels the attempt, releases the surface (storage cleared),
  /// bumps [OfficialWebState.surfaceEpoch], clears the expectation and hides
  /// the overlay (`closed`). The engine and its tasks are untouched; the
  /// caller follows with [open] for the new expectation.
  void clearSurfaceForIdentityChange() {
    if (_disposed) return;
    _attempt++;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    _needsStorageClear = true;
    _expectation = _emptyExpectation;
    final Future<void> discarding = _discardSurface(expectNewSurface: false);
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.closed,
        expectation: _emptyExpectation,
        retryReason: null,
        errorDetail: null,
      ),
    );
    unawaited(discarding);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _attempt++;
    _cancelTimers();
    final StreamSubscription<OfficialRuntimeStatus>? statusSub =
        _runtimeStatusSub;
    _runtimeStatusSub = null;
    final StreamSubscription<OfficialWebSurfaceEvent>? surfaceSub =
        _surfaceEventsSub;
    _surfaceEventsSub = null;
    final OfficialWebSurface? surface = _surface;
    _surface = null;
    super.dispose();
    // Detach without blocking on the cancel futures: cancelling a subscription
    // from inside the stream's own onData callback may only complete on a
    // later real event-loop turn (never in a fake-async test zone). The page
    // release below must not wait for that.
    unawaited(_cancelSubscriptionQuietly(statusSub));
    unawaited(_cancelSubscriptionQuietly(surfaceSub));
    if (surface != null) await _disposeQuietly(surface);
  }

  // ---------------------------------------------------------------------
  // Attempt flow
  // ---------------------------------------------------------------------

  Future<void> _runOpenAttempt(models.OfficialUiExpectation expectation) async {
    if (_disposed) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    final int page = ++_pageGeneration;
    var working = expectation.withLocateRequest(
      requestId: 'req-${++_requestSeq}',
      pageGeneration: page,
      runtimeGeneration: expectation.runtimeGeneration,
    );
    _expectation = working;
    _statusSuppress++;
    bool held = true;
    void release() {
      if (held) {
        held = false;
        _statusSuppress--;
      }
    }

    try {
      _setState(
        _state.copyWith(
          phase: OfficialWebPhase.opening,
          expectation: working,
          retryReason: null,
          errorDetail: null,
        ),
      );
      // A live page of another identity must be released before we touch the
      // runtime, so no old session can leak into the new identity's page.
      if (_surface != null &&
          _viewExpectation != null &&
          !_viewExpectation!.sameIdentity(working)) {
        await _discardSurface(expectNewSurface: true);
        if (_disposed || attempt != _attempt) return;
      }
      if (_surface != null && _viewExpectation == null) {
        _needsStorageClear = true;
      }
      OfficialRuntimeStatus? status;
      try {
        status = await _runtime.refresh();
      } catch (_) {
        status = null;
      }
      if (_disposed || attempt != _attempt) return;
      if (status != null) _lastStatus = status;
      _setState(_state);
      if (status == null) {
        release();
        await _failEngineUnavailable();
        return;
      }
      if (status.phase != OfficialRuntimePhase.running) {
        release();
        await _failEngineStopped();
        return;
      }
      if (status.account != working.accountId) {
        release();
        await _failAccountMismatch();
        return;
      }
      // A running phase without an active generation is not a usable engine
      // instance: there is no generation to bind the page to.
      if (status.activeGeneration == null) {
        release();
        await _failEngineUnavailable(detail: '官方界面运行代次不可用。');
        return;
      }
      if (working.isStandaloneHome &&
          (!_standaloneRuntimeUsable(status) || working.sessionId != null)) {
        release();
        await _failEngineUnavailable(detail: '本机独立界面当前未声明可用隔离。');
        return;
      }
      // R3/G7: identity/permission gate re-check before the page route is
      // opened or loaded. A refusal is a structured stop: no openOfficialUi,
      // no page load, no locate dispatch and no reveal.
      final OfficialIdentityDecision? gateDecision = working.isStandaloneHome
          ? null
          : await _gateCheckFor(working);
      if (_disposed || attempt != _attempt) return;
      if (gateDecision != null && !gateDecision.allowed) {
        release();
        _enterRetry(OfficialWebRetryReason.identityGateRefused);
        _setState(
          _state.copyWith(
            lastGuardResult: _guardResultFor('open', gateDecision),
          ),
        );
        return;
      }
      OpenUiReceipt? receipt;
      try {
        receipt = await _runtime.openOfficialUi(working.routeTarget);
      } catch (_) {
        receipt = null;
      }
      if (_disposed || attempt != _attempt) return;
      if (receipt == null || !receipt.open) {
        release();
        await _failEngineUnavailable(
          detail: receipt == null ? '无法打开官方界面。' : '官方界面当前不可用。',
        );
        return;
      }
      // Pick up any status the runtime pushed while the route was opening.
      OfficialRuntimeStatus effective = _lastStatus ?? status;
      if (effective.phase != OfficialRuntimePhase.running) {
        release();
        await _failEngineStopped();
        return;
      }
      if (effective.account != working.accountId) {
        release();
        await _failAccountMismatch();
        return;
      }
      if (working.isStandaloneHome &&
          (!_standaloneRuntimeUsable(effective) || working.sessionId != null)) {
        release();
        await _failEngineUnavailable(detail: '本机独立界面当前未声明可用隔离。');
        return;
      }
      if (effective.baseUrl == null || effective.launchToken == null) {
        try {
          final OfficialRuntimeStatus again = await _runtime.refresh();
          if (_disposed || attempt != _attempt) return;
          _lastStatus = again;
          effective = again;
        } catch (_) {
          // Fall through: the missing URL/token is reported below.
        }
        if (_disposed || attempt != _attempt) return;
        if (effective.phase != OfficialRuntimePhase.running) {
          release();
          await _failEngineStopped();
          return;
        }
        if (effective.account != working.accountId) {
          release();
          await _failAccountMismatch();
          return;
        }
      }
      // The runtime generation is bound strictly from the live
      // activeGeneration; without a running instance there is nothing to
      // bind and the page must not be shown.
      final int? activeGeneration = effective.activeGeneration;
      if (activeGeneration == null) {
        release();
        await _failEngineUnavailable(detail: '官方界面运行代次不可用。');
        return;
      }
      final int runtimeGeneration = activeGeneration;
      working = working.copyWith(runtimeGeneration: runtimeGeneration);
      _expectation = working;
      final String? baseUrl = effective.baseUrl?.trim();
      final String? token = effective.launchToken?.trim();
      if (baseUrl == null ||
          baseUrl.isEmpty ||
          token == null ||
          token.isEmpty) {
        release();
        await _failEngineUnavailable(detail: '官方界面地址不可用。');
        return;
      }
      final Uri origin;
      final Uri launch;
      try {
        origin = models.OfficialUiUrl.root(baseUrl);
        launch = models.OfficialUiUrl.launchUri(baseUrl, token);
      } catch (_) {
        release();
        await _failEngineUnavailable(detail: '官方界面地址不可用。');
        return;
      }
      final int liveGen = runtimeGeneration;
      final bool blankSurface = _surface != null && _viewExpectation == null;
      final bool sameView =
          _surface != null &&
          _viewExpectation != null &&
          _viewExpectation!.sameIdentity(working) &&
          // R3/G3b: a changed session target or session generation is a new
          // view even for the same identity. Treating it as a new view makes
          // the old surface be released with its origin storage cleared, so
          // the old session can never be restored from page storage before
          // the new target is located.
          _viewExpectation!.sameTarget(working) &&
          _viewGeneration == liveGen &&
          _viewBaseUrl == baseUrl &&
          _viewToken == token;
      if (_surface != null && !sameView && !blankSurface) {
        await _discardSurface(expectNewSurface: true);
        if (_disposed || attempt != _attempt) return;
      }
      if (blankSurface) _needsStorageClear = true;
      _origin = origin;
      _launchUri = launch;
      _viewExpectation = working;
      _viewGeneration = liveGen;
      _viewBaseUrl = baseUrl;
      _viewToken = token;
      _viewPageGeneration = page;
      _pageLoaded = false;
      _awaitingSurface = _surface == null;
      release();
      if (_surface != null) {
        await _loadPage(attempt);
      } else {
        // Platform-view creation can fail without calling attachSurface.
        _startPageLoadTimer(attempt);
        // No surface yet: stay masked in `opening`; attachSurface continues.
        _setState(
          _state.copyWith(
            phase: OfficialWebPhase.opening,
            expectation: working,
            retryReason: null,
            errorDetail: null,
          ),
        );
      }
    } finally {
      release();
    }
  }

  Future<void> _loadPage(int attempt) async {
    final OfficialWebSurface? surface = _surface;
    final Uri? uri = _launchUri;
    if (_disposed || attempt != _attempt || surface == null || uri == null) {
      return;
    }
    final bool needsClear = _needsStorageClear || _assumeDirtyNextSurface;
    _awaitingSurface = false;
    _pageLoaded = false;
    _cancelTimers();
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loading,
        retryReason: null,
        errorDetail: null,
      ),
    );
    if (needsClear) {
      // Start the deadline before the platform call. A delayed result after
      // timeout is fenced by the attempt check below and cannot navigate.
      _documentClearInFlight = true;
      _startPageLoadTimer(attempt);
      final bool needsDocumentClear;
      try {
        needsDocumentClear = await _needsDocumentClear(surface);
      } catch (_) {
        // The previous identity/generation's cached data could not be cleared:
        // never load the new page on top of it. Stop on the load-failed page;
        // a retry clears again before loading (the flag stays set).
        if (!_disposed && attempt == _attempt && identical(surface, _surface)) {
          _enterLoadFailedKeepSurface(
            OfficialWebRetryReason.pageLoadFailed,
            detail: '无法清理官方界面缓存，已停止加载。',
          );
        }
        return;
      }
      if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
        return;
      }
      // false = storage is clean; true = API < 33 also needs a same-origin
      // document clear, which is done (and reloaded once) on PageFinished.
      // A surface released without a confirmed clean is never trusted even
      // when the new surface's native clear reports false.
      _documentClearInFlight = false;
      _standaloneNavigationStarted = false;
      _pendingDocumentClear = needsDocumentClear || _assumeDirtyNextSurface;
      // A timeout or replacement can interrupt the document-side pass. Keep
      // the obligation across attempts until that clear is actually confirmed.
      _needsStorageClear = _pendingDocumentClear;
    }
    _viewPageGeneration = _expectation.pageGeneration;
    _startPageLoadTimer(attempt);
    try {
      await surface.load(uri);
    } catch (_) {
      if (!_disposed && attempt == _attempt && identical(surface, _surface)) {
        _enterLoadFailedKeepSurface(
          OfficialWebRetryReason.pageLoadFailed,
          detail: '官方界面加载失败。',
        );
      }
    }
  }

  // ---------------------------------------------------------------------
  // Surface events
  // ---------------------------------------------------------------------

  void _onSurfaceEvent(OfficialWebSurfaceEvent event) {
    if (_disposed) return;
    if (event is OfficialWebPageStarted && _expectation.isStandaloneHome) {
      final origin = _origin;
      _standaloneNavigationStarted =
          origin != null &&
          models.OfficialUiUrl.isAllowedNavigation(origin, event.uri);
      if (_standaloneNavigationStarted &&
          _state.phase == OfficialWebPhase.loading) {
        _awaitingCleanNavigation = false;
        _schedulePoll(_attempt);
      }
    } else if (event is OfficialWebPageFinished) {
      unawaited(_onPageFinished(event.uri));
    } else if (event is OfficialWebPageFailed) {
      _onPageFailed(event);
    } else if (event is OfficialWebNavigationBlocked &&
        (_state.phase == OfficialWebPhase.loading ||
            _state.phase == OfficialWebPhase.locating)) {
      // Main-frame navigation was refused. Never show its target or wait for
      // a load callback that the blocked navigation cannot deliver.
      _enterLoadFailedKeepSurface(
        OfficialWebRetryReason.pageLoadFailed,
        detail: '官方页面导航被同源策略拦截。',
      );
    } else if (event is OfficialWebSurfaceBridgeMessage) {
      _onRawBridgeMessage(event.channel, event.raw);
    } else if (event is OfficialWebRendererGone) {
      unawaited(_onRendererGone());
    }
  }

  Future<void> _onPageFinished(Uri uri) async {
    if (_disposed || _surface == null) return;
    final OfficialWebPhase phase = _state.phase;
    if (phase != OfficialWebPhase.loading &&
        phase != OfficialWebPhase.locating) {
      // R3/G7: a page reload while the shell is ready/returned re-applies the
      // settings allowlist rules (plus page context and the bridge watcher)
      // idempotently. The state machine itself is unchanged; without a policy
      // this branch is a no-op, preserving the legacy behaviour.
      if (settingsPolicy != null &&
          (phase == OfficialWebPhase.ready ||
              phase == OfficialWebPhase.returned)) {
        final Uri? origin = _origin;
        if (origin != null &&
            models.OfficialUiUrl.isAllowedNavigation(origin, uri)) {
          unawaited(_reapplyPolicyAfterReload(uri));
        }
      }
      return;
    }
    final Uri? origin = _origin;
    if (origin == null ||
        !models.OfficialUiUrl.isAllowedNavigation(origin, uri)) {
      _enterLoadFailedKeepSurface(
        OfficialWebRetryReason.pageLoadFailed,
        detail: '官方页面导航被同源策略拦截。',
      );
      return;
    }
    final int attempt = _attempt;
    final OfficialWebSurface surface = _surface!;
    if (_documentClearInFlight || _awaitingCleanNavigation) return;
    _standaloneNavigationStarted = false;
    if (!_waitingForLocalMain && !_pendingDocumentClear) {
      _cancelTimer(_pageLoadTimer);
      _pageLoadTimer = null;
    }
    if (_pendingDocumentClear) {
      // A prior surface could have been released before its clear completed,
      // even on API 33+. Hold the mask and the original load deadline through
      // the native acknowledgement, including duplicate PageFinished events.
      _documentClearInFlight = true;
      final bool needsMore;
      try {
        needsMore = await _needsDocumentClear(surface);
      } catch (_) {
        if (!_disposed && attempt == _attempt && identical(surface, _surface)) {
          _needsStorageClear = true;
          _enterLoadFailedKeepSurface(
            OfficialWebRetryReason.pageLoadFailed,
            detail: '无法清理官方界面缓存，已停止加载。',
          );
        }
        return;
      }
      if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
        return;
      }
      if (needsMore) {
        // Still not clearable: do not loop reloading, stop on the failure page.
        _needsStorageClear = true;
        _enterLoadFailedKeepSurface(
          OfficialWebRetryReason.pageLoadFailed,
          detail: '无法清理官方界面缓存，已停止加载。',
        );
        return;
      }
      _documentClearInFlight = false;
      _pendingDocumentClear = false;
      _assumeDirtyNextSurface = false;
      _needsStorageClear = false;
      _standaloneNavigationStarted = false;
      _awaitingCleanNavigation = _expectation.isStandaloneHome;
      _pageLoaded = false;
      _observation = models.OfficialUiObservation.empty;
      _observationReported = false;
      _setState(_state.copyWith(phase: OfficialWebPhase.loading));
      _startPageLoadTimer(attempt);
      try {
        if (_expectation.isStandaloneHome) {
          // The clear also expired the cookie issued by the local redirect.
          // Relaunch only the verified in-memory URL for this attempt, once.
          final launch = _launchUri;
          if (launch == null ||
              !models.OfficialUiUrl.isAllowedNavigation(origin, launch)) {
            throw StateError('Missing local launch origin');
          }
          await surface.load(launch);
        } else {
          await surface.reload();
        }
      } catch (_) {
        if (!_disposed && attempt == _attempt && identical(surface, _surface)) {
          _enterLoadFailedKeepSurface(
            OfficialWebRetryReason.pageLoadFailed,
            detail: '官方界面加载失败。',
          );
        }
        return;
      }
      return;
    }
    _pageLoaded = true;
    if (_waitingForLocalMain) {
      // PageFinished can precede DSH binding the conversation by seconds.
      // Poll under the original, fixed load deadline without extending it.
      _schedulePoll(attempt);
    } else if (phase == OfficialWebPhase.loading) {
      _beginLocating(attempt);
    } else {
      // A second main-frame load while locating: the Go bridge hop (or a
      // reload). The previous document's evidence is gone; re-inject the page
      // context and re-probe. Never dispatch a second locate request.
      _observation = models.OfficialUiObservation.empty;
      _observationReported = false;
    }
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    final models.OfficialUiExpectation exp = _expectation;
    await _safeEvaluate(
      surface,
      _scripts.pageContextScript(
        requestId: exp.requestId,
        pageGeneration: exp.pageGeneration,
      ),
    );
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    if (models.OfficialUiUrl.carriesLaunchToken(uri)) {
      await _safeEvaluate(surface, _scripts.cleanUrlScript());
      if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
        return;
      }
    }
    await _safeEvaluate(surface, _scripts.injectBridgeScript());
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    await _applySettingsPolicyScript(surface);
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    if (_expectation.isStandaloneHome) {
      await _safeEvaluate(surface, _standaloneProbe());
    } else {
      await _safeEvaluate(surface, _scripts.probeCapabilitiesScript());
      if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
        return;
      }
      await _safeEvaluate(surface, _scripts.probeStateScript());
    }
  }

  void _beginLocating(int attempt) {
    if (_disposed || attempt != _attempt) return;
    _cancelTimer(_pageLoadTimer);
    _pageLoadTimer = null;
    _setState(_state.copyWith(phase: OfficialWebPhase.locating));
    _startLocateTimer(attempt);
    _schedulePoll(attempt);
  }

  /// Bounds each page load, including main-view startup after a local restore.
  void _startPageLoadTimer(int attempt) {
    _cancelTimer(_pageLoadTimer);
    final timeout = _expectation.isStandaloneHome
        ? _timings.standalonePageLoadTimeout
        : _timings.pageLoadTimeout;
    _pageLoadTimer = _scheduler.schedule(timeout, () {
      _pageLoadTimer = null;
      final attaching =
          _awaitingSurface && _state.phase == OfficialWebPhase.opening;
      if (_disposed ||
          attempt != _attempt ||
          (!attaching && _state.phase != OfficialWebPhase.loading)) {
        return;
      }
      _enterLoadFailedKeepSurface(
        OfficialWebRetryReason.pageLoadFailed,
        detail: attaching
            ? '官方界面创建超时，请重试。'
            : _documentClearInFlight
            ? '官方界面缓存清理超时，已停止加载。'
            : '官方界面加载超时。',
      );
    });
  }

  void _onPageFailed(OfficialWebPageFailed event) {
    if (_disposed) return;
    final OfficialWebPhase phase = _state.phase;
    if (phase != OfficialWebPhase.loading &&
        phase != OfficialWebPhase.locating) {
      return;
    }
    final String? code = _safeCode(event.code);
    _enterLoadFailedKeepSurface(
      OfficialWebRetryReason.pageLoadFailed,
      detail: code == null ? '官方界面加载失败。' : '官方界面加载失败（$code）。',
    );
  }

  Future<void> _onRendererGone() async {
    if (_disposed || _closing) return;
    final OfficialWebPhase phase = _state.phase;
    if (phase == OfficialWebPhase.returned) {
      await _abandonSurfaceAndClose();
      return;
    }
    if (phase == OfficialWebPhase.closed || phase == OfficialWebPhase.closing) {
      final int attempt = ++_attempt;
      _cancelTimers();
      _resetPageTracking();
      _reenterLocate = false;
      _launchUri = null;
      _origin = null;
      await _discardSurface(expectNewSurface: false);
      if (_disposed || _closing || attempt != _attempt) return;
      _setState(_state);
      return;
    }
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    // Show the failure page immediately: this callback can run inside the
    // surface's own onData, where awaiting the subscription cancel / page
    // release may only complete on a later event-loop turn. Release the dead
    // page afterwards and then publish the bumped surface epoch.
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loadFailed,
        retryReason: OfficialWebRetryReason.rendererGone,
        errorDetail: _detailForReason(OfficialWebRetryReason.rendererGone),
      ),
    );
    // The native WebView is gone (crashed or reclaimed): always discard the
    // surface, even a blank one we would otherwise keep for a retry. A kept
    // blank surface would be dead and the retry would load onto it.
    await _discardSurface(expectNewSurface: false);
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  // ---------------------------------------------------------------------
  // Bridge messages
  // ---------------------------------------------------------------------

  void _onRawBridgeMessage(String channel, String raw) {
    if (_disposed) return;
    models.OfficialWebPageMessage? decoded;
    try {
      decoded = models.decodeOfficialWebMessage(channel, raw);
    } catch (_) {
      decoded = null;
    }
    if (decoded == null) return;
    if (decoded is models.OfficialWebBridgeMessage) {
      final Map<String, Object?> payload = decoded.payload;
      switch (decoded.kind) {
        case 'capabilities':
          _onCapabilitiesPayload(payload);
        case 'state':
          _onStatePayload(payload);
        case 'openResult':
          _onOpenResultPayload(payload);
        case 'standaloneHome':
          _onStandaloneHomePayload(payload);
        case 'standaloneDocument':
          // Android can wait on a subresource after the DSH application is
          // already mounted. A current same-origin boot signal runs the
          // usual clear, injection and readiness checks, never a direct reveal.
          final origin = _origin;
          if (origin != null &&
              _awaitingStandaloneDocument &&
              _matchesCurrentRequest(payload)) {
            unawaited(_onPageFinished(origin));
          }
        default:
          break;
      }
    } else if (decoded is models.OfficialWebGoOpenResult) {
      _onGoOpenResult(decoded);
    } else if (decoded is models.OfficialWebGoSessionState) {
      _onGoSessionState(decoded);
    } else if (decoded is models.OfficialWebSettingsPolicyMessage) {
      _onSettingsPolicyMessage(decoded);
    } else if (decoded is models.OfficialWebSettingsNavigateRequest) {
      _onSettingsNavigateRequest(decoded);
    } else if (decoded is models.OfficialWebIdentityGuardRequest) {
      _onIdentityGuardRequest(decoded);
    }
  }

  // ---------------------------------------------------------------------
  // R3/G7 settings allowlist + runtime identity gate
  // ---------------------------------------------------------------------

  /// Whether the allowlist is injected/enforced for the current shell. The
  /// production wiring (entry) always passes [OfficialSettingsPolicy.standard];
  /// tests may construct a controller without it to keep legacy behaviour.
  bool get settingsPolicyActive => settingsPolicy != null;

  /// Entry/query API: is this settings entry allowed in the official UI?
  /// Unknown ids fail closed.
  OfficialSettingsDecision settingsEntryDecision(String id) =>
      settingsPolicy?.evaluate(id) ??
      OfficialSettingsDecision(
        id: id,
        kind: OfficialSettingsDecisionKind.unknown,
      );

  /// Entry/query API: is this `/settings/...` route navigable? Managed and
  /// unknown routes (and a missing policy) are refused. This is the
  /// controller-side backstop for a route the page asks to open; the page
  /// script itself blocks link clicks and SPA history changes.
  bool isSettingsRouteAllowed(String route) =>
      settingsPolicy?.canNavigate(route) ?? false;

  static List<String> _recoveryWires(List<OfficialIdentityRecovery> recovery) =>
      <String>[for (final item in recovery) item.wire];

  /// R3/G7 guard: sidebar/recent/session list for the *current* identity.
  /// Never forwards anything to the page on refusal; a refusal is recorded in
  /// [OfficialWebState.lastGuardResult] and notifies listeners.
  Future<OfficialIdentityListResult> guardSidebar() async {
    final gate = identityGate;
    if (gate == null) {
      final result = _listGateUnavailable();
      _recordListGuardDenial('sidebar', result);
      return result;
    }
    final result = await gate.sidebar();
    if (result.refused) _recordListGuardDenial('sidebar', result);
    return result;
  }

  /// R3/G7 guard: newest [limit] mapped sessions of the current identity.
  Future<OfficialIdentityListResult> guardRecent({int limit = 20}) async {
    final gate = identityGate;
    if (gate == null) {
      final result = _listGateUnavailable();
      _recordListGuardDenial('recent', result);
      return result;
    }
    final result = await gate.recent(limit: limit);
    if (result.refused) _recordListGuardDenial('recent', result);
    return result;
  }

  /// R3/G7 guard: search restricted to the current identity's mapped sessions.
  Future<OfficialIdentityListResult> guardSearch(
    String query, {
    Iterable<String> candidateSessionIds = const <String>[],
  }) async {
    final gate = identityGate;
    if (gate == null) {
      final result = _listGateUnavailable();
      _recordListGuardDenial('search', result);
      return result;
    }
    final result = await gate.search(
      query,
      candidateSessionIds: candidateSessionIds,
    );
    if (result.refused) _recordListGuardDenial('search', result);
    return result;
  }

  /// R3/G7 guard: export requires an active mapping, the exact current session
  /// generation and an explicit approval.
  Future<OfficialIdentityDecision> guardExport({
    required String sessionId,
    required int sessionGeneration,
    required bool approved,
  }) async {
    final gate = identityGate;
    final result = gate == null
        ? _decisionGateUnavailable()
        : await gate.exportSession(
            sessionId: sessionId,
            sessionGeneration: sessionGeneration,
            approved: approved,
          );
    if (result.refused) _recordDecisionGuardDenial('export', result);
    return result;
  }

  /// R3/G7 guard: fork a session. The returned plan must be fenced/committed
  /// by the G3b session coordinator (see the returned plan); this controller
  /// never creates the fork itself and never reveals it when the gate refuses.
  Future<OfficialIdentityForkResult> guardFork({
    required String sessionId,
    required int sessionGeneration,
    required String newSessionId,
    required String newConversationId,
    String? workspaceId,
  }) async {
    final gate = identityGate;
    final result = gate == null
        ? _forkGateUnavailable()
        : await gate.forkSession(
            sessionId: sessionId,
            sessionGeneration: sessionGeneration,
            newSessionId: newSessionId,
            newConversationId: newConversationId,
            workspaceId: workspaceId,
          );
    if (result.refused) _recordForkGuardDenial('fork', result);
    return result;
  }

  /// R3/G7 guard: subtask inherits identity + approval tier, never widened.
  Future<OfficialIdentityDecision> guardSubtask({
    required String sessionId,
    required int sessionGeneration,
    required OfficialApprovalTier inheritedTier,
    required OfficialApprovalTier requestedTier,
  }) async {
    final gate = identityGate;
    final result = gate == null
        ? _decisionGateUnavailable()
        : await gate.subtask(
            sessionId: sessionId,
            sessionGeneration: sessionGeneration,
            inheritedTier: inheritedTier,
            requestedTier: requestedTier,
          );
    if (result.refused) _recordDecisionGuardDenial('subtask', result);
    return result;
  }

  /// R3/G7 guard: workspace path must stay inside an approved root.
  Future<OfficialIdentityWorkspaceResult> guardWorkspace({
    required String path,
  }) async {
    final gate = identityGate;
    final result = gate == null
        ? _workspaceGateUnavailable()
        : await gate.workspace(path: path);
    if (result.refused) _recordWorkspaceGuardDenial('workspace', result);
    return result;
  }

  void _recordListGuardDenial(
    String operation,
    OfficialIdentityListResult result,
  ) {
    if (_disposed) return;
    _setState(
      _state.copyWith(
        lastGuardResult: models.OfficialWebGuardResult(
          guardId: operation,
          operation: operation,
          allowed: false,
          code: result.code,
          recovery: <String>[for (final item in result.recovery) item.wire],
        ),
      ),
    );
  }

  void _recordDecisionGuardDenial(
    String operation,
    OfficialIdentityDecision result,
  ) {
    if (_disposed) return;
    _setState(
      _state.copyWith(lastGuardResult: _guardResultFor(operation, result)),
    );
  }

  void _recordForkGuardDenial(
    String operation,
    OfficialIdentityForkResult result,
  ) {
    if (_disposed) return;
    _setState(
      _state.copyWith(
        lastGuardResult: models.OfficialWebGuardResult(
          guardId: operation,
          operation: operation,
          allowed: false,
          code: result.code,
          recovery: <String>[for (final item in result.recovery) item.wire],
        ),
      ),
    );
  }

  void _recordWorkspaceGuardDenial(
    String operation,
    OfficialIdentityWorkspaceResult result,
  ) {
    if (_disposed) return;
    _setState(
      _state.copyWith(
        lastGuardResult: models.OfficialWebGuardResult(
          guardId: operation,
          operation: operation,
          allowed: false,
          code: result.code,
          recovery: <String>[for (final item in result.recovery) item.wire],
        ),
      ),
    );
  }

  OfficialIdentityListResult _listGateUnavailable() =>
      OfficialIdentityListResult.deny(
        OfficialIdentityDenial.noActiveIdentity,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
        ],
      );

  OfficialIdentityDecision _decisionGateUnavailable() =>
      OfficialIdentityDecision.deny(
        OfficialIdentityDenial.noActiveIdentity,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
        ],
      );

  OfficialIdentityForkResult _forkGateUnavailable() =>
      OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.noActiveIdentity,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
        ],
      );

  OfficialIdentityWorkspaceResult _workspaceGateUnavailable() =>
      OfficialIdentityWorkspaceResult.deny(
        OfficialIdentityDenial.noActiveIdentity,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
        ],
      );

  void _onSettingsPolicyMessage(
    models.OfficialWebSettingsPolicyMessage message,
  ) {
    if (_disposed || settingsPolicy == null) return;
    final exp = _expectation;
    // Staleness: a report from an older request/page is dropped, never acted
    // on. Only reports carrying the current page context are evidence.
    if (message.requestId == null || message.requestId != exp.requestId) return;
    if (message.pageGeneration == null ||
        message.pageGeneration != exp.pageGeneration) {
      return;
    }
    if (message.blocked) {
      // The controller-side backstop re-evaluates the allowlist: a block report
      // for an allowlisted route (or with no route/entry) is not accepted as
      // policy evidence; a managed/unknown route/entry is recorded as a
      // refusal and nothing is forwarded.
      final String? route = message.route;
      if (route != null && settingsPolicy!.canNavigate(route)) return;
      if (route == null && message.entryId == null) return;
    }
    _recordPolicyEvent(
      models.OfficialWebPolicyEvent(
        kind: message.blocked ? 'blocked' : 'applied',
        route: message.route,
        entryId: message.entryId,
        reason: message.reason,
      ),
    );
  }

  void _onSettingsNavigateRequest(
    models.OfficialWebSettingsNavigateRequest request,
  ) {
    if (_disposed || settingsPolicy == null) return;
    final exp = _expectation;
    if (request.requestId == null || request.requestId != exp.requestId) return;
    if (request.pageGeneration == null ||
        request.pageGeneration != exp.pageGeneration) {
      return;
    }
    final decision = settingsPolicy!.evaluateRoute(request.route);
    if (decision.allowed) return; // allowlisted: the page navigates normally
    // Managed/unknown route: refused at the controller boundary, recorded,
    // and never forwarded (no navigation script is injected, no runtime call).
    _recordPolicyEvent(
      models.OfficialWebPolicyEvent(
        kind: 'blocked',
        route: decision.route,
        reason: 'controller',
      ),
    );
  }

  void _recordPolicyEvent(models.OfficialWebPolicyEvent event) {
    final next = <models.OfficialWebPolicyEvent>[..._state.policyEvents, event];
    const int maxEvents = 50;
    _setState(
      _state.copyWith(
        policyEvents: next.length > maxEvents
            ? next.sublist(next.length - maxEvents)
            : next,
      ),
    );
  }

  void _onIdentityGuardRequest(models.OfficialWebIdentityGuardRequest request) {
    if (_disposed) return;
    final exp = _expectation;
    if (request.requestId == null || request.requestId != exp.requestId) return;
    if (request.pageGeneration == null ||
        request.pageGeneration != exp.pageGeneration) {
      return;
    }
    unawaited(_evaluateIdentityGuard(request));
  }

  Future<void> _evaluateIdentityGuard(
    models.OfficialWebIdentityGuardRequest request,
  ) async {
    final models.OfficialWebGuardResult result = await _runIdentityGuard(
      request,
    );
    if (_disposed) return;
    _setState(_state.copyWith(lastGuardResult: result));
    final surface = _surface;
    if (surface != null) {
      await _safeEvaluate(
        surface,
        _scripts.identityGuardResultScript(result.toJson()),
      );
    }
  }

  Future<models.OfficialWebGuardResult> _runIdentityGuard(
    models.OfficialWebIdentityGuardRequest request,
  ) async {
    final gate = identityGate;
    models.OfficialWebGuardResult make({
      required String code,
      required bool allowed,
      List<String> recovery = const <String>[],
      Map<String, Object?>? payload,
    }) => models.OfficialWebGuardResult(
      guardId: request.guardId,
      operation: request.operation,
      allowed: allowed,
      code: code,
      recovery: recovery,
      payload: payload,
      requestId: request.requestId,
      pageGeneration: request.pageGeneration,
    );

    if (gate == null) {
      return make(code: 'no_active_identity', allowed: false);
    }
    final sessionId = request.sessionId ?? '';
    final sessionGeneration = request.sessionGeneration ?? 0;
    switch (request.operation) {
      case 'sidebar':
        final result = await gate.sidebar();
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
          payload: result.allowed
              ? <String, Object?>{'sessionIds': result.sessionIds}
              : null,
        );
      case 'recent':
        final result = await gate.recent(limit: 20);
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
          payload: result.allowed
              ? <String, Object?>{'sessionIds': result.sessionIds}
              : null,
        );
      case 'search':
        final result = await gate.search(
          request.query ?? '',
          candidateSessionIds: request.candidateSessionIds,
        );
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
          payload: result.allowed
              ? <String, Object?>{'sessionIds': result.sessionIds}
              : null,
        );
      case 'export':
        final result = await gate.exportSession(
          sessionId: sessionId,
          sessionGeneration: sessionGeneration,
          approved: request.approved,
        );
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
        );
      case 'fork':
        final result = await gate.forkSession(
          sessionId: sessionId,
          sessionGeneration: sessionGeneration,
          newSessionId: request.newSessionId ?? '',
          newConversationId: request.newConversationId ?? '',
        );
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
          payload: result.plan?.toJson(),
        );
      case 'subtask':
        OfficialApprovalTier? inherited;
        OfficialApprovalTier? requested;
        try {
          inherited = OfficialApprovalTier.parse(request.inheritedTier);
          requested = OfficialApprovalTier.parse(request.requestedTier);
        } on FormatException {
          return make(code: 'invalid_request', allowed: false);
        }
        final result = await gate.subtask(
          sessionId: sessionId,
          sessionGeneration: sessionGeneration,
          inheritedTier: inherited,
          requestedTier: requested,
        );
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
        );
      case 'workspace':
        final result = await gate.workspace(path: request.path ?? '');
        return make(
          code: result.code,
          allowed: result.allowed,
          recovery: _recoveryWires(result.recovery),
          payload: <String, Object?>{
            if (result.normalizedPath != null)
              'normalizedPath': result.normalizedPath,
            if (result.approvedRoot != null)
              'approvedRoot': result.approvedRoot,
          },
        );
      default:
        return make(code: 'invalid_request', allowed: false);
    }
  }

  Future<void> _applySettingsPolicyScript(OfficialWebSurface surface) async {
    final policy = settingsPolicy;
    if (policy == null) return;
    await _safeEvaluate(
      surface,
      _scripts.settingsPolicyScript(policy.toJson()),
    );
  }

  /// R3/G7: re-applies page context, the read-only bridge watcher and the
  /// settings allowlist script after a reload of an already-ready page. The
  /// script is idempotent (install guard + re-apply), so repeated reloads never
  /// duplicate listeners/observers. No locate, reveal or phase change happens.
  Future<void> _reapplyPolicyAfterReload(Uri uri) async {
    final OfficialWebSurface? surface = _surface;
    final Uri? origin = _origin;
    if (_disposed || surface == null || origin == null) return;
    if (!models.OfficialUiUrl.isAllowedNavigation(origin, uri)) return;
    final int attempt = _attempt;
    final models.OfficialUiExpectation exp = _expectation;
    await _safeEvaluate(
      surface,
      _scripts.pageContextScript(
        requestId: exp.requestId,
        pageGeneration: exp.pageGeneration,
      ),
    );
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    await _safeEvaluate(surface, _scripts.injectBridgeScript());
    if (_disposed || attempt != _attempt || !identical(surface, _surface)) {
      return;
    }
    await _applySettingsPolicyScript(surface);
  }

  /// Capabilities must carry the exact current request/page context: a missing
  /// or mistyped id is ignored, never trusted as "current".
  bool _matchesCurrentRequest(Map<String, Object?> payload) {
    final models.OfficialUiExpectation exp = _expectation;
    final Object? rid = payload['requestId'];
    final Object? page = payload['pageGeneration'];
    if (rid is! String || rid != exp.requestId) return false;
    if (page is! int || page != exp.pageGeneration) return false;
    return true;
  }

  void _onCapabilitiesPayload(Map<String, Object?> payload) {
    if (_expectation.isStandaloneHome) return;
    if (_state.phase != OfficialWebPhase.locating) return;
    if (!_matchesCurrentRequest(payload)) return;
    _onCapabilities(
      openSession: payload['openSession'] == true,
      goBridge: payload['goBridge'] == true,
    );
  }

  void _onCapabilities({required bool openSession, required bool goBridge}) {
    if (_state.phase != OfficialWebPhase.locating) return;
    _capabilities = (openSession: openSession, goBridge: goBridge);
    _capsSeen = true;
    _maybeDispatchLocate();
  }

  void _onStatePayload(Map<String, Object?> payload) {
    if (_expectation.isStandaloneHome) return;
    if (_state.phase != OfficialWebPhase.locating) return;
    final models.OfficialUiExpectation exp = _expectation;
    models.OfficialUiObservation observation;
    try {
      observation = models.OfficialUiObservation.fromJson(payload);
    } catch (_) {
      return;
    }
    // Stale callbacks (older request id / page generation) are ignored: they
    // can neither reveal nor fail the current page.
    if (observation.requestId != exp.requestId ||
        observation.pageGeneration != exp.pageGeneration) {
      return;
    }
    _observationReported = true;
    _observation = observation;
    _onObservationUpdated();
  }

  String _standaloneProbe() => _scripts.standaloneHomeProbeScript(
    localSessionId: _localSelection?.sessionId,
  );

  void _onStandaloneHomePayload(Map<String, Object?> payload) {
    if (!_expectation.isStandaloneHome ||
        !_pageLoaded ||
        (_state.phase != OfficialWebPhase.locating && !_waitingForLocalMain)) {
      return;
    }
    final exp = _expectation;
    if (payload['requestId'] != exp.requestId ||
        payload['pageGeneration'] != exp.pageGeneration) {
      return;
    }
    final loaded = payload['pageLoaded'];
    final interactive = payload['interactive'];
    final tokenCleared = payload['tokenCleared'];
    if (loaded is! bool || interactive is! bool || tokenCleared is! bool) {
      return;
    }
    final local = _localSelection;
    final selected =
        local == null || payload['visibleSessionId'] == local.sessionId;
    if (_waitingForLocalMain) {
      if (!loaded ||
          !tokenCleared ||
          (!selected && payload['hasBoundMain'] != true)) {
        return;
      }
      // Any bound main view starts the locate deadline. Only the exact
      // selection, live identity and runtime can allow the page to be shown.
      _beginLocating(_attempt);
    }
    _observationReported = true;
    _observation = models.OfficialUiObservation(
      requestId: exp.requestId,
      pageGeneration: exp.pageGeneration,
      workspaceReady: loaded,
      historyReady: interactive && tokenCleared && selected,
      observedBoundary: 0,
    );
    if (local != null && !selected && loaded && interactive && tokenCleared) {
      unawaited(_restoreLocalSession(local));
      return;
    }
    _onObservationUpdated();
  }

  void _onOpenResultPayload(Map<String, Object?> payload) {
    if (_expectation.isStandaloneHome) {
      if (_localSelection != null &&
          _openDispatched &&
          (_state.phase == OfficialWebPhase.locating ||
              _state.phase == OfficialWebPhase.loading) &&
          _matchesCurrentRequest(payload) &&
          payload['via'] == 'localRestore' &&
          payload['ok'] == false) {
        _enterRetry(OfficialWebRetryReason.targetMissing);
      }
      return;
    }
    if (_state.phase != OfficialWebPhase.locating) return;
    final models.OfficialUiExpectation exp = _expectation;
    final Object? rid = payload['requestId'];
    // A locate result must carry the current request id; anything else is
    // stale (or unbound) and ignored. If it carries a page generation, that
    // must be the current page too (a result from the previous page of the
    // same request id can never fail or settle the new page).
    if (rid is! String || rid != exp.requestId) return;
    final Object? page = payload['pageGeneration'];
    if (page != null && (page is! int || page != exp.pageGeneration)) return;
    final Object? ok = payload['ok'];
    if (ok == true) return; // accepted; readiness evidence decides the reveal
    if (ok != false) return;
    final String? via = payload['via'] is String
        ? payload['via'] as String
        : _locateVia;
    final String? step = payload['step'] is String
        ? payload['step'] as String
        : null;
    final String? reason = payload['reason'] is String
        ? payload['reason'] as String
        : null;
    _enterRetry(_openFailureReason(via: via, step: step, reason: reason));
  }

  void _onGoOpenResult(models.OfficialWebGoOpenResult result) {
    if (_state.phase != OfficialWebPhase.locating) return;
    // The Go bridge carries no request id: bind its callbacks to the attempt
    // that dispatched it so a late result from an older attempt is ignored.
    if (_locateVia != 'goBridge' || !_hopUsed) return;
    if (_goAttempt != _attempt) return;
    if (result.ok) return; // selection only; readiness evidence decides
    _enterRetry(_openFailureReason(via: 'goBridge', step: result.step));
  }

  void _onGoSessionState(models.OfficialWebGoSessionState state) {
    if (_state.phase != OfficialWebPhase.locating) return;
    if (_locateVia != 'goBridge') return;
    if (_goAttempt != _attempt) return;
    // The Go bridge only proves which session it selected; it is never
    // readiness evidence (workspace/history/boundary still need the trusted
    // extension's state).
    _goStateSession = state.sessionId;
  }

  void _onObservationUpdated() {
    if (_state.phase != OfficialWebPhase.locating) return;
    final models.OfficialUiExpectation exp = _expectation;
    final String? target = exp.sessionId;
    final String? actual = _observation.actualSessionId;
    if (target != null && !_openDispatched) {
      // A locate dispatch is still pending (capabilities unknown, or just not
      // evaluated yet). Evidence collected before the open hook was invoked -
      // for example the page's own home state (actualSessionId='session-home',
      // historyReady=true) - must never be judged a mismatch: the page simply
      // has not been asked to open the target yet. The one exception is
      // re-entry onto a page that already shows the pinned target: there is
      // nothing to dispatch, so readiness can be verified immediately.
      if (!(_reenterLocate && actual == target)) {
        _maybeDispatchLocate();
        return;
      }
    }
    _evaluateReadiness();
  }

  void _maybeDispatchLocate() {
    final models.OfficialUiExpectation exp = _expectation;
    if (_disposed || _state.phase != OfficialWebPhase.locating) return;
    if (_openDispatched || _locateVia != null) return;
    final String? target = exp.sessionId;
    if (target == null) return; // home / independent view: no locate call
    final ({bool openSession, bool goBridge})? caps = _capabilities;
    if (caps == null) return;
    if (_reenterLocate) {
      if (!_observationReported) return;
      if (_observation.actualSessionId == target) return;
    }
    if (caps.openSession) {
      _dispatchLocateGuarded('openSession', target);
    } else if (caps.goBridge) {
      _dispatchLocateGuarded('goBridge', target);
    } else {
      _enterRetry(OfficialWebRetryReason.bridgeUnavailable);
    }
  }

  /// R3/G7: before the locate hook is forwarded to the page, the identity gate
  /// re-checks that the target session is still an active mapping of the
  /// current identity. With no gate injected the legacy path is unchanged.
  void _dispatchLocateGuarded(String via, String target) {
    if (_openDispatched || _locateVia != null) return;
    final OfficialIdentityGate? gate = identityGate;
    if (gate == null) {
      _dispatchLocate(via, target);
      return;
    }
    if (_locateGateInFlight) return;
    _locateGateInFlight = true;
    final int attempt = _attempt;
    final models.OfficialUiExpectation exp = _expectation;
    unawaited(() async {
      OfficialIdentityDecision? decision;
      try {
        decision = await _gateCheckFor(exp);
      } catch (_) {
        decision = OfficialIdentityDecision.deny(
          OfficialIdentityDenial.mappingUnavailable,
          recovery: const <OfficialIdentityRecovery>[
            OfficialIdentityRecovery.reenter,
          ],
        );
      }
      _locateGateInFlight = false;
      if (_disposed ||
          attempt != _attempt ||
          _state.phase != OfficialWebPhase.locating) {
        return;
      }
      if (decision != null && !decision.allowed) {
        _enterRetry(OfficialWebRetryReason.identityGateRefused);
        _setState(
          _state.copyWith(lastGuardResult: _guardResultFor('locate', decision)),
        );
        return;
      }
      _dispatchLocate(via, target);
    }());
  }

  void _dispatchLocate(String via, String target) {
    if (_openDispatched || _locateVia != null) return;
    _locateVia = via;
    _openDispatched = true;
    final OfficialWebSurface? surface = _surface;
    final int attempt = _attempt;
    final String requestId = _expectation.requestId;
    if (surface == null) {
      _enterRetry(OfficialWebRetryReason.bridgeUnavailable);
      return;
    }
    if (via == 'openSession') {
      unawaited(() async {
        try {
          await surface.evaluate(
            _scripts.openSessionScript(target, requestId: requestId),
          );
        } catch (_) {
          if (!_disposed && attempt == _attempt) {
            _enterRetry(OfficialWebRetryReason.bridgeUnavailable);
          }
        }
      }());
    } else {
      // The Go bridge performs at most one hop; a second PageFinished while
      // locating only re-probes and never calls __dshAppOpen again.
      _hopUsed = true;
      _goAttempt = attempt;
      unawaited(() async {
        try {
          await surface.evaluate(
            _scripts.goBridgeOpenSessionScript(target, requestId: requestId),
          );
        } catch (_) {
          if (!_disposed && attempt == _attempt) {
            _enterRetry(OfficialWebRetryReason.bridgeUnavailable);
          }
        }
      }());
    }
  }

  // ---------------------------------------------------------------------
  // Readiness
  // ---------------------------------------------------------------------

  bool _standaloneRuntimeUsable(OfficialRuntimeStatus status) =>
      status.phase == OfficialRuntimePhase.running &&
      status.activeGeneration != null &&
      status.activeGeneration == status.generation &&
      status.standaloneHomeSupported &&
      status.standaloneHomeDataIsolated &&
      status.baseUrl?.trim().isNotEmpty == true &&
      status.launchToken?.trim().isNotEmpty == true;

  /// Live-runtime half of the reveal proof: the engine must still be running
  /// for the expected account and the bound runtime generation, and the
  /// expectation's identity must not have changed since the page was opened.
  bool _runtimeConfirms() {
    final OfficialRuntimeStatus? status = _lastStatus;
    final models.OfficialUiExpectation exp = _expectation;
    if (status == null) return false;
    if (status.phase != OfficialRuntimePhase.running) return false;
    if (status.account == null || status.account != exp.accountId) return false;
    if (exp.runtimeGeneration == null) return false;
    // Strictly the live active generation: `generation` is only the last
    // allocated counter and must never stand in for the running instance.
    final int? active = status.activeGeneration;
    if (active == null || active != exp.runtimeGeneration) return false;
    final models.OfficialUiExpectation? view = _viewExpectation;
    if (view == null) return false;
    if (!view.sameIdentity(exp)) return false;
    return true;
  }

  void _evaluateReadiness() {
    final models.OfficialUiExpectation exp = _expectation;
    if (_disposed || exp.accountId.isEmpty) return;
    if (_state.phase != OfficialWebPhase.locating) return;
    final models.OfficialUiReadinessResult result = models
        .evaluateOfficialUiReadiness(
          expectation: exp,
          observation: _observation,
        );
    if (result.ready) {
      // Never reveal on a possibly cached status: re-read the live runtime
      // first (see _verifyRuntimeAndReveal).
      unawaited(_verifyRuntimeAndReveal());
      return;
    }
    if (result.mismatch) {
      // A different session (or session generation) on the page cannot be
      // told apart from an in-flight state emitted by the old document before
      // the open hook ran: bridge messages and the open script are queued
      // independently, so a pre-switch state can arrive after the dispatch.
      // Such a mismatch is therefore judged at the locate deadline instead
      // (see _timeoutReason: actual != target -> targetExpired, actual == null
      // -> targetMissing, generation mismatch -> targetExpired). Boundary and
      // locate-failure results stay immediate.
      if (result.reason == models.OfficialUiMismatchReason.sessionMismatch ||
          result.reason ==
              models.OfficialUiMismatchReason.sessionGenerationMismatch) {
        return;
      }
      _enterRetry(_retryReasonForMismatch(result.reason));
      return;
    }
    // pending / stale: stay masked and keep waiting until the locate timeout.
  }

  /// Reveal gate: page evidence is ready, but the mask is only removed after a
  /// fresh runtime read still proves `running` + expected account + expected
  /// `activeGeneration` + unchanged identity. A failed refresh, a non-running
  /// engine, a changed account/generation or any attempt/page change keeps the
  /// mask up (state handling or the locate timeout decides what happens next).
  Future<void> _verifyRuntimeAndReveal() async {
    if (_disposed || _revealInFlight) return;
    if (_state.phase != OfficialWebPhase.locating) return;
    final int attempt = _attempt;
    final int seq = ++_revealSeq;
    _revealInFlight = true;
    // refresh() also broadcasts the status. Keep that echo and page polls
    // from superseding this check while the live mapping is being read.
    try {
      await _verifyReveal(attempt, seq);
    } finally {
      if (attempt == _attempt && seq == _revealSeq) {
        _revealInFlight = false;
      }
    }
  }

  Future<void> _verifyReveal(int attempt, int seq) async {
    OfficialRuntimeStatus? fresh;
    try {
      fresh = await _runtime.refresh();
    } catch (_) {
      fresh = null;
    }
    if (_disposed || seq != _revealSeq || attempt != _attempt) {
      // A newer attempt or teardown superseded this check; it owns the flag.
      return;
    }
    if (fresh == null) return; // keep masked; next observation or timeout
    _lastStatus = fresh;
    _setState(_state);
    if (_state.phase != OfficialWebPhase.locating) return;
    final models.OfficialUiReadinessResult result = models
        .evaluateOfficialUiReadiness(
          expectation: _expectation,
          observation: _observation,
        );
    if (!result.ready || !_runtimeConfirms()) return;
    if (_expectation.isStandaloneHome && !_standaloneRuntimeUsable(fresh)) {
      return;
    }
    // R3/G7: every reveal re-checks the identity gate against the live
    // mapping state (revoked/retired/stale/cross-account since the page was
    // opened blocks the unmask and shows the structured retry page).
    final local = _localSelection;
    if (local != null ||
        (identityGate != null && !_expectation.isStandaloneHome)) {
      OfficialIdentityDecision? gateDecision;
      try {
        gateDecision = await _gateCheckFor(local ?? _expectation);
      } catch (_) {
        gateDecision = OfficialIdentityDecision.deny(
          OfficialIdentityDenial.mappingUnavailable,
          recovery: const <OfficialIdentityRecovery>[
            OfficialIdentityRecovery.reenter,
            OfficialIdentityRecovery.rebuild,
          ],
        );
      }
      if (_disposed ||
          seq != _revealSeq ||
          attempt != _attempt ||
          _state.phase != OfficialWebPhase.locating) {
        return;
      }
      if (local != null &&
          (gateDecision?.allowed != true || !_localSelectionAllowed(local))) {
        _enterRetry(OfficialWebRetryReason.identityGateRefused);
        return;
      }
      if (gateDecision != null && !gateDecision.allowed) {
        _enterRetry(OfficialWebRetryReason.identityGateRefused);
        _setState(
          _state.copyWith(
            lastGuardResult: _guardResultFor('reveal', gateDecision),
          ),
        );
        return;
      }
    }
    // A new observation or status may have arrived during the identity read.
    if (!_runtimeConfirms() ||
        !models
            .evaluateOfficialUiReadiness(
              expectation: _expectation,
              observation: _observation,
            )
            .ready) {
      return;
    }
    if (local != null &&
        (!_pageLoaded ||
            !_observation.historyReady ||
            !_observation.workspaceReady)) {
      return;
    }
    _revealReady();
  }

  /// R3/G7: gate re-check for opening/locating/revealing one expectation.
  /// Returns null when no gate is injected (legacy behaviour unchanged). A
  /// session target must be an active mapping of the current identity at the
  /// expected generation; a home/independent view only needs an active,
  /// readable identity. Refusals carry the gate's denial + recovery hints.
  Future<OfficialIdentityDecision?> _gateCheckFor(
    models.OfficialUiExpectation working,
  ) async {
    final OfficialIdentityGate? gate = identityGate;
    if (gate == null) return null;
    final OfficialIdentityListResult list = await gate.sidebar();
    if (!list.allowed) {
      return OfficialIdentityDecision.deny(
        list.denial ?? OfficialIdentityDenial.noActiveIdentity,
        recovery: list.recovery,
      );
    }
    final String? target = working.sessionId;
    if (target == null) return OfficialIdentityDecision.allow();
    final int? expectedGeneration = working.sessionGeneration;
    String? matchedKey;
    int? matchedGeneration;
    for (final entry in list.entries) {
      if (entry.sessionId == target &&
          (expectedGeneration == null ||
              entry.sessionGeneration == expectedGeneration)) {
        matchedKey = entry.logicalKey;
        matchedGeneration = entry.sessionGeneration;
        break;
      }
    }
    if (matchedKey == null) {
      // Not in the identity's eligible list: run the detailed mapping check so
      // the refusal distinguishes cross-account/AI, revoked, retired, stale
      // authorization and stale generation instead of a generic denial.
      final OfficialIdentityDecision detailed = await gate.exportSession(
        sessionId: target,
        sessionGeneration: expectedGeneration ?? 1,
        approved: true,
      );
      if (detailed.refused) return detailed;
      return OfficialIdentityDecision.deny(
        OfficialIdentityDenial.staleGeneration,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
        detail: 'session target not mapped to current identity',
      );
    }
    return OfficialIdentityDecision.allow(
      logicalKey: matchedKey,
      sessionGeneration: matchedGeneration,
    );
  }

  models.OfficialWebGuardResult _guardResultFor(
    String operation,
    OfficialIdentityDecision decision,
  ) => models.OfficialWebGuardResult(
    guardId: operation,
    operation: operation,
    allowed: decision.allowed,
    code: decision.code,
    recovery: <String>[for (final item in decision.recovery) item.wire],
  );

  OfficialWebRetryReason _retryReasonForMismatch(
    models.OfficialUiMismatchReason reason,
  ) => switch (reason) {
    models.OfficialUiMismatchReason.sessionMismatch ||
    models.OfficialUiMismatchReason.sessionGenerationMismatch =>
      OfficialWebRetryReason.targetExpired,
    models.OfficialUiMismatchReason.historyBoundaryMismatch =>
      OfficialWebRetryReason.historyMismatch,
    models.OfficialUiMismatchReason.targetMissing =>
      OfficialWebRetryReason.targetMissing,
    models.OfficialUiMismatchReason.workspaceNotReady ||
    models.OfficialUiMismatchReason.historyNotReady =>
      OfficialWebRetryReason.timeout,
    models.OfficialUiMismatchReason.staleCallback ||
    models.OfficialUiMismatchReason.none => OfficialWebRetryReason.timeout,
  };

  OfficialWebRetryReason _openFailureReason({
    String? via,
    String? step,
    String? reason,
  }) {
    final String text = '${reason ?? ''} ${step ?? ''}'.toLowerCase();
    if (text.contains('expired') ||
        text.contains('generation') ||
        text.contains('stale')) {
      return OfficialWebRetryReason.targetExpired;
    }
    if (text.contains('missing') ||
        text.contains('not_found') ||
        text.contains('notfound') ||
        text.contains('target') ||
        text.contains('session')) {
      return OfficialWebRetryReason.targetMissing;
    }
    if (text.contains('unavailable') ||
        text.contains('bridge') ||
        text.contains('unable')) {
      return OfficialWebRetryReason.bridgeUnavailable;
    }
    return via == 'goBridge'
        ? OfficialWebRetryReason.bridgeUnavailable
        : OfficialWebRetryReason.targetMissing;
  }

  OfficialWebRetryReason _timeoutReason() {
    final models.OfficialUiExpectation exp = _expectation;
    final String? target = exp.sessionId;
    if (target == null) return OfficialWebRetryReason.timeout;
    final String? actual = _observation.actualSessionId ?? _goStateSession;
    if (actual == null) return OfficialWebRetryReason.targetMissing;
    if (actual != target) return OfficialWebRetryReason.targetExpired;
    final int? expectedGeneration = exp.sessionGeneration;
    final int? actualGeneration = _observation.sessionGeneration;
    if (expectedGeneration != null &&
        actualGeneration != null &&
        actualGeneration != expectedGeneration) {
      return OfficialWebRetryReason.targetExpired;
    }
    return OfficialWebRetryReason.timeout;
  }

  void _revealReady() {
    if (_disposed) return;
    _cancelTimers();
    _reenterLocate = false;
    _revealInFlight = false;
    _revealSeq++;
    _lastReadyObservation = _observation;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.ready,
        retryReason: null,
        errorDetail: null,
      ),
    );
  }

  // ---------------------------------------------------------------------
  // Timers
  // ---------------------------------------------------------------------

  void _startLocateTimer(int attempt) {
    _cancelTimer(_locateTimer);
    _locateTimer = _scheduler.schedule(_timings.locateTimeout, () {
      _locateTimer = null;
      if (_disposed ||
          attempt != _attempt ||
          _state.phase != OfficialWebPhase.locating) {
        return;
      }
      _enterRetry(_timeoutReason());
    });
  }

  bool get _awaitingStandaloneDocument =>
      _expectation.isStandaloneHome &&
      _standaloneNavigationStarted &&
      !_documentClearInFlight &&
      !_pendingDocumentClear &&
      !_pageLoaded &&
      (_state.phase == OfficialWebPhase.loading ||
          _state.phase == OfficialWebPhase.locating);

  bool get _waitingForLocalMain =>
      _expectation.isStandaloneHome &&
      _localSelection != null &&
      _openDispatched &&
      _state.phase == OfficialWebPhase.loading;

  bool get _shouldPoll =>
      _state.phase == OfficialWebPhase.locating ||
      _awaitingStandaloneDocument ||
      (_waitingForLocalMain && _pageLoaded);

  void _schedulePoll(int attempt) {
    _cancelTimer(_pollTimer);
    _pollTimer = _scheduler.schedule(_timings.statePollInterval, () {
      _pollTimer = null;
      if (_disposed || attempt != _attempt || !_shouldPoll) {
        return;
      }
      unawaited(_pollOnce(attempt));
    });
  }

  Future<void> _pollOnce(int attempt) async {
    final OfficialWebSurface? surface = _surface;
    if (_disposed || surface == null || attempt != _attempt || !_shouldPoll) {
      return;
    }
    try {
      if (_awaitingStandaloneDocument) {
        await surface.evaluate(
          _scripts.standaloneDocumentProbeScript(
            origin: _origin!.origin,
            requestId: _expectation.requestId,
            pageGeneration: _expectation.pageGeneration,
          ),
        );
      } else if (_expectation.isStandaloneHome) {
        if (_pageLoaded) await surface.evaluate(_standaloneProbe());
      } else {
        if (!_capsSeen) {
          await surface.evaluate(_scripts.probeCapabilitiesScript());
          if (_disposed ||
              attempt != _attempt ||
              _state.phase != OfficialWebPhase.locating) {
            return;
          }
        }
        await surface.evaluate(_scripts.probeStateScript());
      }
    } catch (_) {
      // A failed probe is retried on the next tick; the locate timeout bounds
      // how long the shell can stay masked.
    }
    if (!_disposed && attempt == _attempt && _shouldPoll) {
      _schedulePoll(attempt);
    }
  }

  void _cancelTimers() {
    _cancelTimer(_pageLoadTimer);
    _pageLoadTimer = null;
    _cancelTimer(_locateTimer);
    _locateTimer = null;
    _cancelTimer(_pollTimer);
    _pollTimer = null;
  }

  static void _cancelTimer(OfficialWebTimer? timer) {
    if (timer == null) return;
    try {
      timer.cancel();
    } catch (_) {
      // Ignore a scheduler that already fired/cancelled the timer.
    }
  }

  // ---------------------------------------------------------------------
  // Runtime status
  // ---------------------------------------------------------------------

  void _onRuntimeStatus(OfficialRuntimeStatus status) {
    if (_disposed) return;
    _lastStatus = status;
    if (_closing) {
      // Closing owns the state: teardown continuations must not publish and
      // the close flow publishes the settled state itself.
      return;
    }
    if (_statusSuppress > 0) {
      _setState(_state);
      return;
    }
    final OfficialWebPhase phase = _state.phase;
    final bool running = status.phase == OfficialRuntimePhase.running;
    final models.OfficialUiExpectation exp = _expectation;
    final bool hasSession = exp.accountId.isNotEmpty;
    final bool overlayActive = _state.overlayVisible;
    if (!running) {
      if (!hasSession) {
        _setState(_state);
        return;
      }
      if (phase == OfficialWebPhase.returned) {
        unawaited(_abandonSurfaceAndClose());
        return;
      }
      if (overlayActive) {
        if (phase == OfficialWebPhase.loadFailed &&
            _state.retryReason == OfficialWebRetryReason.engineNotRunning &&
            _surface == null) {
          _setState(_state);
          return;
        }
        unawaited(_failEngineStopped());
        return;
      }
      _setState(_state);
      return;
    }
    if (!hasSession) {
      _setState(_state);
      return;
    }
    if (exp.isStandaloneHome && !_standaloneRuntimeUsable(status)) {
      if (phase == OfficialWebPhase.returned) {
        unawaited(_abandonSurfaceAndClose());
      } else if (overlayActive) {
        unawaited(_failEngineUnavailable(detail: '本机独立界面能力或隔离已失效。'));
      }
      return;
    }
    final bool accountChanged =
        status.account == null || status.account != exp.accountId;
    final String? base = status.baseUrl?.trim();
    final String? token = status.launchToken?.trim();
    // Strictly the live active generation (null = no running instance).
    final int? liveGen = status.activeGeneration;
    final bool dataChanged =
        _viewExpectation != null &&
        (liveGen != _viewGeneration ||
            base != _viewBaseUrl ||
            token != _viewToken);
    if ((accountChanged || dataChanged) &&
        (overlayActive || phase == OfficialWebPhase.returned)) {
      if (phase == OfficialWebPhase.returned) {
        // While returned the old view is stale (new generation / launch data /
        // account): release it and clear storage now, stay returned. The entry
        // either re-enters (reenter() rebuilds and relocates from scratch) or
        // opens the new expectation.
        unawaited(_releaseReturnedViewForChange());
        return;
      }
      if (accountChanged) {
        if (phase == OfficialWebPhase.loadFailed &&
            _state.retryReason == OfficialWebRetryReason.identityMismatch &&
            _surface == null) {
          _setState(_state);
          return;
        }
        unawaited(_failAccountMismatch());
        return;
      }
      unawaited(_rebuildForServiceChange());
      return;
    }
    _setState(_state);
    if (phase == OfficialWebPhase.locating && _observationReported) {
      _onObservationUpdated();
    }
  }

  Future<void> _rebuildForServiceChange() async {
    if (_disposed || _closing) return;
    final models.OfficialUiExpectation exp = _expectation;
    if (exp.accountId.isEmpty) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    // Mask first: the old ready page must not stay visible/interactive while
    // the (possibly gated) teardown runs.
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.opening,
        retryReason: null,
        errorDetail: null,
      ),
    );
    await _discardSurface(expectNewSurface: true);
    if (_disposed || _closing || attempt != _attempt) return;
    await _runOpenAttempt(exp);
  }

  /// Releases a stale page while the shell is `returned`: clears its storage,
  /// disposes the surface and bumps the surface epoch, but keeps the returned
  /// phase and the expectation so [reenter] can rebuild and relocate, or the
  /// entry can open a new expectation.
  Future<void> _releaseReturnedViewForChange() async {
    if (_disposed || _closing) return;
    if (_state.phase != OfficialWebPhase.returned) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    await _discardSurface(expectNewSurface: false);
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  // ---------------------------------------------------------------------
  // Terminal transitions
  // ---------------------------------------------------------------------

  Future<void> _abandonSurfaceAndClose() async {
    if (_disposed || _closing) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    _expectation = _emptyExpectation;
    // Hide first, then release (the returned page is not interactive anyway).
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.closed,
        expectation: _emptyExpectation,
        retryReason: null,
        errorDetail: null,
      ),
    );
    await _discardSurface(expectNewSurface: false);
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  Future<void> _failEngineStopped() async {
    if (_disposed || _closing) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    // Publish the masked failure page before the (possibly gated) release.
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loadFailed,
        retryReason: OfficialWebRetryReason.engineNotRunning,
        errorDetail: _detailForReason(OfficialWebRetryReason.engineNotRunning),
      ),
    );
    await _releaseSurfaceForFailure();
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  Future<void> _failAccountMismatch() async {
    if (_disposed || _closing) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loadFailed,
        retryReason: OfficialWebRetryReason.identityMismatch,
        errorDetail: '当前 Agent 运行账号与界面绑定不一致。',
      ),
    );
    await _releaseSurfaceForFailure();
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  Future<void> _failEngineUnavailable({String? detail}) async {
    if (_disposed || _closing) return;
    final int attempt = ++_attempt;
    _cancelTimers();
    _resetPageTracking();
    _reenterLocate = false;
    _lastReadyObservation = null;
    _launchUri = null;
    _origin = null;
    _awaitingSurface = false;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loadFailed,
        retryReason: OfficialWebRetryReason.engineUnavailable,
        errorDetail:
            detail ??
            _detailForReason(OfficialWebRetryReason.engineUnavailable),
      ),
    );
    await _releaseSurfaceForFailure();
    if (_disposed || _closing || attempt != _attempt) return;
    _setState(_state);
  }

  void _enterRetry(OfficialWebRetryReason reason) {
    if (_disposed) return;
    _attempt++;
    _cancelTimers();
    _reenterLocate = false;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.retry,
        retryReason: reason,
        errorDetail: _detailForReason(reason),
      ),
    );
  }

  void _enterLoadFailedKeepSurface(
    OfficialWebRetryReason reason, {
    String? detail,
  }) {
    if (_disposed) return;
    _attempt++;
    _cancelTimers();
    _reenterLocate = false;
    _pageLoaded = false;
    _awaitingSurface = false;
    _lastReadyObservation = null;
    _setState(
      _state.copyWith(
        phase: OfficialWebPhase.loadFailed,
        retryReason: reason,
        errorDetail: detail ?? _detailForReason(reason),
      ),
    );
  }

  // ---------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------

  Future<void> _discardSurface({required bool expectNewSurface}) {
    final OfficialWebSurface? surface = _surface;
    final StreamSubscription<OfficialWebSurfaceEvent>? sub = _surfaceEventsSub;
    _surface = null;
    _surfaceEventsSub = null;
    _viewExpectation = null;
    _viewGeneration = null;
    _viewBaseUrl = null;
    _viewToken = null;
    _viewPageGeneration = 0;
    _pageLoaded = false;
    if (surface != null) {
      _needsStorageClear = true;
      _surfaceEpoch++;
    }
    // Detach first but never await the cancel: when this is reached from the
    // surface's own onData callback, the cancel future may only complete on a
    // later real event-loop turn (fake-async tests never turn it). The page is
    // already unreachable (the listener checks identity), so releasing it can
    // proceed immediately.
    unawaited(_cancelSubscriptionQuietly(sub));
    if (surface == null) return Future<void>.value();
    return _trackRelease(() async {
      // Order agreed with the platform shell: clear the official origin's
      // storage before releasing the page so the next identity/generation
      // cannot restore the old session. If the release cannot confirm the
      // origin is clean (needsDocumentClear=true or an error), the next
      // surface is treated as dirty until a document clear is proven.
      bool confirmed = true;
      try {
        confirmed = !(await surface.clearStorage());
      } catch (_) {
        confirmed = false;
      }
      if (!confirmed) _assumeDirtyNextSurface = true;
      await _disposeQuietly(surface);
    }());
  }

  /// Tracks page-release work so [close] can wait for every in-flight teardown
  /// before asking the runtime to stop the engine.
  Future<void> _trackRelease(Future<void> release) {
    final Future<void>? existing = _releaseInFlight;
    final Future<void> combined = existing == null
        ? release
        : Future.wait<void>(<Future<void>>[existing, release]).then((_) {});
    _releaseInFlight = combined;
    unawaited(
      combined.whenComplete(() {
        if (identical(_releaseInFlight, combined)) _releaseInFlight = null;
      }),
    );
    return combined;
  }

  /// Asks the surface to clear its official-origin storage.
  ///
  /// Returns `true` when the platform could only clear native caches and still
  /// needs a same-origin document clear (API < 33); `false` when the origin is
  /// clean. A thrown error means clearing failed and the next page must not
  /// load.
  Future<bool> _needsDocumentClear(OfficialWebSurface surface) =>
      surface.clearStorage();

  Future<void> _cancelSubscriptionQuietly(
    StreamSubscription<Object?>? sub,
  ) async {
    try {
      await sub?.cancel();
    } catch (_) {
      // Ignore cancellation failures during teardown.
    }
  }

  /// Releases a page that failed while the engine is still running, unless the
  /// surface is still blank (nothing loaded): keeping a blank surface avoids
  /// rebuilding the platform view on the retry.
  Future<void> _releaseSurfaceForFailure() async {
    final OfficialWebSurface? surface = _surface;
    if (surface != null && _viewExpectation == null && !_pageLoaded) {
      _needsStorageClear = true;
      return;
    }
    await _discardSurface(expectNewSurface: false);
  }

  Future<void> _safeEvaluate(OfficialWebSurface surface, String script) async {
    try {
      await surface.evaluate(script);
    } catch (_) {
      // The platform reports renderer/lifecycle failures as surface events.
    }
  }

  Future<void> _disposeQuietly(OfficialWebSurface surface) async {
    try {
      await surface.dispose();
    } catch (_) {
      // Best effort; the page is being released either way.
    }
  }

  void _resetPageTracking() {
    _standaloneNavigationStarted = false;
    _observation = models.OfficialUiObservation.empty;
    _observationReported = false;
    _capabilities = null;
    _capsSeen = false;
    _openDispatched = false;
    _locateVia = null;
    _hopUsed = false;
    _goAttempt = null;
    _goStateSession = null;
    _pendingDocumentClear = false;
    _documentClearInFlight = false;
    _awaitingCleanNavigation = false;
    _locateGateInFlight = false;
    // Invalidate any in-flight reveal verification for the previous attempt.
    _revealSeq++;
    _revealInFlight = false;
  }

  OfficialWebState _withRuntime(OfficialWebState state) {
    final OfficialRuntimeStatus? status = _lastStatus;
    return state.copyWith(
      engineRunning:
          status != null && status.phase == OfficialRuntimePhase.running,
      // The state exposes the running instance's active generation only.
      generation: status == null
          ? state.generation
          : (status.activeGeneration ?? 0),
      runningTasks: status?.runningTasks ?? state.runningTasks,
      pendingApprovals: status?.pendingApprovals ?? state.pendingApprovals,
      queuedTasks: status?.queuedTasks ?? state.queuedTasks,
    );
  }

  void _setState(OfficialWebState next) {
    if (_disposed) return;
    if (next.phase == OfficialWebPhase.closed) {
      _localSelection = null;
      _selectionCurrent = null;
    }
    _state = _withRuntime(next).copyWith(
      // The expectation is authoritative on the controller: every emitted
      // state carries its latest request id, page generation, runtime
      // generation and (possibly pinned) session target.
      expectation: _expectation,
      surfaceEpoch: _surfaceEpoch,
    );
    notifyListeners();
  }

  models.OfficialUiExpectation _renamed(
    models.OfficialUiExpectation base,
    models.OfficialUiExpectation source,
  ) {
    if (base.aiName == source.aiName) return base;
    return models.OfficialUiExpectation(
      accountId: base.accountId,
      aiId: base.aiId,
      aiName: source.aiName,
      authGeneration: base.authGeneration,
      runtimeGeneration: base.runtimeGeneration,
      sessionId: base.sessionId,
      sessionGeneration: base.sessionGeneration,
      expectedBoundary: base.expectedBoundary,
      requestId: base.requestId,
      pageGeneration: base.pageGeneration,
      expectedPresetId: base.expectedPresetId,
      entryMode: base.entryMode,
    );
  }

  /// Safe, fixed explanation per reason. Never derived from URLs, tokens,
  /// platform descriptions or page content.
  String _detailForReason(OfficialWebRetryReason reason) => switch (reason) {
    OfficialWebRetryReason.targetMissing => '没有找到要打开的会话，目标会话可能已被删除或尚未同步。',
    OfficialWebRetryReason.targetExpired => '要打开的会话已过期或与当前页面的会话不一致。',
    OfficialWebRetryReason.timeout => '官方界面在限定时间内没有完成会话就绪校验。',
    OfficialWebRetryReason.bridgeUnavailable => '官方页面没有提供会话定位能力，无法定位到目标会话。',
    OfficialWebRetryReason.identityMismatch => '当前 Agent 运行账号与界面绑定不一致。',
    OfficialWebRetryReason.identityGateRefused => '当前身份或授权已失效，需要重新进入本机 Agent。',
    OfficialWebRetryReason.historyMismatch => '该会话的历史记录尚未达到预期边界。',
    OfficialWebRetryReason.pageLoadFailed => '官方界面加载失败。',
    OfficialWebRetryReason.engineNotRunning => '本机 Agent 未在运行，无法打开官方界面。',
    OfficialWebRetryReason.engineUnavailable => '本机 Agent 运行时暂不可用，无法打开官方界面。',
    OfficialWebRetryReason.rendererGone => '官方界面的渲染进程已退出，需要重试重建页面。',
  };

  /// Only short alphanumeric error codes (e.g. `net_-2`, `http_404`) are
  /// surfaced; anything else is dropped so no URL/token can leak.
  static String? _safeCode(String raw) {
    final String code = raw.trim();
    if (code.isEmpty || code.length > 40) return null;
    if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(code)) return null;
    return code;
  }
}
