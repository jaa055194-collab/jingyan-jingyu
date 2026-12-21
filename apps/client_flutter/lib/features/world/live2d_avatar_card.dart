// Chat-page Live2D avatar card (increment D1): a collapsible Material card
// that hosts the native `jingyu/live2d_view` platform view, with a handle at
// the bottom edge to drag its height.
//
// Patterns consulted, no code copied (sources in tmp/d1/notes.md):
// - header + chevron toggling a card body: Flutter SDK ExpansionTile
//   (flutter/flutter, BSD-3-Clause) and skylled/expansion_tile_card (MIT);
// - drag delta clamped to [min, max]: Flutter SDK DraggableScrollableSheet
//   (flutter/flutter, BSD-3-Clause).
//
// The platform view is never animated or composited with Flutter Opacity or
// Transform. Collapsing unmounts it (the native view is disposed); expanding
// mounts a new one, which reloads the model.
import 'dart:async';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'android_live2d_renderer_host.dart';
import 'avatar_mode.dart';
import 'avatar_swap_gate.dart';
import 'live2d_avatar_session.dart';
import 'public_vrm_service.dart';
import 'vrm_avatar_stage.dart';
import 'vrm_avatar_view.dart';
import 'vrm_kept_models.dart';

/// Collapsed state and height of the avatar card.
///
/// Kept in memory for the app run only: the app has no simple per-device
/// preference store for UI layout, so a restart returns to the defaults.
final class Live2DAvatarLayout {
  Live2DAvatarLayout();

  /// Shared by every chat pane in this app run, so switching chats keeps it.
  static final Live2DAvatarLayout appRun = Live2DAvatarLayout();

  bool collapsed = false;

  /// The height the user dragged to, or null for the default.
  double? height;
}

/// Shows this device's enabled Live2D model above the chat messages.
///
/// Shows nothing when [supported] is false or no model is enabled. On a
/// failure it says what went wrong and offers retry.
class Live2DAvatarCard extends StatefulWidget {
  const Live2DAvatarCard({
    super.key,
    required this.openStore,
    required this.supported,
    this.active = true,
    this.revision = 0,
    this.onOpenWorld,
    this.vrmFallback = false,
    this.layout,
    this.maxHeight,
    this.firstFrameTimeout = const Duration(seconds: 20),
    this.modeController,
    this.openVrmStore,
    this.vrmViewBuilder,
    this.playback,
    this.publicVrmRef,
    this.publicVrmService,
  });

  static const double minHeight = 120;
  static const double defaultHeight = 220;

  /// A friend's public VRM reference. With [publicVrmService], the card resolves
  /// and shows the cache/download/fallback state (never downloads bytes itself).
  final PublicVrmRef? publicVrmRef;
  final PublicVrmService? publicVrmService;

  final Live2DStoreOpener openStore;

  /// The device-local avatar mode. Defaults to [AvatarModeController.device],
  /// whose default is [AvatarMode.vrm] (FR-38).
  final AvatarModeController? modeController;

  /// Opens the device VRM store, used when the mode is [AvatarMode.vrm].
  final Future<VrmFileStore> Function()? openVrmStore;

  /// Builds the VRM platform view; tests replace it.
  final VrmViewBuilder? vrmViewBuilder;

  /// Read-only playback state used to place hot-swaps at a safe moment
  /// (FR-39). Null means the caller has no playback source: swaps run as before
  /// (#310: replace after the first frame) and audio is never touched.
  final AvatarPlaybackSource? playback;

  /// Whether this platform hosts the Live2D view (Android only today).
  final bool supported;

  /// Whether the card is on screen. When false the session pauses its frame
  /// loop but keeps the model loaded, so returning to chat does not reload.
  final bool active;

  /// Bumped after the World page enables another model; the session re-reads
  /// the active model and loads it behind the hidden card.
  final int revision;

  /// Opens the World page from the honest failure cover, where the model can
  /// be changed or re-enabled. Null hides that action.
  final VoidCallback? onOpenWorld;

  /// Whether a real Live2D failure may be replaced by the bundled default VRM.
  final bool vrmFallback;

  /// Defaults to [Live2DAvatarLayout.appRun].
  final Live2DAvatarLayout? layout;

  /// Upper bound for the dragged height; defaults to half the window height.
  final double? maxHeight;
  final Duration firstFrameTimeout;

