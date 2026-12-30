import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import 'official_runtime_models.dart';
import 'official_task_recovery.dart';
import 'official_web_controller.dart';
import 'official_web_screen.dart';

/// Widget keys of the 「本机 Agent」 settings section and its close dialog.
abstract final class OfficialAgentKeys {
  static const Key section = Key('official-agent-section');
  static const Key sectionSwitch = Key('official-agent-switch');
  static const Key status = Key('official-agent-status');
  static const Key taskSummary = Key('official-agent-task-summary');
  static const Key open = Key('official-agent-open');
  static const Key close = Key('official-agent-close');
  static const Key retryStop = Key('official-agent-retry-stop');
  static const Key retry = Key('official-agent-retry');
  static const Key error = Key('official-agent-error');
  static const Key stopBanner = Key('official-agent-stop-banner');
  static const Key closeDialog = Key('official-agent-close-dialog');
  static const Key closeCancel = Key('official-agent-close-cancel');
  static const Key closeCancelTasks = Key('official-agent-close-cancel-tasks');
  static const Key closeConfirm = Key('official-agent-close-confirm');
  static const Key overlay = Key('official-agent-overlay');

  // R3/G5: explicit resume prompt shown before enabling with unfinished work.
  static const Key resumeDialog = Key('official-agent-resume-dialog');
  static const Key resumeConfirm = Key('official-agent-resume-confirm');
  static const Key resumeDecline = Key('official-agent-resume-decline');
  static const Key resumeCancel = Key('official-agent-resume-cancel');
}

/// R3/G5 resume advisor injected by the shell/runtime.
///
/// [offer] exposes the current resume offer; [present] records the first
/// confirmation when the prompt is actually shown; [accept] performs the second
/// explicit confirmation and stores a single-use permit; [decline] dismisses the
/// offer so the same interrupted generation is never prompted again. A
/// notification tap or an enabled switch alone never calls [accept].
class OfficialResumeAdvisor {
  const OfficialResumeAdvisor({
    required this.offer,
    required this.present,
    required this.accept,
    required this.decline,
  });

  final OfficialResumeOffer? Function() offer;
  final bool Function() present;
  final bool Function() accept;
  final Future<void> Function() decline;
}

enum _ResumeChoice { resume, fresh }

/// Resolves the official runtime port for [model], or null when the model is
/// not the real client runtime (UI-only doubles never pretend to run).
OfficialWebRuntime? officialWebRuntimeFor(ShellViewModel model) =>
    model is ClientRuntime
    ? OfficialRuntimeAdapter(model.officialRuntime)
    : null;

/// Input for [OfficialAgentBindingProvider] (the G3a injection point).
///
/// Until G3a mints the real identity/authorization binding, the default
/// provider fills honest placeholders: the signed-in account, the currently
/// selected own AI, `authGeneration = 0`, the runtime's active generation and
/// an optional caller-supplied session target. G3a can replace the provider
/// without touching the entry or the shell.
class OfficialAgentBindingInput {
  const OfficialAgentBindingInput({
    required this.model,
    required this.accountId,
    required this.runtimeStatus,
    required this.sessionId,
    this.sessionTarget,
  });

  final ShellViewModel model;
  final String accountId;
  final OfficialRuntimeStatus? runtimeStatus;

  /// Legacy G2 single session id; kept for the placeholder binding and for
  /// callers that only have a bare session id.
  final String? sessionId;

  /// G3b: the full B1 `SessionReceipt`-shaped session target minted by the
  /// session coordinator (session id + session generation + expected history
  /// boundary). Null means no mapped target (independent/home view).
  final OfficialUiSessionTarget? sessionTarget;
}

/// Builds the [OfficialUiExpectation] a page open/re-entry should verify.
typedef OfficialAgentBindingProvider = OfficialUiExpectation? Function(
  OfficialAgentBindingInput input,
);

/// G3b synchronous target lookup: the committed active mapping target for the
/// current binding, or null when the mapping is missing/fenced/stale. Used by
/// [OfficialAgentController.currentExpectation] and change detection.
typedef OfficialSessionTargetProvider = OfficialUiSessionTarget? Function(
  OfficialAgentBindingInput input,
);

/// G3b asynchronous target resolver: prepares (or reuses) the verified session
/// target before the page is published/opened (PR1 create/attach/verify,
/// append or rebuild). Returning null keeps the page closed with an honest
/// redacted error.
typedef OfficialSessionTargetResolver =
    Future<OfficialUiSessionTarget?> Function(OfficialAgentBindingInput input);

/// G3a runtime material publisher: delivers the agent binding material for
/// [expectation] to the private runtime before the page is mounted.
///
/// Must resolve `true` only when the runtime accepted the material
/// (`accepted == true`). `false`, or a thrown error, keeps the page unopened
/// and shows a readable, redacted error; persona/transport text never reaches
/// the UI. Implementations should be idempotent for retries of the same
/// expectation (see `OfficialAgentBindingSync.publishForExpectation`).
typedef OfficialAgentBindingPublisher = Future<bool> Function(
  OfficialUiExpectation expectation,
  String? sessionId,
);

/// G3a runtime material revoker: withdraws runtime material when the current
/// expectation no longer matches the published binding (bound identity /
/// persona / authorization generation changed, binding became invalid, logout,
/// account switch). [current] is null when no expectation is resolvable.
///
/// Best effort: called unawaited on model changes; failures are swallowed and
/// never surface in the UI. The local ledger still fences old generations.
typedef OfficialAgentBindingRevoker = Future<void> Function(
  OfficialUiExpectation? current,
);

/// Outcome of the pre-open publish step (with a publisher configured only).
enum _BindingPublishOutcome {
  /// Published and the same account/run/identity is still current: open.
  accepted,

  /// The runtime rejected the material (or the publisher failed): show the
  /// readable "material unavailable" error and do not open.
  rejected,

  /// The page/runtime changed while publishing (close, account switch, logout,
  /// stop, runtime generation change): never open a stale page.
  stale,

  /// The bound identity or session target changed while publishing: do not
  /// open the old page; the user can retry with the new expectation.
  changed,
}

/// Host controller for the 「本机 Agent」 entry, the official web overlay and
/// the G1 official runtime (R3/G2).
///
/// It owns the entry state (switch, running/task status, close confirmation,
/// stop-timeout retry) and the [OfficialWebController] that owns the page and
/// its readiness mask. The shell mounts [buildOverlay] as the top layer of its
/// root stack, keeping the page offstage after "返回鲸言" so the WebView and
/// its draft survive; the settings page renders its 「本机 Agent」 section from
/// this controller.
///
/// Auto-open runs only for the current user-initiated enable intent and only
/// after the runtime proves `phase == running`, the current account and the
/// `activeGeneration` returned by that enable. A repeated running status
/// event after the user returned to 鲸言 never re-opens the page.
class OfficialAgentController extends ChangeNotifier {
  OfficialAgentController({
    required ShellViewModel model,
    required OfficialWebRuntime runtime,
    OfficialWebScheduler? scheduler,
    this.surfaceBuilder,
    this.bindingProvider,
    this.bindingListenable,
    this.bindingPublisher,
    this.bindingRevoker,
    this.sessionId,
    this.sessionTargetProvider,
    this.sessionTargetResolver,
    this.resumeAdvisor,
    OfficialWebController Function(
      OfficialWebRuntime runtime,
      OfficialWebScheduler? scheduler,
    )?
    controllerFactory,
  }) : _model = model,
       _runtime = runtime {
    // R3/G7: host-bound uses the signed-in account; local-only uses the stable
    // synthetic local owner, so the switch and page work without an account.
    _account = model.officialOwnerAccountId;
    final factory = controllerFactory;
    _controller = factory != null
        ? factory(runtime, scheduler)
        : OfficialWebController(runtime: runtime, scheduler: scheduler);
    _controller.addListener(_onPageChanged);
    _model.addListener(_onModelChanged);
    bindingListenable?.addListener(_onModelChanged);
    final seeded = runtime.lastStatus;
    if (seeded != null) _status = seeded;
  }

