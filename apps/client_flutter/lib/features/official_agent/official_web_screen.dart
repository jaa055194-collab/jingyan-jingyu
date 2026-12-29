import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'official_web_android_view.dart';
import 'official_web_controller.dart';

/// Widget keys of the official web shell (R3/G2). Kept in one place so the
/// widget tests, the capture test and the real WebView integration test all
/// address the same nodes.
abstract final class OfficialWebKeys {
  static const Key screen = Key('official-web-screen');
  static const Key surface = Key('official-web-surface');
  static const Key returnToJingyan = Key('official-web-return');
  static const Key aiName = Key('official-web-ai-name');
  static const Key agentStatus = Key('official-web-agent-status');
  static const Key mask = Key('official-web-mask');
  static const Key maskStage = Key('official-web-mask-stage');
  static const Key retryPage = Key('official-web-retry-page');
  static const Key retryButton = Key('official-web-retry');
  static const Key retryReturn = Key('official-web-retry-return');
  static const Key failedPage = Key('official-web-failed-page');
  static const Key failedTitle = Key('official-web-failed-title');
  static const Key failedDetail = Key('official-web-failed-detail');
  static const Key failedRetry = Key('official-web-failed-retry');
  static const Key failedReturn = Key('official-web-failed-return');
  static const Key failedClose = Key('official-web-failed-close');
}

/// Builds the page surface for [OfficialWebScreen].
///
/// Production uses [OfficialWebAndroidView]; widget tests and evidence
/// captures inject a fake surface and report it through [onSurfaceCreated]
/// (the screen forwards that to `controller.attachSurface`).
typedef OfficialWebSurfaceBuilder = Widget Function(
  BuildContext context,
  ValueChanged<OfficialWebSurface> onSurfaceCreated,
);

/// Full-screen shell around the official DSH web page (R3/G2).
///
/// The shell only renders what the controller proves: the page surface fills
/// the area below an always-visible top bar, a scrim mask covers every state
/// that is not proven ready, and the retry / load-failed pages offer a way
/// back, a retry and (when the entry provides it) closing the local Agent.
/// Returning to 鲸言 is never handled here as a dispose: the shell host keeps
/// this widget alive offstage so the WebView and its drafts survive.
class OfficialWebScreen extends StatefulWidget {
  const OfficialWebScreen({
    super.key,
    required this.controller,
    this.surfaceBuilder,
    this.onCloseAgent,
  });

  /// The state machine that owns the page, the mask and the readiness proof.
  final OfficialWebController controller;

  /// Overrides the surface widget (tests / evidence); defaults to the real
  /// Android WebView platform view.
  final OfficialWebSurfaceBuilder? surfaceBuilder;

  /// Closes the local official Agent from the load-failed page. The entry
  /// decides whether a confirmation is needed first; null hides the button.
  final VoidCallback? onCloseAgent;

  @override
  State<OfficialWebScreen> createState() => _OfficialWebScreenState();
}

