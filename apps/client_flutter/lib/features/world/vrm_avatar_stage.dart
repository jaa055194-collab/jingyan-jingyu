import 'dart:async';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'android_vrm_renderer_host.dart';
import 'vrm_avatar_view.dart';
import 'vrm_kept_models.dart';

/// Builds the platform view for a model path. Tests replace it so they do not
/// need a real Android platform view.
typedef VrmViewBuilder =
    Widget Function(String? modelPath, ValueChanged<int>? onCreated);

/// The VRM body of the chat avatar card.
///
/// It shows the device's enabled VRM, or the bundled default when there is no
/// enabled model, the file is gone, or the viewer failed. The failure path is
/// honest: it says what happened and keeps a retry action, instead of claiming
/// the user's model is on screen.
class VrmAvatarStage extends StatefulWidget {
  const VrmAvatarStage({
    super.key,
    this.openStore = openDeviceVrmStore,
    this.revision = 0,
    this.onOpenWorld,
    this.firstFrameTimeout = const Duration(seconds: 20),
    this.viewBuilder,
  });

  final Future<VrmFileStore> Function() openStore;
  final int revision;
  final VoidCallback? onOpenWorld;
  final Duration firstFrameTimeout;
  final VrmViewBuilder? viewBuilder;

  @override
  State<VrmAvatarStage> createState() => _VrmAvatarStageState();
}

class _VrmAvatarStageState extends State<VrmAvatarStage> {
  String? _path;
  bool _resolved = false;
  bool _ready = false;
  String? _error;
  int _generation = 0;
  AndroidVrmRendererHost? _host;
  StreamSubscription<Map<String, Object?>>? _events;
  Timer? _timeout;

  @override
  void initState() {
    super.initState();
    unawaited(_resolve());
  }

  @override
  void didUpdateWidget(VrmAvatarStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) unawaited(_resolve());
  }

  @override
  void dispose() {
    _timeout?.cancel();
    unawaited(_events?.cancel());
    _host?.dispose();
    super.dispose();
  }

  Future<void> _resolve() async {
    String? path;
    var error = false;
    try {
      final store = await widget.openStore();
      final id = store.activeModelId;
      if (id != null) {
        try {
          path = store.modelFile(id);
        } on StateError {
          path = null;
        }
      }
    } on Object {
      error = true;
    }
    if (!mounted) return;
    setState(() {
      _resolved = true;
      _path = path;
      _ready = false;
      _error = error ? '本机 VRM 记录无法读取，已显示默认 VRM。' : null;
      _generation++;
    });
  }

  void _onViewCreated(int viewId) {
    _timeout?.cancel();
    unawaited(_events?.cancel());
    _host?.dispose();
    final host = AndroidVrmRendererHost(viewId);
    _host = host;
    _events = host.events.listen((event) {
      if (!mounted) return;
      final name = event['event'];
      if (name == 'ready') {
        _timeout?.cancel();
        setState(() => _ready = true);
      } else if (name == 'error') {
        _timeout?.cancel();
        setState(() {
          _ready = false;
          _error = 'VRM 无法显示，已回退默认 VRM。';
          _path = null;
          _generation++;
        });
      }
    });
    unawaited(host.attach());
    _timeout = Timer(widget.firstFrameTimeout, () {
      if (!mounted || _ready) return;
      setState(() {
        _error = 'VRM 加载超时，已回退默认 VRM。';
        _path = null;
        _generation++;
      });
    });
  }

  Widget _defaultView(String? path, ValueChanged<int>? onCreated) => VrmAvatarView(
    key: ValueKey<int>(_generation),
    modelPath: path,
    onPlatformViewCreated: onCreated,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      container: true,
      label: 'VRM 形象',
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_resolved)
            (widget.viewBuilder ?? _defaultView)(_path, _onViewCreated),
          if (!_resolved || !_ready)
            ColoredBox(
              color: theme.colorScheme.surfaceContainerHighest,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // No indeterminate spinner: the VRM card is visible by
                    // default, and an endless animation would keep host pages
                    // from settling while the viewer boots.
                    Icon(
                      Icons.view_in_ar_outlined,
                      size: 28,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '正在加载 VRM 形象…',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_error case final error?)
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
                          error,
                          key: const Key('vrm-stage-error'),
                          style: theme.textTheme.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      TextButton(
                        key: const Key('vrm-stage-retry'),
                        onPressed: () {
                          setState(() {
                            _error = null;
                            _ready = false;
                          });
                          unawaited(_resolve());
                        },
                        child: const Text('重试'),
                      ),
                      if (widget.onOpenWorld != null)
                        TextButton(
                          key: const Key('vrm-stage-open-world'),
                          onPressed: widget.onOpenWorld,
                          child: const Text('世界页'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