  final ShellViewModel _model;
  final OfficialWebRuntime _runtime;
  late final OfficialWebController _controller;

  /// Overrides the page surface widget (tests / evidence); null uses the real
  /// Android WebView platform view.
  final OfficialWebSurfaceBuilder? surfaceBuilder;

  /// G3a injection point for the identity/authorization/session expectation.
  /// Null uses the honest placeholder binding (signed-in account, selected
  /// own AI, `authGeneration = 0`, runtime's active generation).
  final OfficialAgentBindingProvider? bindingProvider;

  /// Optional change signal for the G3a binding provider (for example the
  /// local material service refreshing a persona or binding generation
  /// asynchronously). A change is handled exactly like a model change: a new
  /// identity clears the old page before the next entry. Null keeps the G2
  /// placeholder behaviour untouched.
  final Listenable? bindingListenable;

  /// Optional G3a runtime material publisher. When set, a page open (manual
  /// entry or auto-open after enable) first awaits it for the resolved
  /// expectation; only an accepted delivery mounts the page. A rejection or
  /// failure shows a readable, redacted error and never opens the page. Null
  /// keeps the G2 behaviour untouched.
  final OfficialAgentBindingPublisher? bindingPublisher;

  /// Optional G3a runtime material revoker. Called (unawaited, failures
  /// swallowed) when the bound identity changes or becomes invalid while a
  /// page is bound, and when the signed-in owner changes (account switch /
  /// logout). Null keeps the G2 behaviour untouched.
  final OfficialAgentBindingRevoker? bindingRevoker;

  /// Session target for the next open; null = official home/independent view.
  /// "在 Agent 中继续此对话" (G3a/G3b) passes a session id here.
  final String? sessionId;

  /// R3/G5 optional resume advisor. Null keeps the pre-G5 behaviour (enabling
  /// never asks); when set, enabling with an offered resume always asks the
  /// user to resume or start fresh before any enable request is sent.
  final OfficialResumeAdvisor? resumeAdvisor;

  /// G3b synchronous target lookup (the session coordinator's committed
  /// mapping for the current binding). Null keeps the G2 placeholder behaviour
  /// untouched.
  final OfficialSessionTargetProvider? sessionTargetProvider;

  /// G3b asynchronous target preparation: run before the binding is published
  /// and the page opened. A null result keeps the page closed with an honest
  /// error; a stale/revoked mapping never opens.
  final OfficialSessionTargetResolver? sessionTargetResolver;

  StreamSubscription<OfficialRuntimeStatus>? _statusSubscription;
  OfficialRuntimeStatus? _status;
  String? _account;
  bool _initialized = false;
  bool _disposed = false;

  /// User-initiated enable intent, matching the G1 generation it produced.
  String? _pendingEnableAccount;
  int? _pendingEnableGeneration;
  bool _openAfterEnable = false;
  bool _enableInFlight = false;
  bool _closeInFlight = false;
  bool _retryingStop = false;
  // A close or owner change retires a pending session lookup immediately.
  // Its late result must neither open the next run nor clear its busy guard.
  Object? _entryAttempt;
  // The home itself stays unbound. Once an explicit local open has reached
  // preparation, a provisional preset can exist even without a final mapping.
  bool _mayHaveLocalBindings = false;
  OfficialUiExpectation? _localPageSelection;
  String? _actionError;

  /// The expectation the mounted page was opened with (if any).
  OfficialUiExpectation? _pageExpectation;

  // ------------------------------------------------------------------ public state

  /// The page state machine used by the overlay widget (and shell back).
  OfficialWebController get controller => _controller;

  /// Last runtime status observed (from `refresh()` or `statuses`).
  OfficialRuntimeStatus? get runtimeStatus => _status;

  /// True once the first status read has finished (successfully or not).
  bool get initialized => _initialized;

  /// Whether the runtime concerns the account currently signed in.
  bool get _forCurrentAccount =>
      _status != null && _account != null && _status!.account == _account;

  /// The switch value: the persisted/desired switch for the current account.
  /// While an enable is settling it shows on; a close in flight shows off.
  bool get enabled {
    if (_enableInFlight) return true;
    if (_closeInFlight) return false;
    final OfficialRuntimeStatus? status = _status;
    if (status == null || _account == null || status.account != _account) {
      return false;
    }
    return switch (status.phase) {
      OfficialRuntimePhase.off ||
      OfficialRuntimePhase.failed ||
      OfficialRuntimePhase.interrupted => false,
      _ => status.desiredEnabled,
    };
  }

  /// True while an enable/close/stop retry request is in flight.
  bool get busy => _enableInFlight || _closeInFlight || _retryingStop;

  /// The switch can be toggled once a signed-in account is known.
  bool get canToggle => _account != null && !busy;

  /// True when the official runtime is running for the signed-in account.
  bool get running =>
      _forCurrentAccount && _status!.phase == OfficialRuntimePhase.running;

  /// True while the runtime is stopping (including a timed-out stop).
  bool get stopping =>
      _forCurrentAccount && _status!.phase == OfficialRuntimePhase.stopping;

  /// True when the stop was not confirmed within its deadline.
  bool get stopTimedOut => stopping && _status!.stopTimedOut;

  /// True while the page is available for use, including a return to 鲸言.
  /// A closing view is retained only for cleanup and cannot be re-entered.
  bool get overlayPresent {
    final OfficialWebPhase phase = _controller.state.phase;
    return phase != OfficialWebPhase.closed &&
        phase != OfficialWebPhase.closing;
  }

  /// True while the page overlay is on screen (not returned/offstage).
  bool get overlayVisible => overlayPresent && _controller.state.overlayVisible;

  /// True when the page is kept alive offstage after "返回鲸言".
  bool get pageReturned => _controller.state.phase == OfficialWebPhase.returned;

  /// Counts of unfinished work reported by the current runtime status.
  int get runningTasks => _forCurrentAccount ? _status!.runningTasks : 0;
  int get pendingApprovals =>
      _forCurrentAccount ? _status!.pendingApprovals : 0;
  int get queuedTasks => _forCurrentAccount ? _status!.queuedTasks : 0;
  int get unfinishedTasks => runningTasks + pendingApprovals + queuedTasks;

  /// The label of the open/enter action, or null when opening is not offered.
  String? get openLabel {
    if (!running) return null;
    return pageReturned ? '进入官方界面' : '打开官方界面';
  }

  bool get opening => _entryAttempt != null;

