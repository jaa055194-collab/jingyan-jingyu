import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// Full-screen, one-shot flash photo. The countdown is driven by the host's
/// `expiresInMs`; closing or reaching zero pops this route and the caller then
/// reports the burn. The decoded image provider is evicted on dispose so no
/// pixels survive the dialog.
class FlashPhotoView extends StatefulWidget {
  const FlashPhotoView({
    super.key,
    required this.provider,
    required this.expiresInMs,
  });

  final ImageProvider provider;
  final int expiresInMs;

  @override
  State<FlashPhotoView> createState() => _FlashPhotoViewState();
}

class _FlashPhotoViewState extends State<FlashPhotoView> {
  static const _tick = Duration(milliseconds: 200);

  late final int _totalMs;
  late int _remainingMs;
  Timer? _timer;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _totalMs = widget.expiresInMs;
    _remainingMs = _totalMs;
    // Count the host-owned window on this control's own ticks. The window is
    // short and advisory (the host also enforces it), so a drifted timer can
    // never extend access: the dialog closes no later than this countdown.
    _timer = Timer.periodic(_tick, (_) {
      if (!mounted) return;
      if (_remainingMs <= _tick.inMilliseconds) {
        _remainingMs = 0;
        _close();
      } else {
        setState(() => _remainingMs -= _tick.inMilliseconds);
      }
    });
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _timer?.cancel();
    final provider = widget.provider;
    // Evict both the sized wrapper and the in-memory bytes provider.
    provider.evict();
    if (provider is ResizeImage) provider.imageProvider.evict();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final remaining = (_remainingMs / 1000).ceil();
    final progress = _totalMs == 0 ? 0.0 : _remainingMs / _totalMs;
    return PopScope(
      canPop: false,
      child: Dialog(
        key: const Key('flash-photo-dialog'),
        // The flash view is deliberately full-bleed; opt out of the shared
        // dialog width cap in the theme so its immersive surface stays intact.
        constraints: const BoxConstraints(minWidth: 280),
        insetPadding: EdgeInsets.zero,
        backgroundColor: palette.scrim,
        child: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              InteractiveViewer(
                key: const Key('flash-photo-viewer'),
                minScale: 1,
                maxScale: 4,
                child: Center(
                  child: Image(
                    key: const Key('flash-photo-image'),
                    image: widget.provider,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Text(
                      '闪照无法显示。',
                      style: TextStyle(color: palette.onDanger),
                    ),
                  ),
                ),
              ),
              PositionedDirectional(
                top: JySpace.sm,
                end: JySpace.sm,
                child: IconButton.filledTonal(
                  key: const Key('flash-photo-close'),
                  tooltip: '关闭闪照',
                  onPressed: _close,
                  icon: const Icon(Icons.close),
                ),
              ),
              PositionedDirectional(
                start: JySpace.lg,
                end: JySpace.lg,
                bottom: JySpace.lg,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        '闪照将在 $remaining 秒后销毁 · 只可查看一次',
                        key: const Key('flash-photo-countdown-text'),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium
                            ?.copyWith(color: palette.onDanger),
                      ),
                    ),
                    const SizedBox(height: JySpace.sm),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(JyRadius.pill),
                      child: LinearProgressIndicator(
                        key: const Key('flash-photo-countdown'),
                        value: progress,
                        minHeight: 6,
                        color: palette.danger,
                        backgroundColor: palette.overlay,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