class _OfficialWebScreenState extends State<OfficialWebScreen> {
  // A pending release can advance the controller's epoch before its old
  // WebView finishes clearing. Closing must keep that view's existing key.
  int? _mountedSurfaceEpoch;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, Widget? _) {
        final OfficialWebState state = widget.controller.state;
        if (state.phase == OfficialWebPhase.closed) {
          _mountedSurfaceEpoch = null;
          return const SizedBox.shrink();
        }
        if (state.phase != OfficialWebPhase.closing) {
          _mountedSurfaceEpoch = state.surfaceEpoch;
        }
        final epoch = _mountedSurfaceEpoch;
        if (epoch == null) return const SizedBox.shrink();
        final JyPalette palette = JyPalette.of(context);
        return Material(
          key: OfficialWebKeys.screen,
          color: palette.canvas,
          child: Scaffold(
            backgroundColor: palette.canvas,
            // The WebView / composer must shrink above the soft keyboard, not
            // be covered by it or overflow the column.
            resizeToAvoidBottomInset: true,
            body: Column(
              children: <Widget>[
                _OfficialWebTopBar(controller: widget.controller, state: state),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      ExcludeFocus(
                        excluding: !state.inputAllowed,
                        child: ExcludeSemantics(
                          excluding: !state.inputAllowed,
                          child: AbsorbPointer(
                            absorbing: !state.inputAllowed,
                            child: _surface(context, epoch),
                          ),
                        ),
                      ),
                      // An entering animation must not expose the previous
                      // conversation for even its first frame.
                      if (state.masked) ColoredBox(color: palette.canvas),
                      Positioned.fill(
                        child: AnimatedSwitcher(
                          duration: JyMotion.of(context, JyDurations.standard),
                          switchInCurve: JyCurves.enter,
                          switchOutCurve: JyCurves.exit,
                          child: state.masked
                              ? _OfficialWebMask(
                                  key: OfficialWebKeys.mask,
                                  phase: state.phase,
                                  aiName: state.expectation.displayAiName,
                                )
                              : const SizedBox.shrink(
                                  key: ValueKey<String>(
                                    'official-web-mask-hidden',
                                  ),
                                ),
                        ),
                      ),
                      if (state.phase == OfficialWebPhase.retry)
                        Positioned.fill(
                          child: _OfficialWebNoticePage(
                            key: OfficialWebKeys.retryPage,
                            icon: Icons.location_off_outlined,
                            title: '会话暂时无法定位',
                            detail: _reasonDetail(
                              state.retryReason,
                              state.errorDetail,
                            ),
                            hint: '可以重试定位；也可以先返回鲸言，Agent 与任务会继续运行。',
                            actions: <Widget>[
                              OutlinedButton(
                                key: OfficialWebKeys.retryReturn,
                                onPressed: _returnToJingyan,
                                child: const Text('返回鲸言'),
                              ),
                              FilledButton(
                                key: OfficialWebKeys.retryButton,
                                onPressed: _retry,
                                child: const Text('重试'),
                              ),
                            ],
                          ),
                        ),
                      if (state.phase == OfficialWebPhase.loadFailed)
                        Positioned.fill(
                          child: _OfficialWebNoticePage(
                            key: OfficialWebKeys.failedPage,
                            icon: state.engineRunning
                                ? Icons.web_asset_off_outlined
                                : Icons.power_settings_new_rounded,
                            title: state.engineRunning
                                ? '官方界面加载失败'
                                : 'Agent 未运行',
                            detail: _reasonDetail(
                              state.retryReason,
                              state.errorDetail,
                            ),
                            hint: state.engineRunning
                                ? '重试只会重新加载官方界面，不会重启 Agent 或中断任务。'
                                : '可以重试；如果仍然失败，请关闭本机 Agent 后重新开启。',
                            actions: <Widget>[
                              OutlinedButton(
                                key: OfficialWebKeys.failedReturn,
                                onPressed: _returnToJingyan,
                                child: const Text('返回鲸言'),
                              ),
                              FilledButton(
                                key: OfficialWebKeys.failedRetry,
                                onPressed: _retry,
                                child: const Text('重试'),
                              ),
                              if (widget.onCloseAgent != null)
                                TextButton(
                                  key: OfficialWebKeys.failedClose,
                                  onPressed: widget.onCloseAgent,
                                  style: TextButton.styleFrom(
                                    foregroundColor: palette.danger,
                                  ),
                                  child: const Text('关闭 Agent'),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _surface(BuildContext context, int epoch) {
    final OfficialWebSurfaceBuilder? builder = widget.surfaceBuilder;
    final Widget surface = builder != null
        ? builder(context, widget.controller.attachSurface)
        : OfficialWebAndroidView(
            key: ValueKey<String>('official-web-android-view-$epoch'),
            onSurfaceCreated: widget.controller.attachSurface,
          );
    // A new surface epoch means the old page was disposed (generation /
    // account / renderer change): rebuild the platform view from scratch.
    // Returning to 鲸言 and re-entering keeps the epoch, so the page and its
    // draft stay mounted.
    return KeyedSubtree(
      key: ValueKey<String>('official-web-surface-$epoch'),
      child: surface,
    );
  }

  void _returnToJingyan() {
    unawaited(widget.controller.returnToJingyan());
  }

  void _retry() {
    unawaited(widget.controller.retry());
  }
}

/// Always-visible top bar: fixed one-tap return, bound AI name, running badge.
class _OfficialWebTopBar extends StatelessWidget {
  const _OfficialWebTopBar({required this.controller, required this.state});

  final OfficialWebController controller;
  final OfficialWebState state;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JyPalette palette = JyPalette.of(context);
    return Material(
      color: palette.slab,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: palette.hairline)),
        ),
        child: SafeArea(
          bottom: false,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              // R3/U1 200% text (WCAG 1.4.4): keep the original left/right
              // Row at normal sizes and only reflow when large text needs it.
              final Widget back = Tooltip(
                message: '返回鲸言',
                child: TextButton.icon(
                  key: OfficialWebKeys.returnToJingyan,
                  onPressed: () => unawaited(controller.returnToJingyan()),
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                  label: const Text('返回鲸言'),
                  style: TextButton.styleFrom(
                    foregroundColor: palette.text1,
                    minimumSize: const Size(48, 48),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsetsDirectional.only(
                      start: 8,
                      end: 10,
                    ),
                    textStyle: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              );
              final Widget aiName = Text(
                state.expectation.displayAiName,
                key: OfficialWebKeys.aiName,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: palette.text1,
                  fontWeight: FontWeight.w700,
                ),
              );
              final Widget badge = _AgentStatusBadge(
                engineRunning: state.engineRunning,
              );
              final divider = Container(
                width: 1,
                height: 18,
                color: palette.hairline,
              );
              const padding = EdgeInsetsDirectional.only(start: 4, end: 12);
              if (MediaQuery.textScalerOf(context).scale(1) <= 1.2) {
                return SizedBox(
                  height: 52,
                  child: Padding(
                    padding: padding,
                    child: Row(
                      children: [
                        back,
                        divider,
                        const SizedBox(width: 10),
                        Expanded(child: aiName),
                        const SizedBox(width: 8),
                        badge,
                      ],
                    ),
                  ),
                );
              }
              final double aiNameMaxWidth = math.max(
                0,
                constraints.maxWidth * 0.45,
              );
              return ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child: Center(
                  child: Padding(
                    padding: padding,
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        back,
                        divider,
                        const SizedBox(width: 10),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: aiNameMaxWidth),
                          child: aiName,
                        ),
                        const SizedBox(width: 8),
                        badge,
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Agent status in the top bar. 「Agent 运行中」 is shown only while the
/// runtime really is running; otherwise the bar says 「Agent 未运行」, so an
/// unavailable or stopped engine never looks like a running one.
class _AgentStatusBadge extends StatelessWidget {
  const _AgentStatusBadge({required this.engineRunning});

  final bool engineRunning;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JyPalette palette = JyPalette.of(context);
    final String label = engineRunning ? 'Agent 运行中' : 'Agent 未运行';
    return Semantics(
      label: label,
      child: Container(
        key: OfficialWebKeys.agentStatus,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: ShapeDecoration(
          color: engineRunning ? palette.signalSoft : palette.raised,
          shape: const StadiumBorder(),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ExcludeSemantics(
              child: Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: engineRunning ? palette.success : palette.outline,
                  shape: BoxShape.circle,
                ),
              ),
            ),
            const SizedBox(width: 5),
            ExcludeSemantics(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: engineRunning ? palette.onSignalSoft : palette.text2,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Scrim mask shown while the page is not proven ready. It blocks every
/// pointer event from reaching the page and explains which step is running.
class _OfficialWebMask extends StatelessWidget {
  const _OfficialWebMask({
    super.key,
    required this.phase,
    required this.aiName,
  });

  final OfficialWebPhase phase;
  final String aiName;

  String get _message => switch (phase) {
    OfficialWebPhase.opening => '正在打开官方界面',
    OfficialWebPhase.loading => '正在加载官方界面',
    OfficialWebPhase.locating => '正在定位会话并校验就绪',
    OfficialWebPhase.closing => '正在关闭官方界面',
    _ => '正在准备官方界面',
  };

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JyPalette palette = JyPalette.of(context);
    final bool reduced = JyMotion.reducedOf(context);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        ColoredBox(color: theme.colorScheme.scrim.withValues(alpha: 0.72)),
        // Blocks taps from reaching the WebView while nothing is proven yet.
        const ModalBarrier(dismissible: false),
        SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double minHeight = math.max(
                0,
                constraints.maxHeight - JySpace.xl * 2,
              );
              return SingleChildScrollView(
                padding: const EdgeInsets.all(JySpace.xl),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: minHeight),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 340),
                      child: DecoratedBox(
                        decoration: ShapeDecoration(
                          color: palette.overlay,
                          shape: JyShapes.rounded(
                            JyRadius.xl,
                            side: BorderSide(color: palette.hairline),
                          ),
                          shadows: JyShadows.floating(context),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(24, 24, 24, 22),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              SizedBox.square(
                                dimension: 36,
                                child: reduced
                                    // Reduced motion: a static ring, no
                                    // continuous spin.
                                    ? CircularProgressIndicator(
                                        value: 0.35,
                                        strokeWidth: 3,
                                        color: palette.signal,
                                        backgroundColor: palette.signalSoft,
                                      )
                                    : CircularProgressIndicator(
                                        strokeWidth: 3,
                                        color: palette.signal,
                                        backgroundColor: palette.signalSoft,
                                      ),
                              ),
                              const SizedBox(height: JySpace.lg),
                              // R3/U1: the stage text is a live region so a
                              // screen reader announces opening -> loading ->
                              // locating without moving focus.
                              Semantics(
                                container: true,
                                liveRegion: true,
                                child: Text(
                                  _message,
                                  key: OfficialWebKeys.maskStage,
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    color: palette.text1,
                                  ),
                                ),
                              ),
                              const SizedBox(height: JySpace.sm),
                              Text(
                                '$aiName · 完成校验后自动进入，可随时返回鲸言',
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Shared layout for the retry page and the load-failed page: a centered card
/// over the dimmed page. Scrolls when the viewport is short (landscape or
/// with the keyboard open) so it never overflows.
class _OfficialWebNoticePage extends StatelessWidget {
  const _OfficialWebNoticePage({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
    required this.hint,
    required this.actions,
  });

  final IconData icon;
  final String title;
  final String detail;
  final String hint;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final JyPalette palette = JyPalette.of(context);
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        ColoredBox(color: theme.colorScheme.scrim.withValues(alpha: 0.72)),
        SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double minHeight = math.max(
                0,
                constraints.maxHeight - JySpace.lg * 2,
              );
              return SingleChildScrollView(
                padding: const EdgeInsets.all(JySpace.lg),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: minHeight),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: DecoratedBox(
                        decoration: ShapeDecoration(
                          color: palette.overlay,
                          shape: JyShapes.rounded(
                            JyRadius.xl,
                            side: BorderSide(color: palette.hairline),
                          ),
                          shadows: JyShadows.floating(context),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(22, 22, 22, 18),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  JyIconTile(icon: icon),
                                  const SizedBox(width: JySpace.md),
                                  Expanded(
                                    child: Text(
                                      title,
                                      key: OfficialWebKeys.failedTitle,
                                      style: theme.textTheme.titleLarge
                                          ?.copyWith(color: palette.text1),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: JySpace.md),
                              Text(
                                detail,
                                key: OfficialWebKeys.failedDetail,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                              const SizedBox(height: JySpace.sm),
                              Text(
                                hint,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                              const SizedBox(height: JySpace.lg),
                              Wrap(
                                alignment: WrapAlignment.end,
                                spacing: JySpace.sm,
                                runSpacing: JySpace.sm,
                                children: actions,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Safe, user-readable explanation for each retry reason. The controller's
/// [errorDetail] is already redacted; when present it is shown instead, so
/// this mapping is the fallback and never includes URLs or tokens.
String _reasonDetail(OfficialWebRetryReason? reason, String? errorDetail) {
  final String? detail = errorDetail?.trim();
  if (detail != null && detail.isNotEmpty) return detail;
  return switch (reason) {
    OfficialWebRetryReason.targetMissing => '没有找到要打开的会话，目标会话可能已被删除或尚未同步。',
    OfficialWebRetryReason.targetExpired => '要打开的会话已过期或已被新的会话替换。',
    OfficialWebRetryReason.timeout => '官方界面在限定时间内没有完成会话就绪校验。',
    OfficialWebRetryReason.bridgeUnavailable =>
      '官方页面没有提供会话定位能力，无法定位到目标会话。请确认官方界面已注入受信客户端扩展后重试。',
    OfficialWebRetryReason.identityMismatch =>
      '官方页面显示的账号或 AI 与鲸言当前账号不一致，已停止显示。',
    OfficialWebRetryReason.identityGateRefused =>
      '当前身份或授权已失效，需要重新进入本机 Agent。',
    OfficialWebRetryReason.historyMismatch => '该会话的历史记录尚未达到预期边界，已停止显示。',
    OfficialWebRetryReason.pageLoadFailed => '官方界面页面加载失败。',
    OfficialWebRetryReason.engineNotRunning => '本机 Agent 未在运行，无法打开官方界面。',
    OfficialWebRetryReason.engineUnavailable => '本机 Agent 运行时暂不可用，无法打开官方界面。',
    OfficialWebRetryReason.rendererGone => '官方界面的渲染进程已退出，需要重试重建页面。',
    null => '官方界面暂时无法显示。',
  };
}