  /// Independent of the ordinary home button. Only a local profile with the
  /// complete device-side coordinator can request a prepared session.
  bool get supportsLocalSession {
    final account = _account;
    return account != null &&
        RegExp(r'^local_[0-9a-f]{32}$').hasMatch(account) &&
        _standaloneHomeAllowed(account) &&
        sessionTargetResolver != null &&
        sessionTargetProvider != null &&
        bindingProvider != null &&
        bindingPublisher != null &&
        _controller.identityGate != null;
  }

  /// Human-readable runtime state for the settings section.
  String get statusText {
    if (!_initialized && _status == null) return '正在读取本机 Agent 状态…';
    final OfficialRuntimeStatus? status = _status;
    if (status == null) return '无法读取本机 Agent 状态';
    if (_account == null) return '登录账号后可使用本机 Agent';
    if (status.account != _account) return '当前账号未开启本机 Agent';
    return switch (status.phase) {
      OfficialRuntimePhase.off => '未开启',
      OfficialRuntimePhase.installing => '正在准备运行时…',
      OfficialRuntimePhase.starting => '正在启动…',
      OfficialRuntimePhase.running => 'Agent 运行中',
      OfficialRuntimePhase.stopping => status.stopTimedOut ? '仍在停止' : '正在停止…',
      OfficialRuntimePhase.interrupted => 'Agent 已中断',
      OfficialRuntimePhase.failed => 'Agent 启动失败',
    };
  }

  /// Task counts shown next to 「Agent 运行中」 (running/stopping only).
  String? get taskSummary {
    if (!_forCurrentAccount) return null;
    final OfficialRuntimeStatus status = _status!;
    if (status.phase != OfficialRuntimePhase.running &&
        status.phase != OfficialRuntimePhase.stopping) {
      return null;
    }
    if (runningTasks + pendingApprovals + queuedTasks == 0) {
      return '暂无进行中的任务';
    }
    return '运行中 $runningTasks · 待审批 $pendingApprovals · 排队 $queuedTasks';
  }

  /// A readable error for the entry, if any. G1 text is redacted (no URL,
  /// token or credential-like run ever reaches the UI).
  String? get errorMessage {
    final String? actionError = _actionError;
    if (actionError != null) return actionError;
    if (!_forCurrentAccount) return null;
    final OfficialRuntimeStatus status = _status!;
    if (status.phase == OfficialRuntimePhase.failed) {
      return _statusErrorText(status) ?? '本机 Agent 启动失败';
    }
    if (status.phase == OfficialRuntimePhase.interrupted) {
      return _statusErrorText(status) ?? '本机 Agent 已中断';
    }
    return null;
  }

  String? _statusErrorText(OfficialRuntimeStatus status) {
    final String? message = status.error?.message;
    if (message == null) return null;
    final String safe = sanitizeOfficialErrorText(message);
    return safe.isEmpty ? null : safe;
  }

  /// A saved switch preference can survive a failed cold start. Only a
  /// confirmed absence of a live generation makes an explicit restart safe.
  bool get _inactiveAfterFailure {
    final OfficialRuntimeStatus? status = _status;
    final String? account = _account;
    if (status == null || account == null || status.account != account) {
      return false;
    }
    if (status.phase != OfficialRuntimePhase.failed &&
        status.phase != OfficialRuntimePhase.interrupted) {
      return false;
    }
    return status.activeGeneration == null;
  }

  /// The context-free retry path must never act on a saved enable intent or
  /// bypass a user's decision about resuming an interrupted task.
  bool get canRestart =>
      _inactiveAfterFailure && !_status!.desiredEnabled && resumeOffer == null;

  /// Whether the error row offers a retry action.
  bool get canRetry => !busy && !stopTimedOut && errorMessage != null;

  /// Whether the 「重试停止」 action is offered after a stop timed out.
  bool get canRetryStop => stopTimedOut && !busy;

  /// The expectation the mounted page was opened with (null when none).
  OfficialUiExpectation? get pageExpectation => _pageExpectation;

  /// The expectation a fresh open would use right now (honest placeholders
  /// until G3a supplies a binding provider).
  OfficialUiExpectation? get currentExpectation {
    final String? account = _account;
    if (account == null) return null;
    return _resolveExpectation(account);
  }

  // ------------------------------------------------------------------ lifecycle

  /// Subscribes to runtime statuses and reads the current status once.
  ///
  /// Missing platform channels / temporary failures become a readable error;
  /// nothing pretends the runtime is running.
  Future<void> initialize() async {
    if (_disposed || _initialized) return;
    _statusSubscription ??= _runtime.statuses.listen(
      _onStatus,
      onError: (Object error) {
        _actionError = _readable(error, '无法读取本机 Agent 状态');
        _notify();
      },
    );
    await refresh();
  }

  /// Re-reads the runtime status (and exposes any error readably).
  Future<void> refresh() async {
    if (_disposed) return;
    try {
      final OfficialRuntimeStatus status = await _runtime.refresh();
      _applyStatus(status);
      _actionError = null;
    } catch (error) {
      _actionError = _readable(error, '无法读取本机 Agent 状态');
    }
    _initialized = true;
    _evaluateEnableIntent();
    _notify();
  }

  /// R3/G5: the resume offer currently shown to the user, if any. Only real
  /// original-session references produce an offer; closing/account switch/new
  /// generation retire it.
  OfficialResumeOffer? get resumeOffer => resumeAdvisor?.offer();

