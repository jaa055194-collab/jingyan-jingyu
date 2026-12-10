import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';

import 'splash_video_controller.dart';

/// The first-launch film: the main film once, then the silent loop, until the
/// user taps. A tap before the main film has ended is ignored.
///
/// The film is 9:16 and is letterboxed on taller screens, so the system bars
/// sit over the black bars; the screen does not change the system UI mode, which
/// would put a system "full screen" notice on top of the film.
///
/// The film itself is the native `jingyu/splash_video` platform view. Tests
/// pass a [controller] and a [videoBuilder] instead.
class SplashVideoScreen extends StatefulWidget {
  const SplashVideoScreen({
    super.key,
    required this.onEnter,
    this.controller,
    this.videoBuilder,
  });

  /// Called once, when the user taps after the main film has ended.
  final VoidCallback onEnter;

  /// The rule of the film. The screen creates its own when null.
  final SplashVideoController? controller;

  /// Builds the film and reports its native view id through `onCreated`. The
  /// default is the native view.
  final Widget Function(BuildContext context, ValueChanged<int> onCreated)?
  videoBuilder;

  @override
  State<SplashVideoScreen> createState() => _SplashVideoScreenState();
}

class _SplashVideoScreenState extends State<SplashVideoScreen>
    with WidgetsBindingObserver {
  static const _viewType = 'jingyu/splash_video';

  late final SplashVideoController _controller =
      widget.controller ?? SplashVideoController();
  MethodChannel? _channel;
  bool _entered = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onController);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_onController);
    _channel?.setMethodCallHandler(null);
    if (widget.controller == null) _controller.dispose();
    super.dispose();
  }

  void _onController() {
    if (mounted) setState(() {});
  }

  /// Called by the native view with its id; events are queued natively until
  /// this channel's first call.
  void _attach(int viewId) {
    final channel = MethodChannel('$_viewType/$viewId');
    channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'ended':
          _controller.mainEnded();
        case 'error':
          _controller.fail();
        case 'tapped':
          _enter();
      }
    });
    channel.invokeMethod<void>('ready');
    _channel = channel;
  }

  void _enter() {
    if (_entered || !_controller.tap()) return;
    _entered = true;
    widget.onEnter();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final channel = _channel;
    if (channel == null) return;
    switch (state) {
      case AppLifecycleState.resumed:
        channel.invokeMethod<void>('resume');
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        channel.invokeMethod<void>('pause');
    }
  }

  Widget _buildVideo() {
    final builder = widget.videoBuilder;
    if (builder != null) return builder(context, _attach);
    return AndroidView(viewType: _viewType, onPlatformViewCreated: _attach);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFF000000),
    body: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _enter,
      child: Center(
        child: AspectRatio(
          aspectRatio: 9 / 16,
          child: LayoutBuilder(
            builder: (context, constraints) => Stack(
              fit: StackFit.expand,
              children: [
                if (_controller.failed)
                  const Center(
                    child: Text(
                      '鲸言鲸语',
                      style: TextStyle(
                        color: Color(0xFFEDE6DA),
                        fontSize: 44,
                        letterSpacing: 16,
                      ),
                    ),
                  )
                else
                  _buildVideo(),
                // The film's input line sits at 64% of its height; the hint
                // goes just below it.
                Align(
                  alignment: const Alignment(0, 0.4),
                  child: AnimatedOpacity(
                    key: const Key('splash-hint'),
                    opacity: _controller.hintVisible ? 1 : 0,
                    duration: const Duration(milliseconds: 400),
                    child: Text(
                      '轻点，回它一句',
                      style: TextStyle(
                        color: const Color(0xFFEDE6DA).withValues(alpha: 0.8),
                        fontSize: constraints.maxHeight * 0.0165,
                        letterSpacing: constraints.maxHeight * 0.004,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