  @override
  State<Live2DAvatarCard> createState() => _Live2DAvatarCardState();
}

class _Live2DAvatarCardState extends State<Live2DAvatarCard> {
  /// The mode actually on screen (FR-39). A mode change that arrives while
  /// read-aloud audio is playing is held back until playback is quiet.
  late AvatarMode _displayedMode;

  /// FR-39 gate: defers model/mode swaps to a quiet playback point; a null
  /// playback source keeps the pre-FR-39 immediate behaviour.
  late AvatarSwapGate _swapGate;
  AvatarPlaybackSource? _playback;

  late final Live2DAvatarSession _session = Live2DAvatarSession(
    openStore: widget.openStore,
    supported: widget.supported,
    // Reads the current gate on every call: `playback` may be re-bound by
    // didUpdateWidget, and the session must not hold a stale gate.
    awaitSwapWindow: () => _swapGate.waitForQuiet(),
  );

  Live2DAvatarLayout get _layout => widget.layout ?? Live2DAvatarLayout.appRun;

  AvatarModeController get _modeController =>
      widget.modeController ?? AvatarModeController.device;

  bool _vrmHasModel = false;
  bool? _vrmCollapsed;
  String? _publicVrmStatus;
  VrmDownloadCancellation? _publicDownload;

  /// The card is collapsed by default while the VRM track has no enabled
  /// model, so an unconfigured account keeps the compact chat layout.
  bool get _vrmDefaultCollapsed =>
      _displayedMode == AvatarMode.vrm && !_vrmHasModel;

  bool get _effectiveCollapsed => _displayedMode == AvatarMode.vrm
      ? _vrmCollapsed ?? _vrmDefaultCollapsed
      : _layout.collapsed;

  @override
  void initState() {
    super.initState();
    _displayedMode = _modeController.mode;
    _playback = widget.playback;
    _swapGate = AvatarSwapGate(_playback);
    _playback?.changes.addListener(_onPlaybackChanged);
    _session.addListener(_changed);
    _session.setActive(widget.active);
    _session.refresh();
    _modeController.addListener(_onModeChanged);
    unawaited(_modeController.load());
    unawaited(_resolveVrmModel());
    unawaited(_resolvePublicVrm());
  }

  Future<void> _resolvePublicVrm() async {
    _publicDownload?.cancel();
    _publicDownload = null;
    final ref = widget.publicVrmRef;
    final service = widget.publicVrmService;
    if (ref == null || service == null) return;
    final request = _publicDownload = VrmDownloadCancellation();
    final resolution = await service.resolveFriend(ref, cancellation: request);
    if (!mounted || request.isCancelled) return;
    setState(() {
      _publicVrmStatus = switch (resolution.kind) {
        PublicVrmResolutionKind.cached => '好友公开 VRM（已缓存，sha256 已校验）',
        PublicVrmResolutionKind.downloaded => '好友公开 VRM（已下载并校验）',
        PublicVrmResolutionKind.blocked => '该好友已被拉黑，不再请求其模型',
        PublicVrmResolutionKind.fallbackDefault => '好友 VRM 不可用，使用默认 VRM（${resolution.reason ?? ''}）',
      };
    });
  }

