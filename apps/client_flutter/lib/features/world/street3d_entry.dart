import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// Only the local cover is decoded here. The owner of [onOpen] creates
/// and disposes the actual street in its own page route.
class Street3DEntry extends StatelessWidget {
  const Street3DEntry({
    super.key,
    this.onOpen,
    this.enabled = true,
    this.homeLabel,
  });

  final VoidCallback? onOpen;
  final bool enabled;
  final String? homeLabel;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final night =
        ThemeData.estimateBrightnessForColor(palette.canvas) == Brightness.dark;
    final home = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '我的家',
          style: text.titleLarge?.copyWith(
            color: Colors.white,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (homeLabel case final String label)
          Text(label, style: text.bodyMedium?.copyWith(color: Colors.white)),
      ],
    );
    final button = onOpen == null
        ? null
        : FilledButton.icon(
            key: const Key('world-open-street3d'),
            onPressed: enabled ? onOpen : null,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFFFFBF5),
              foregroundColor: const Color(0xFF372820),
              minimumSize: const Size(JySpace.touchTarget, JySpace.touchTarget),
              padding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
              shape: JyShapes.pill,
            ),
            iconAlignment: IconAlignment.end,
            icon: const Icon(Icons.north_east_rounded, size: 18),
            label: const Text('进入街区'),
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        final stackActions =
            constraints.maxWidth < 300 ||
            MediaQuery.textScalerOf(context).scale(1) > 1.3;
        return JyShapes.clip(
          radius: JyRadius.xl,
          child: Stack(
            alignment: Alignment.bottomCenter,
            children: [
              Positioned.fill(
                child: Image.asset(
                  night
                      ? 'assets/redesign/home-night.jpg'
                      : 'assets/redesign/home.jpg',
                  key: const Key('world-home-cover'),
                  fit: BoxFit.cover,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => ColoredBox(
                    color: palette.signalSoft,
                    child: Icon(
                      Icons.cottage_outlined,
                      size: 80,
                      color: palette.onSignalSoft,
                    ),
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: (constraints.maxWidth * .89).clamp(236.0, 360.0),
                ),
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.transparent,
                        Color(0x10081523),
                        Color(0xE0081523),
                      ],
                      stops: [0, .50, 1],
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(18, 88, 18, 18),
                    child: Align(
                      alignment: AlignmentDirectional.bottomStart,
                      child: stackActions
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                home,
                                if (button != null) ...[
                                  const SizedBox(height: JySpace.md),
                                  button,
                                ],
                              ],
                            )
                          : Row(
                              children: [
                                Expanded(child: home),
                                if (button != null) ...[
                                  const SizedBox(width: JySpace.sm),
                                  button,
                                ],
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
