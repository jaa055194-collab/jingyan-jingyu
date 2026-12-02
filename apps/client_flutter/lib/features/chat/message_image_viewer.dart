import 'package:material_ui/material_ui.dart';

import '../../net/attachment_api.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// Widget key for the immersive full-screen image route.
const Key messageImageViewerKey = Key('message-image-viewer');

/// A full-screen, immersive image surface for one chat image.
///
/// The bytes arrive already read by the inline row, so opening never touches
/// the host again. Decoding is bounded to 1080px, pinch and double-tap zoom
/// move the same [TransformationController], and the decoded provider is
/// evicted when the route is disposed. Normal route pop keeps the system back
/// gesture working.
class MessageImageViewer extends StatefulWidget {
  const MessageImageViewer({super.key, required this.image, this.name = '图片'});

  final MessageImage image;
  final String name;

  /// Push the viewer with the bytes already fetched by the chat row.
  static Future<void> open(
    BuildContext context, {
    required MessageImage image,
    String? name,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) =>
            MessageImageViewer(image: image, name: name ?? '图片'),
      ),
    );
  }

  @override
  State<MessageImageViewer> createState() => _MessageImageViewerState();
}

class _MessageImageViewerState extends State<MessageImageViewer> {
  static const double _doubleTapScale = 2.5;

  final TransformationController _transform = TransformationController();
  late final ImageProvider _provider = ResizeImage(
    MemoryImage(widget.image.bytes),
    width: 1080,
    height: 1080,
    policy: ResizeImagePolicy.fit,
  );
  Offset? _doubleTapPosition;

  @override
  void dispose() {
    // Evict both the sized wrapper and the in-memory bytes provider so no
    // decoded pixels or plaintext bytes survive the viewer.
    final ImageProvider provider = _provider;
    provider.evict();
    if (provider is ResizeImage) {
      provider.imageProvider.evict();
    }
    _transform.dispose();
    super.dispose();
  }

  void _toggleZoom() {
    if (_transform.value.getMaxScaleOnAxis() > 1.01) {
      _transform.value = Matrix4.identity();
      return;
    }
    final Offset focus = _doubleTapPosition ?? Offset.zero;
    final Matrix4 zoom = Matrix4.identity();
    zoom.setEntry(0, 0, _doubleTapScale);
    zoom.setEntry(1, 1, _doubleTapScale);
    zoom.setEntry(0, 3, -focus.dx * (_doubleTapScale - 1));
    zoom.setEntry(1, 3, -focus.dy * (_doubleTapScale - 1));
    _transform.value = zoom;
  }

  @override
  Widget build(BuildContext context) {
    // The viewer is intentionally dark in both app themes: an image reads
    // best against the dark canvas, not the misty-green day surface.
    final JyPalette palette = JyPalette.dark;
    return Scaffold(
      key: messageImageViewerKey,
      backgroundColor: palette.canvas,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onDoubleTapDown: (TapDownDetails details) =>
                  _doubleTapPosition = details.localPosition,
              onDoubleTap: _toggleZoom,
              child: InteractiveViewer(
                key: const Key('message-image-viewer-zoom'),
                transformationController: _transform,
                minScale: 1,
                maxScale: 4,
                child: Center(
                  child: Image(
                    image: _provider,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    semanticLabel: widget.name,
                    errorBuilder:
                        (
                          BuildContext context,
                          Object error,
                          StackTrace? stackTrace,
                        ) => Text(
                          '图片无法显示',
                          style: TextStyle(color: palette.text2, fontSize: 15),
                        ),
                  ),
                ),
              ),
            ),
            PositionedDirectional(
              top: 0,
              start: 0,
              end: 0,
              child: ColoredBox(
                color: palette.overlay.withValues(alpha: 0.86),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.xs,
                    JySpace.xs,
                    JySpace.xs,
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          widget.name,
                          key: const Key('message-image-viewer-name'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: palette.text1),
                        ),
                      ),
                      IconButton(
                        key: const Key('message-image-viewer-close'),
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(context).maybePop(),
                        color: palette.text1,
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