  @override
  void didUpdateWidget(Live2DAvatarCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playback != widget.playback) {
      oldWidget.playback?.changes.removeListener(_onPlaybackChanged);
      _swapGate.cancel();
      _playback = widget.playback;
      _swapGate = AvatarSwapGate(_playback);
      _playback?.changes.addListener(_onPlaybackChanged);
    }
    if (oldWidget.modeController != widget.modeController) {
      oldWidget.modeController?.removeListener(_onModeChanged);
      _modeController.addListener(_onModeChanged);
      // A different controller is a deliberate wiring change, not a hot-swap:
      // show its current value immediately.
      _displayedMode = _modeController.mode;
      unawaited(_modeController.load());
      unawaited(_resolveVrmModel());
    }
    if (oldWidget.active != widget.active) {
      _session.setActive(widget.active);
    }
    if (oldWidget.revision != widget.revision) {
      _requestHotSwap(() {
        unawaited(_session.onActiveModelChanged());
        unawaited(_resolveVrmModel());
      });
    }
    if (oldWidget.publicVrmService != widget.publicVrmService ||
        oldWidget.publicVrmRef?.ownerId != widget.publicVrmRef?.ownerId ||
        oldWidget.publicVrmRef?.sha256 != widget.publicVrmRef?.sha256 ||
        oldWidget.publicVrmRef?.assetId != widget.publicVrmRef?.assetId) {
      _publicVrmStatus = null;
      unawaited(_resolvePublicVrm());
    }
  }

  @override
  void dispose() {
    _publicDownload?.cancel();
    _playback?.changes.removeListener(_onPlaybackChanged);
    _swapGate.cancel();
    _modeController.removeListener(_onModeChanged);
    _session.removeListener(_changed);
    _session.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// Runs [action] now when the playback chain allows it, else queues it for the
  /// next quiet observation (playback end/stop). Never touches audio.
  void _requestHotSwap(VoidCallback action) {
    if (!mounted) return;
    _swapGate.submit(action);
  }

  void _onPlaybackChanged() {
    if (!mounted) return;
    if (_swapGate.flush()) setState(() {});
  }

  /// A mode change (Live2D ↔ VRM) is a visible hot-swap, so it obeys the same
  /// gate: hold the old body until playback is quiet.
  void _onModeChanged() {
    if (!mounted) return;
    final AvatarMode next = _modeController.mode;
    if (next == _displayedMode) {
      setState(() {});
      return;
    }
    _requestHotSwap(() {
      if (!mounted) return;
      setState(() => _displayedMode = next);
    });
  }

  double _maxHeight(BuildContext context) {
    final max = widget.maxHeight ?? MediaQuery.sizeOf(context).height / 2;
    return max < Live2DAvatarCard.minHeight ? Live2DAvatarCard.minHeight : max;
  }

  double _height(BuildContext context) => (_layout.height ??
          Live2DAvatarCard.defaultHeight)
      .clamp(Live2DAvatarCard.minHeight, _maxHeight(context))
      .toDouble();

  void _resize(BuildContext context, double delta) {
    setState(() => _layout.height = (_height(context) + delta)
        .clamp(Live2DAvatarCard.minHeight, _maxHeight(context))
        .toDouble());
  }

  void _toggle() {
    final collapse = !_effectiveCollapsed;
    // Collapsing removes the platform view; drop its renderer now.
    if (collapse) _session.releaseView();
    setState(() {
      if (_displayedMode == AvatarMode.vrm) _vrmCollapsed = collapse;
      _layout.collapsed = collapse;
    });
  }

  /// Resolves whether this device has an enabled VRM, which decides the
  /// default-collapsed header. A failure counts as "no model", never as an
  /// expanded empty card.
  Future<void> _resolveVrmModel() async {
    var has = false;
    try {
      final store = await (widget.openVrmStore ?? openDeviceVrmStore)();
      has = store.activeModelId != null;
    } catch (_) {
      has = false;
    }
    if (mounted) setState(() => _vrmHasModel = has);
  }

  void _onPlatformViewCreated(int generation, int viewId) {
    if (!mounted || generation != _session.generation) return;
    _session.attach(
      AndroidLive2DAvatarRenderer(
        viewId,
        firstFrameTimeout: widget.firstFrameTimeout,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = _session.status;
    // In VRM mode the card always has something to show: the enabled VRM or
    // the bundled default, so a missing Live2D model never hides it.
    if (_displayedMode == AvatarMode.live2d &&
        status == Live2DAvatarStatus.hidden) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final collapsed = _effectiveCollapsed;
    final name = _session.displayName;
    return Card(
      key: const Key('live2d-avatar-card'),
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            dense: true,
            leading: const Icon(Icons.face_outlined),
            title: Text(
              _displayedMode == AvatarMode.vrm
                  ? 'VRM 形象'
                  : name.isEmpty
                  ? '形象'
                  : name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall,
            ),
            trailing: IconButton(
              key: const Key('live2d-avatar-toggle'),
              tooltip: collapsed ? '展开形象' : '收起形象',
              icon: Icon(collapsed ? Icons.expand_more : Icons.expand_less),
              onPressed: _toggle,
            ),
          ),
          if (!collapsed) ...<Widget>[
            SizedBox(
              key: const Key('live2d-avatar-body'),
              height: _height(context),
              child: _body(status),
            ),
            _ResizeHandle(
              key: const Key('live2d-avatar-resize'),
              onDrag: (delta) => _resize(context, delta),
            ),
          ],
          if (_publicVrmStatus != null)
            Padding(
              key: const Key('live2d-avatar-public-vrm'),
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.verified_user, size: 16),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      _publicVrmStatus!,
                      style: theme.textTheme.bodySmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _body(Live2DAvatarStatus status) {
    if (_displayedMode == AvatarMode.vrm) {
      // The VRM track owns no audio: switching modes swaps the platform view
      // only, so playback elsewhere in the app is never interrupted.
      return VrmAvatarStage(
        key: const Key('avatar-vrm-stage'),
        openStore: widget.openVrmStore ?? openDeviceVrmStore,
        revision: widget.revision,
        onOpenWorld: widget.onOpenWorld,
        firstFrameTimeout: widget.firstFrameTimeout,
        viewBuilder: widget.vrmViewBuilder,
      );
    }
    final generation = _session.generation;
    final directory = _session.directory;
    if (status == Live2DAvatarStatus.failed && widget.vrmFallback) {
      return _VrmFallback(
        key: const Key('live2d-avatar-vrm-fallback'),
        onRetry: _session.retry,
        onOpenWorld: widget.onOpenWorld,
      );
    }
    return Semantics(
      container: true,
      label: 'Live2D 形象',
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (directory != null)
            AndroidView(
              key: ValueKey<int>(generation),
              viewType: AndroidLive2DRendererHost.viewType,
              onPlatformViewCreated: (viewId) =>
                  _onPlatformViewCreated(generation, viewId),
            ),
          if (status == Live2DAvatarStatus.loading)
            const _LoadingCover(key: Key('live2d-avatar-loading')),
          if (status == Live2DAvatarStatus.failed)
            _FailedCover(
              key: const Key('live2d-avatar-failed'),
              reason: _session.errorText ?? '形象无法显示。',
              detail: _session.errorDetail,
              onRetry: _session.retry,
              onOpenWorld: widget.onOpenWorld,
            ),
        ],
      ),
    );
  }
}

/// Honest default-VRM fallback: the synthetic asset is a local placeholder,
/// not the user's Live2D model. Live2D retry stays available.
class _VrmFallback extends StatelessWidget {
  const _VrmFallback({
    super.key,
    required this.onRetry,
    required this.onOpenWorld,
  });

  final VoidCallback onRetry;
  final VoidCallback? onOpenWorld;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        const VrmAvatarView(),
        Align(
          alignment: Alignment.bottomCenter,
          child: Material(
            color: theme.colorScheme.surface.withValues(alpha: 0.86),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      'Live2D 暂不可用，已显示默认 VRM 兜底',
                      style: theme.textTheme.bodySmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    key: const Key('live2d-avatar-vrm-retry'),
                    onPressed: onRetry,
                    child: const Text('重试 Live2D'),
                  ),
                  if (onOpenWorld != null)
                    TextButton(
                      key: const Key('live2d-avatar-vrm-open-world'),
                      onPressed: onOpenWorld,
                      child: const Text('世界页'),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A grip at the card's bottom edge; dragging it changes the body height.
class _ResizeHandle extends StatelessWidget {
  const _ResizeHandle({super.key, required this.onDrag});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: '拖动调整形象高度',
      onIncrease: () => onDrag(24),
      onDecrease: () => onDrag(-24),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (details) => onDrag(details.delta.dy),
        child: SizedBox(
          height: 20,
          child: Center(
            child: Container(
              width: 32,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LoadingCover extends StatelessWidget {
  const _LoadingCover({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ColoredBox(
      color: scheme.surfaceContainerHighest,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox.square(
              dimension: 32,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(height: 12),
            Text(
              '正在加载形象…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FailedCover extends StatelessWidget {
  const _FailedCover({
    super.key,
    required this.reason,
    required this.detail,
    required this.onRetry,
    required this.onOpenWorld,
  });

  final String reason;
  final String? detail;
  final VoidCallback onRetry;
  final VoidCallback? onOpenWorld;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final detail = this.detail;
    return ColoredBox(
      color: scheme.surfaceContainerHighest,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.error_outline, size: 32, color: scheme.error),
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  reason,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              if (detail != null) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  detail,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                key: const Key('live2d-avatar-retry'),
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
              if (onOpenWorld != null) ...<Widget>[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const Key('live2d-avatar-open-world'),
                  onPressed: onOpenWorld,
                  icon: const Icon(Icons.settings_outlined),
                  label: const Text('打开世界页设置'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