  /// R3/G5: user-initiated enable from the settings switch.
  ///
  /// With no resume offer this is the pre-G5 behaviour (direct enable). With an
  /// offer (an interrupted run, or a close that saved progress and left the
  /// original session/slot) the user must explicitly choose 「续办上次任务」 or
  /// 「开始新任务」 in a dialog; cancelling sends no enable request. A
  /// notification tap is never a substitute for this confirmation.
  /// A caller with its own bound session can set [openWhenReady] to false to
  /// start the engine without first opening the default home page.
  Future<void> requestEnable(
    BuildContext context, {
    bool openWhenReady = true,
  }) async {
    if (_disposed || busy) return;
    final OfficialResumeAdvisor? advisor = resumeAdvisor;
    final OfficialResumeOffer? offer = advisor?.offer();
    if (advisor == null || offer == null || _account == null) {
      await setEnabled(true, openWhenReady: openWhenReady);
      return;
    }
    final owner = _account;
    final generation = _status?.generation;
    bool stillCurrent() =>
        !_disposed &&
        !busy &&
        _account == owner &&
        _status?.generation == generation;
    // First confirmation: the prompt is actually presented to the user.
    advisor.present();
    final _ResumeChoice? choice = await showDialog<_ResumeChoice>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: OfficialAgentKeys.resumeDialog,
        title: const Text('续办上次 Agent 任务？'),
        content: Text(
          offer.resumable
              ? '上次运行已中断，仍有未完成的工作。\n\n'
                    '续办只针对原会话；重新开启是新运行代次，授权仍有效时才会从已确认的边界继续，不会自动续跑。\n'
                    '开始新任务：不续办上次工作，直接开启新的运行代次。'
              : '上次运行已中断，但原会话不可用或授权已失效，无法续办。\n\n'
                    '开启后将开始新的运行代次。',
        ),
        actions: <Widget>[
          TextButton(
            key: OfficialAgentKeys.resumeCancel,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          if (offer.resumable)
            OutlinedButton(
              key: OfficialAgentKeys.resumeDecline,
              onPressed: () =>
                  Navigator.of(dialogContext).pop(_ResumeChoice.fresh),
              child: const Text('开始新任务'),
            ),
          FilledButton(
            key: offer.resumable
                ? OfficialAgentKeys.resumeConfirm
                : OfficialAgentKeys.resumeDecline,
            onPressed: () => Navigator.of(
              dialogContext,
            ).pop(offer.resumable ? _ResumeChoice.resume : _ResumeChoice.fresh),
            child: Text(offer.resumable ? '续办上次任务' : '开始新任务'),
          ),
        ],
      ),
    );
    if (choice == null || !stillCurrent()) return;
    if (choice == _ResumeChoice.resume) {
      // Second explicit confirmation. A stale/invalid offer never quietly
      // starts a resume; no enable is sent and the error is shown honestly.
      final bool granted = advisor.accept();
      if (!granted) {
        _actionError = '未能确认续办：原会话或授权已变化；请重新开启或选择开始新任务。';
        _notify();
        return;
      }
    } else {
      // Declining also cancels the native pending occurrence first, so the old
      // slot can never remind or execute after 「开始新任务」.
      await advisor.decline();
    }
    if (stillCurrent()) {
      await setEnabled(true, openWhenReady: openWhenReady);
    }
  }

  /// R3/G5: retry from the settings error row. A timed-out stop still only
  /// retries the stop; a new generation goes through the explicit resume prompt.
  Future<void> requestRetry(BuildContext context) async {
    if (stopTimedOut) {
      await retryStop();
      return;
    }
    if (_disposed || busy) return;
    // Both a failed start and a process interruption may leave desiredEnabled
    // set. A user tap goes through the same confirmation as the switch.
    if (_inactiveAfterFailure) {
      await requestEnable(context);
      return;
    }
    await refresh();
  }

  /// Retries whatever the entry is currently offering to retry:
  /// - a stop that timed out → `retryStop()`;
  /// - a failed / interrupted Agent whose switch is off → really start a new
  ///   generation with `setEnabled(true, account)`;
  /// - anything else (for example an unreadable status) → read-only refresh.
  Future<void> retry() async {
    if (stopTimedOut) {
      await retryStop();
      return;
    }
    if (_disposed || busy) return;
    if (canRestart) {
      await setEnabled(true);
      return;
    }
    await refresh();
  }

  /// Retries a stop whose exit was not confirmed (`retryStop()`).
  Future<void> retryStop() async {
    if (_disposed || busy || _account == null) return;
    _retryingStop = true;
    _actionError = null;
    _notify();
    try {
      await _runtime.retryStop();
      final OfficialRuntimeStatus status = await _runtime.refresh();
      _applyStatus(status);
    } catch (error) {
      _actionError = _readable(error, '重试停止失败');
    }
    _retryingStop = false;
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _model.removeListener(_onModelChanged);
    bindingListenable?.removeListener(_onModelChanged);
    _controller.removeListener(_onPageChanged);
    final StreamSubscription<OfficialRuntimeStatus>? subscription =
        _statusSubscription;
    _statusSubscription = null;
    if (subscription != null) unawaited(subscription.cancel());
    unawaited(_controller.dispose());
    super.dispose();
  }

  // ------------------------------------------------------------------ actions

  /// Toggles the local Agent. Turning on persists the switch and auto-opens the
  /// overlay once the runtime proves the new generation is running; turning
  /// off performs a close with the default "save progress and stop" mode
  /// (the settings switch uses [requestClose] to confirm first).
  Future<void> setEnabled(bool value, {bool openWhenReady = true}) async {
    if (_disposed) return;
    final String? account = _account;
    if (account == null) {
      _actionError = '请先登录账号后再开启本机 Agent。';
      _notify();
      return;
    }
    if (busy) return;
    _actionError = null;
    if (!value) {
      await close();
      return;
    }
    _enableInFlight = true;
    _pendingEnableAccount = account;
    _pendingEnableGeneration = null;
    _openAfterEnable = openWhenReady;
    _notify();
    try {
      final ServiceReceipt receipt = await _runtime.setEnabled(true, account);
      if (_disposed || _account != account) return;
      if (!receipt.enabled) {
        _clearEnableIntent();
        try {
          final OfficialRuntimeStatus status = await _runtime.refresh();
          _applyStatus(status);
        } catch (error) {
          _actionError = _readable(error, '本机 Agent 启动失败');
        }
        // A status carrying its own readable failure drives the error row;
        // only fall back to a generic message when it carries none.
        if (_actionError == null && errorMessage == null) {
          _actionError = '本机 Agent 未能启动，请稍后重试。';
        }
        return;
      }
      // The receipt only proves this enable produced [receipt.generation];
      // auto-open still requires a live running status for that generation.
      _pendingEnableGeneration = receipt.generation;
      try {
        final OfficialRuntimeStatus status = await _runtime.refresh();
        _applyStatus(status);
      } catch (error) {
        _actionError = _readable(error, '无法读取本机 Agent 状态');
      }
      _evaluateEnableIntent();
      if (_pendingEnableAccount != null) {
        // The enable settled without a matching running status (stopping,
        // wrong account or generation, failure): never open; explain honestly.
        final bool wasStopping = stopping;
        _clearEnableIntent();
        if (_actionError == null && errorMessage == null) {
          _actionError = wasStopping
              ? 'Agent 仍在停止，请等待退出后重新开启。'
              : '本机 Agent 尚未进入运行状态，请稍后重试。';
        }
      }
    } catch (error) {
      _clearEnableIntent();
      _actionError = _readable(error, '本机 Agent 启动失败');
    } finally {
      // A receipt can precede the final status read. Keep toggles mutually
      // exclusive until that read settles, including failed starts.
      _enableInFlight = false;
      _notify();
    }
  }

  /// Opens or re-enters the official page. Re-entry keeps the mounted page
  /// (and its draft) for the same identity; a changed identity/session opens
  /// a fresh expectation instead.
  ///
  /// G3b: when a [sessionTargetResolver] is configured, the verified session
  /// target is prepared (reuse/append/rebuild) before the binding is published
  /// and the page opened. A target/target-generation change never re-enters
  /// the old page; the old surface is masked and cleared.
  Future<void> enterOfficialUi({String? localProfileId}) async {
    if (_disposed || _entryAttempt != null || busy) return;
    final String? account = _account;
    if (account == null) {
      _actionError = '请先登录账号后再进入官方界面。';
      _notify();
      return;
    }
    if (!running) {
      _actionError = '本机 Agent 尚未运行，请先开启。';
      _notify();
      return;
    }
    _actionError = null;
    final attempt = _entryAttempt = Object();
    final generation = _status?.activeGeneration;
    _notify();
    try {
      if (localProfileId != null) {
        if (!supportsLocalSession ||
            localProfileId.isEmpty ||
            currentExpectation?.aiId != localProfileId) {
          _actionError = _bindingUnavailableError;
          return;
        }
        _mayHaveLocalBindings = true;
      } else if (_standaloneHomeDeclared) {
        await _openStandaloneHome(account);
        return;
      }
      OfficialUiSessionTarget? target;
      final resolver = sessionTargetResolver;
      if (resolver != null) {
        target = await _resolveSessionTarget(account);
        // The preparer publishes before inspect/create. A revoke racing this
        // await may have already notified us before that publish completed.
        if (localProfileId != null) unawaited(_revokeBinding(null));
        if (_disposed || _entryAttempt != attempt) return;
        if (target == null) {
          _actionError = _sessionPrepareError;
          return;
        }
        if (_account != account ||
            !running ||
            _status?.activeGeneration != generation) {
          _actionError = _bindingChangedError;
          return;
        }
      }
      final OfficialUiExpectation? expectation = _resolveExpectation(
        account,
        sessionTarget: target,
      );
      if (expectation == null) {
        _actionError = '没有可绑定的 AI，请先在「AI」页启用并选择自己的 AI。';
        return;
      }
      if (localProfileId != null) {
        if (expectation.aiId != localProfileId ||
            !_localSelectionCurrent(expectation)) {
          _actionError = _bindingChangedError;
          return;
        }
        final published = await _publishBinding(
          account,
          expectation,
          runtimeGeneration: generation,
        );
        if (_disposed || _entryAttempt != attempt) return;
        if (published != _BindingPublishOutcome.accepted) {
          _applyPublishFailure(published);
          return;
        }
        if (!_localSelectionCurrent(expectation)) {
          _actionError = _bindingChangedError;
          return;
        }
        // The local page still opens the isolated root, but must not accept
        // input until the requested conversation is actually on screen.
        await _openStandaloneHome(
          account,
          runtimeGeneration: generation,
          localSelection: expectation,
        );
        return;
      }
      final OfficialUiExpectation? previous = _pageExpectation;
      final OfficialWebPhase phase = _controller.state.phase;
      final bool samePage = _canReusePage(previous, expectation);
      if (phase == OfficialWebPhase.returned && samePage) {
        // Re-enter the kept page: no reload, draft and scroll position stay.
        await _controller.reenter();
      } else {
        if (bindingPublisher != null) {
          // Publish the runtime material before mounting the page; a rejected,
          // failed or stale delivery must never open the page.
          final _BindingPublishOutcome published = await _publishBinding(
            account,
            expectation,
            runtimeGeneration: generation,
          );
          if (_disposed || _entryAttempt != attempt) return;
          if (published != _BindingPublishOutcome.accepted) {
            _applyPublishFailure(published);
            return;
          }
        }
        _pageExpectation = expectation;
        await _controller.open(expectation);
      }
    } catch (error) {
      if (_entryAttempt == attempt) {
        _actionError = _readable(error, '打开官方界面失败');
      }
    } finally {
      if (_entryAttempt == attempt) {
        _entryAttempt = null;
        _notify();
      }
    }
  }

  /// Confirms and closes the local Agent. With unfinished tasks the dialog
  /// shows the running / pending-approval / queued counts and offers either
  /// "save progress and stop" (default) or "cancel tasks and stop".
  Future<void> requestClose(BuildContext context) async {
    if (_disposed || busy) return;
    if (!running && !stopping) {
      // Nothing is running; cleanup needs no confirmation.
      await close();
      return;
    }
    final int runningCount = runningTasks;
    final int pendingCount = pendingApprovals;
    final int queuedCount = queuedTasks;
    final int total = runningCount + pendingCount + queuedCount;
    final OfficialCloseMode? mode = await showDialog<OfficialCloseMode>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: OfficialAgentKeys.closeDialog,
        title: const Text('关闭本机 Agent？'),
        content: Text(
          total > 0
              ? '当前有 $total 项未完成任务：运行中 $runningCount、待审批 $pendingCount、排队 $queuedCount。\n\n'
                    '保存进度并停止：先保存当前进度，再停止本机 Agent。\n'
                    '取消任务并停止：取消未完成的任务后立即停止本机 Agent。'
              : '关闭后官方界面会被移除，本机 Agent 将停止运行。',
        ),
        actions: <Widget>[
          TextButton(
            key: OfficialAgentKeys.closeCancel,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          if (total > 0)
            OutlinedButton(
              key: OfficialAgentKeys.closeCancelTasks,
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop(OfficialCloseMode.cancelTasks),
              child: const Text('取消任务并停止'),
            ),
          FilledButton(
            key: OfficialAgentKeys.closeConfirm,
            onPressed: () =>
                Navigator.of(dialogContext).pop(OfficialCloseMode.saveProgress),
            child: Text(total > 0 ? '保存进度并停止' : '关闭 Agent'),
          ),
        ],
      ),
    );
    if (mode == null || _disposed) return;
    await close(mode: mode);
  }

  /// Closes the local Agent: hides and releases the page (the controller
  /// disposes the surface), requests the stop with [mode] and waits for the
  /// runtime status. A stop that times out stays visibly "仍在停止" with
  /// [retryStop] available; it is never reported as stopped.
  Future<void> close({
    OfficialCloseMode mode = OfficialCloseMode.saveProgress,
  }) async {
    if (_disposed || busy) return;
    _closeInFlight = true;
    _entryAttempt = null;
    _localPageSelection = null;
    _actionError = null;
    _clearEnableIntent();
    _pageExpectation = null;
    _notify();
    // The controller hides the page, disposes the surface and awaits the
    // runtime stop (`setEnabled(false, account, closeMode: mode)`). A stopped
    // engine resolves the receipt; a stop that times out leaves the runtime
    // `stopping` with `stopTimedOut`, which the entry shows honestly.
    OfficialRuntimeStatus? status;
    try {
      await _controller.close(mode: mode);
      status = await _runtime.refresh();
    } catch (error) {
      _actionError = _readable(error, '关闭本机 Agent 失败');
    }
    if (status != null) _applyStatus(status);
    _closeInFlight = false;
    _notify();
  }

  /// Builds the overlay layer for the shell's root stack, or null when no
  /// page should be mounted. After "返回鲸言" the screen stays mounted offstage
  /// so the WebView and draft survive re-entry. Closing also hides it offstage
  /// until the native storage clear finishes, then closed removes it.
  Widget? buildOverlay(BuildContext context) {
    if (_controller.state.phase == OfficialWebPhase.closed) return null;
    final bool visible = overlayVisible;
    return Offstage(
      key: OfficialAgentKeys.overlay,
      offstage: !visible,
      child: TickerMode(
        enabled: visible,
        child: OfficialWebScreen(
          key: const ValueKey<String>('official-web-overlay'),
          controller: _controller,
          surfaceBuilder: surfaceBuilder,
          onCloseAgent: () => unawaited(requestClose(context)),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ internals

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _applyStatus(OfficialRuntimeStatus status) {
    _status = status;
    if (_pageExpectation?.isStandaloneHome == true &&
        (!status.standaloneHomeSupported ||
            !status.standaloneHomeDataIsolated)) {
      _pageExpectation = null;
      _controller.clearSurfaceForIdentityChange();
    }
  }

  void _onStatus(OfficialRuntimeStatus status) {
    if (_disposed) return;
    _applyStatus(status);
    _evaluateEnableIntent();
    _notify();
  }

  void _onPageChanged() {
    if (_disposed) return;
    final OfficialWebPhase phase = _controller.state.phase;
    if (phase == OfficialWebPhase.closed) _localPageSelection = null;
    if (phase == OfficialWebPhase.closed &&
        _pageExpectation != null &&
        _closeInFlight == false) {
      // The page closed itself (for example the runtime stopped or the
      // identity changed): forget the old expectation so the next entry
      // opens a fresh page instead of "re-entering" nothing.
      _pageExpectation = null;
    }
    _notify();
  }

  void _onModelChanged() {
    if (_disposed) return;
    // R3/G7: the effective owner (signed-in account, or synthetic local owner
    // in local-only mode) is what invalidates the page and revokes material.
    final String? next = _model.officialOwnerAccountId;
    if (next != _account) {
      _account = next;
      _entryAttempt = null;
      _localPageSelection = null;
      _mayHaveLocalBindings = false;
      _clearEnableIntent();
      _actionError = null;
      if (_pageExpectation != null || overlayPresent) {
        // Account switched: drop the old page and its storage so no old
        // session can reappear under the new account.
        _pageExpectation = null;
        _controller.clearSurfaceForIdentityChange();
      }
      // The owner changed (account switch / logout): withdraw any runtime
      // material this controller published for the previous owner. Best
      // effort, unawaited; transport text never surfaces.
      unawaited(_revokeBinding(null));
      unawaited(_refreshQuietly());
      _notify();
      return;
    }
    final String? account = _account;
    if (account == null) {
      _notify();
      return;
    }
    final standalonePage = _pageExpectation?.isStandaloneHome == true;
    if (standalonePage) {
      // Keep plain home independent of the AI ledger. After a local open,
      // withdraw only obsolete records and fence the displayed session even
      // during navigation or while the page is kept offstage.
      if (_mayHaveLocalBindings) unawaited(_revokeBinding(null));
      final selection = _localPageSelection;
      if (_model.officialLocalOnly &&
          (selection == null || _localSelectionCurrent(selection))) {
        _notify();
        return;
      }
      _localPageSelection = null;
      _pageExpectation = null;
      _controller.clearSurfaceForIdentityChange();
      _notify();
      return;
    }
    final OfficialUiExpectation? nextExpectation = _resolveExpectation(account);
    final OfficialUiExpectation? previous = _pageExpectation;
    final bool identityChanged =
        previous != null &&
        (nextExpectation == null
            // A real provider returning null means the binding is no longer
            // authorized/usable; the G2 placeholder keeps its historical
            // behaviour (no provider -> an empty own-AI list does not clear).
            ? bindingProvider != null
            : !previous.sameIdentity(nextExpectation));
    // G3b: a mapping fence or a new session generation/id invalidates the old
    // page even when the identity is unchanged. A boundary-only advance with
    // the same session id/generation is handled at the next open/re-entry.
    final bool targetChanged =
        previous != null && _targetFenceNeeded(previous, nextExpectation);
    if (identityChanged) {
      // The bound AI, persona version, binding digest or authorization
      // generation changed while a page was open/kept (or the binding is no
      // longer valid, e.g. revoked): clear the old view so the next entry
      // opens the current binding, with no stale page.
      _pageExpectation = null;
      _controller.clearSurfaceForIdentityChange();
    } else if (targetChanged) {
      // The session mapping was revoked/fenced or replaced by a new
      // generation: the old page must not stay visible or re-enterable.
      _pageExpectation = null;
      _controller.clearSurfaceForIdentityChange();
    }
    // G3a/M2: reconcile runtime material on every model/binding change, not
    // only when the page identity changed. revokeIfChanged is diff-based: it
    // withdraws every published AI that is no longer a current active local
    // binding (for example A's grant revoked while the expectation still names
    // B), retries pending failures, and is a no-op when nothing is obsolete.
    unawaited(_revokeBinding(nextExpectation));
    _notify();
  }

  Future<void> _refreshQuietly() async {
    try {
      final OfficialRuntimeStatus status = await _runtime.refresh();
      if (_disposed) return;
      _applyStatus(status);
      _evaluateEnableIntent();
      _notify();
    } catch (_) {
      // Keep the last known state; the error path in refresh()/retry() shows
      // a readable message when the user asks again.
    }
  }

  void _clearEnableIntent() {
    _pendingEnableAccount = null;
    _pendingEnableGeneration = null;
    _openAfterEnable = false;
  }

  /// Opens the page only when this exact enable intent is proven running.
  void _evaluateEnableIntent() {
    final String? account = _pendingEnableAccount;
    final int? generation = _pendingEnableGeneration;
    if (account == null) return;
    final OfficialRuntimeStatus? status = _status;
    if (status == null) return;
    if (status.account != account) {
      _clearEnableIntent();
      return;
    }
    if (status.phase == OfficialRuntimePhase.stopping ||
        status.phase == OfficialRuntimePhase.off ||
        status.phase == OfficialRuntimePhase.failed ||
        status.phase == OfficialRuntimePhase.interrupted) {
      // A stopping runtime is never auto-opened, and a dead attempt cannot
      // later claim the enable intent.
      _clearEnableIntent();
      return;
    }
    if (generation == null) {
      // The enable receipt has not arrived yet: never open before we can
      // compare the intent's generation with the live activeGeneration.
      return;
    }
    if (status.activeGeneration != generation) {
      if (status.activeGeneration != null) _clearEnableIntent();
      return;
    }
    if (status.phase != OfficialRuntimePhase.running ||
        !status.desiredEnabled) {
      return;
    }
    final open = _openAfterEnable;
    _clearEnableIntent();
    if (open) unawaited(_openForIntent(account, generation));
  }

  Future<void> _openForIntent(String account, int generation) async {
    if (_disposed || _entryAttempt != null) return;
    final attempt = _entryAttempt = Object();
    _actionError = null;
    try {
      if (_standaloneHomeDeclared) {
        await _openStandaloneHome(account, runtimeGeneration: generation);
        return;
      }
      OfficialUiSessionTarget? target;
      final resolver = sessionTargetResolver;
      if (resolver != null) {
        target = await _resolveSessionTarget(account);
        if (_disposed || _entryAttempt != attempt) return;
        if (target == null) {
          _actionError = _sessionPrepareError;
          return;
        }
        if (_account != account ||
            !running ||
            _status?.activeGeneration != generation) {
          _actionError = _bindingChangedError;
          return;
        }
      }
      final OfficialUiExpectation? expectation = _resolveExpectation(
        account,
        runtimeGeneration: generation,
        sessionTarget: target,
      );
      if (expectation == null) {
        _actionError = '没有可绑定的 AI，请先在「AI」页启用并选择自己的 AI。';
        return;
      }
      if (bindingPublisher == null) _pageExpectation = expectation;
      if (bindingPublisher != null) {
        // Publish the runtime material before mounting the auto-opened page.
        final _BindingPublishOutcome published = await _publishBinding(
          account,
          expectation,
          runtimeGeneration: generation,
        );
        if (_disposed || _entryAttempt != attempt) return;
        if (published != _BindingPublishOutcome.accepted) {
          _applyPublishFailure(published);
          return;
        }
        _pageExpectation = expectation;
      }
      await _controller.open(expectation);
    } catch (error) {
      if (_entryAttempt == attempt) {
        _actionError = _readable(error, '打开官方界面失败');
      }
    } finally {
      if (_entryAttempt == attempt) {
        _entryAttempt = null;
        _notify();
      }
    }
  }

  static const String _bindingUnavailableError = '本机资料暂不可用，请稍后重试。';
  static const String _bindingChangedError = '本机资料已变化，请重试。';

  /// Runs [bindingPublisher] for [expectation] and re-validates that the same
  /// account, run generation, bound identity and session target are still
  /// current after the await. Never throws; a rejected/errored publish or a
  /// stale result must never open a page (late results are dropped).
  Future<_BindingPublishOutcome> _publishBinding(
    String account,
    OfficialUiExpectation expectation, {
    int? runtimeGeneration,
  }) async {
    final OfficialAgentBindingPublisher? publisher = bindingPublisher;
    if (publisher == null) return _BindingPublishOutcome.accepted;
    bool accepted;
    try {
      accepted = await publisher(expectation, sessionId);
    } catch (_) {
      // Persona/transport text never reaches the UI.
      accepted = false;
    }
    if (_disposed) {
      // No page will open; still reconcile the just-accepted material with the
      // (now absent) expectation so nothing stays published under a dead entry.
      await _revokeBinding(null);
      return _BindingPublishOutcome.stale;
    }
    if (!accepted) return _BindingPublishOutcome.rejected;
    // The material was accepted by the runtime, but the page/identity may have
    // changed while publishing. Re-resolve the current expectation so the
    // diff-based revoker can withdraw exactly what became obsolete and keep
    // whatever is still the valid current binding.
    OfficialUiExpectation? current;
    if (_account == account) {
      try {
        current = _resolveExpectation(
          account,
          runtimeGeneration: runtimeGeneration,
        );
      } catch (_) {
        current = null;
      }
    }
    final bool stale =
        _account != account ||
        _closeInFlight ||
        !running ||
        (runtimeGeneration != null &&
            _status?.activeGeneration != runtimeGeneration);
    if (stale) {
      // Close, stop, account switch or runtime generation change: never open a
      // page for the stale expectation; reconcile the accepted material.
      await _revokeBinding(current);
      return _BindingPublishOutcome.stale;
    }
    final bool currentMatches =
        current != null &&
        current.runtimeGeneration == expectation.runtimeGeneration &&
        current.sameIdentity(expectation) &&
        current.sameTarget(expectation);
    if (currentMatches) return _BindingPublishOutcome.accepted;
    // Accepted but the expected binding/session changed while publishing:
    // withdraw the just-published obsolete material (the diff keeps a still
    // valid current AI untouched) and never open the old page.
    await _revokeBinding(current);
    return _BindingPublishOutcome.changed;
  }

  void _applyPublishFailure(_BindingPublishOutcome outcome) {
    if (outcome == _BindingPublishOutcome.rejected) {
      _actionError = _bindingUnavailableError;
    } else if (outcome == _BindingPublishOutcome.changed) {
      _actionError = _bindingChangedError;
    }
    // stale/accepted: a close, account switch or stop already owns the UI
    // state; never overwrite it and never open a late page.
  }

  /// Best-effort runtime material withdrawal; exceptions and transport text
  /// are swallowed and never surface in the UI.
  Future<void> _revokeBinding(OfficialUiExpectation? nextExpectation) async {
    final OfficialAgentBindingRevoker? revoker = bindingRevoker;
    if (revoker == null) return;
    try {
      await revoker(nextExpectation);
    } catch (_) {
      // Revocation is idempotent and retried on the next change; the local
      // ledger still fences the old generation.
    }
  }

  OfficialUiExpectation? _resolveExpectation(
    String account, {
    int? runtimeGeneration,
    OfficialUiSessionTarget? sessionTarget,
  }) {
    final OfficialRuntimeStatus? status = _status;
    final int? generation =
        runtimeGeneration ??
        (status != null && status.account == account
            ? status.activeGeneration
            : null);
    OfficialUiSessionTarget? target = sessionTarget;
    if (target == null) {
      final OfficialSessionTargetProvider? lookup = sessionTargetProvider;
      if (lookup != null) {
        try {
          target = lookup(
            OfficialAgentBindingInput(
              model: _model,
              accountId: account,
              runtimeStatus: status,
              sessionId: sessionId,
            ),
          );
        } catch (_) {
          target = null;
        }
      }
    }
    final OfficialAgentBindingInput input = OfficialAgentBindingInput(
      model: _model,
      accountId: account,
      runtimeStatus: status,
      sessionId: sessionId,
      sessionTarget: target,
    );
    final OfficialAgentBindingProvider? provider = bindingProvider;
    if (provider != null) {
      return provider(input);
    }
    final OfficialOwnAiChoice? ai = selectOfficialOwnAi(_model);
    if (ai == null) return null;
    return OfficialUiExpectation(
      accountId: account,
      aiId: ai.aiId,
      aiName: ai.aiName,
      authGeneration: 0,
      runtimeGeneration: generation,
      sessionId: target?.sessionId ?? sessionId,
      sessionGeneration: target?.sessionGeneration,
      expectedBoundary: target?.expectedBoundary ?? 0,
    );
  }

  bool get _standaloneHomeDeclared {
    final status = _status;
    return _model.officialLocalOnly &&
        status != null &&
        status.standaloneHomeSupported;
  }

  bool _localSelectionCurrent(OfficialUiExpectation target) {
    if (_disposed ||
        !supportsLocalSession ||
        target.accountId != _account ||
        target.runtimeGeneration != _status?.activeGeneration ||
        target.authGeneration < 1 ||
        target.sessionId?.isNotEmpty != true ||
        (target.sessionGeneration ?? 0) < 1) {
      return false;
    }
    final current = currentExpectation;
    return current != null &&
        current.sameIdentity(target) &&
        current.sameTarget(target) &&
        current.runtimeGeneration == target.runtimeGeneration;
  }

  bool _standaloneHomeAllowed(String account, {int? runtimeGeneration}) {
    final status = _status;
    if (status == null || !_model.officialLocalOnly) return false;
    if (account != _model.officialOwnerAccountId ||
        account != _account ||
        status.account != account) {
      return false;
    }
    final int? active = status.activeGeneration;
    if (active == null || status.generation != active) return false;
    if (runtimeGeneration != null && runtimeGeneration != active) return false;
    if (!status.standaloneHomeSupported ||
        !status.standaloneHomeDataIsolated ||
        status.phase != OfficialRuntimePhase.running) {
      return false;
    }
    final String? baseUrl = status.baseUrl?.trim();
    final String? token = status.launchToken?.trim();
    if (baseUrl == null || token == null || baseUrl.isEmpty || token.isEmpty) {
      return false;
    }
    try {
      OfficialUiUrl.launchUri(baseUrl, token);
    } catch (_) {
      return false;
    }
    return true;
  }

  Future<void> _openStandaloneHome(
    String account, {
    int? runtimeGeneration,
    OfficialUiExpectation? localSelection,
  }) async {
    if (!_standaloneHomeAllowed(
      account,
      runtimeGeneration: runtimeGeneration,
    )) {
      _actionError = '本机官方界面暂不可用，请稍后重试。';
      if (overlayPresent || _pageExpectation != null) {
        _pageExpectation = null;
        _controller.clearSurfaceForIdentityChange();
      }
      return;
    }
    final OfficialRuntimeStatus status = _status!;
    final OfficialUiExpectation expectation = OfficialUiExpectation(
      accountId: account,
      aiId: '',
      aiName: '本机 DSH',
      authGeneration: 0,
      runtimeGeneration: status.activeGeneration,
      sessionId: null,
      sessionGeneration: null,
      expectedBoundary: 0,
      entryMode: OfficialWebEntryMode.standaloneHome,
    );
    // Keep the revocation fence on an existing view even if the next open
    // uses the plain home button and resumes that same document.
    if (localSelection != null) _localPageSelection = localSelection;
    _pageExpectation = expectation;
    await _controller.open(
      expectation,
      localSelection: localSelection,
      selectionCurrent: localSelection == null
          ? null
          : () => _localSelectionCurrent(localSelection),
    );
  }

  static const String _sessionPrepareError = '本机会话暂不可用，请稍后重试。';

  Future<OfficialUiSessionTarget?> _resolveSessionTarget(String account) async {
    final OfficialSessionTargetResolver? resolver = sessionTargetResolver;
    if (resolver == null) return null;
    try {
      return await resolver(
        OfficialAgentBindingInput(
          model: _model,
          accountId: account,
          runtimeStatus: _status,
          sessionId: sessionId,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// Whether the kept page can be re-entered for [next] without reloading.
  ///
  /// Only the same identity + same target session id + same session
  /// generation qualifies, and the new expected boundary must already be
  /// proven by the page (the entry's last open expectation or the boundary
  /// the controller pinned from the last ready observation). A new boundary
  /// beyond what was proven, a new session or a new generation opens a fresh
  /// page and clears the old one.
  bool _canReusePage(
    OfficialUiExpectation? previous,
    OfficialUiExpectation next,
  ) {
    if (previous == null) return false;
    if (!previous.sameIdentity(next)) return false;
    if (previous.sessionId != next.sessionId) return false;
    if (previous.sessionGeneration != next.sessionGeneration) return false;
    var proven = previous.expectedBoundary;
    final OfficialUiExpectation current = _controller.state.expectation;
    if (current.accountId.isNotEmpty &&
        current.sessionId == next.sessionId &&
        current.sessionGeneration == next.sessionGeneration &&
        current.expectedBoundary > proven) {
      proven = current.expectedBoundary;
    }
    return next.expectedBoundary <= proven;
  }

  /// True when the previous page's mapped target was fenced or replaced by a
  /// different session/generation (identity unchanged). A boundary-only
  /// advance with the same session/generation is not a fence.
  bool _targetFenceNeeded(
    OfficialUiExpectation previous,
    OfficialUiExpectation? next,
  ) {
    if (sessionTargetProvider == null && sessionTargetResolver == null) {
      return false;
    }
    final bool previousHadTarget =
        previous.sessionId != null || previous.sessionGeneration != null;
    if (!previousHadTarget) return false;
    if (next == null) return true;
    return next.sessionId != previous.sessionId ||
        next.sessionGeneration != previous.sessionGeneration;
  }
}

String _readable(Object error, String fallback) {
  if (error is OfficialRuntimeException) {
    final String message = sanitizeOfficialErrorText(error.message);
    if (message.isNotEmpty) return message;
  }
  return fallback;
}

/// Redacts anything that could carry a URL, a token or a credential out of a
/// G1 error text before it is shown.
///
/// Removed: `http(s)://…` URLs, `token=`/`authorization=`/`bearer …` values,
/// long hexadecimal runs and long Base64-like runs. A text that is left
/// without a usable sentence returns `''`, and the caller falls back to fixed
/// copy.
String sanitizeOfficialErrorText(String raw) {
  String text = raw.replaceAll(
    RegExp(r'https?://\S+', caseSensitive: false),
    '',
  );
  text = text.replaceAll(
    RegExp(
      r'\b(?:token|authorization|launch[_-]?grant|secret)\s*[=:]\s*\S+',
      caseSensitive: false,
    ),
    '',
  );
  text = text.replaceAll(RegExp(r'\bbearer\s+\S+', caseSensitive: false), '');
  // Long hex or Base64-like runs are treated as credentials.
  text = text.replaceAll(RegExp(r'\b[0-9a-fA-F]{16,}\b'), '');
  text = text.replaceAll(RegExp(r'\b[A-Za-z0-9+/_-]{24,}={0,2}\b'), '');
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  text = text
      .replaceAll(RegExp(r'[（(]\s*[）)]'), '')
      .replaceAll(RegExp(r'[\s·,，;；:：]+$'), '')
      .trim();
  if (text.length < 2) return '';
  return text;
}

/// The own AI selected for an official binding, with the raw pieces the
/// placeholder and the G3a local provider both need.
class OfficialOwnAiChoice {
  const OfficialOwnAiChoice({
    required this.aiAccountId,
    required this.aiId,
    required this.aiName,
    this.profileId,
    this.conversationId,
  });

  final String aiAccountId;

  /// `profileId ?? accountId` (the G2 placeholder's `aiId`).
  final String aiId;
  final String aiName;

  /// Host direct-consent profile id when the runtime has one; null when the
  /// direct state has not been loaded.
  final String? profileId;

  /// Canonical direct conversation id when known.
  final String? conversationId;
}

/// Selects the own AI for the official Agent, preserving the G2 placeholder
/// priority exactly:
/// 1. the own AI whose direct chat is currently selected (sticky or mapped);
/// 2. an enabled own AI with a direct chat (ready + enabled first, then any);
/// 3. the first enabled own AI.
///
/// Shared by the G2 placeholder and the G3a local provider so both bind the
/// same AI for the same model state.
OfficialOwnAiChoice? selectOfficialOwnAi(ShellViewModel model) {
  final List<ShellOwnedAi> ais = model.ownAiAccounts;
  if (ais.isEmpty) return null;

  OfficialOwnAiChoice choiceFor(ShellOwnedAi ai) {
    final ShellOwnAiDirectState direct = model.ownAiDirectState(ai.accountId);
    final String? profileId = direct.profileId;
    final String id = profileId != null && profileId.isNotEmpty
        ? profileId
        : ai.accountId;
    final String name = ai.displayName.trim().isEmpty
        ? ai.accountId
        : ai.displayName.trim();
    return OfficialOwnAiChoice(
      aiAccountId: ai.accountId,
      aiId: id,
      aiName: name,
      profileId: profileId != null && profileId.isNotEmpty ? profileId : null,
      conversationId: direct.conversationId,
    );
  }

  bool hasConversation(ShellOwnedAi ai) {
    final String? id = model.ownAiDirectState(ai.accountId).conversationId;
    return id != null && id.isNotEmpty;
  }

  // 1) The own AI whose direct chat is currently selected.
  final String? selected = model.selectedConversationId;
  if (selected != null && selected.isNotEmpty) {
    final String? sticky = model.stickyAiForConversation(selected);
    if (sticky != null) {
      for (final ShellOwnedAi ai in ais) {
        if (!ai.disabled && ai.accountId == sticky) return choiceFor(ai);
      }
    }
    for (final ShellOwnedAi ai in ais) {
      if (!ai.disabled &&
          model.ownAiDirectState(ai.accountId).conversationId == selected) {
        return choiceFor(ai);
      }
    }
  }

  // 2) An enabled own AI with a direct chat (a ready, enabled direct state
  //    first, then any direct chat).
  for (final ShellOwnedAi ai in ais) {
    if (ai.disabled) continue;
    final ShellOwnAiDirectState direct = model.ownAiDirectState(ai.accountId);
    if (hasConversation(ai) &&
        direct.phase == ShellOwnAiDirectPhase.ready &&
        direct.enabled == true) {
      return choiceFor(ai);
    }
  }
  for (final ShellOwnedAi ai in ais) {
    if (!ai.disabled && hasConversation(ai)) return choiceFor(ai);
  }

  // 3) The first enabled own AI.
  for (final ShellOwnedAi ai in ais) {
    if (!ai.disabled) return choiceFor(ai);
  }
  return null;
}
