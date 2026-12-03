import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// A compact status capsule for the two world pages.
///
/// It always carries the status word itself next to a semantic icon, so a
/// state is never told by colour alone (v3 详细设计规格 2.1 / 5.5). The
/// background is a soft tint, the text keeps the main text colour: the icon
/// carries the semantic colour, the word stays readable.
class WorldPill extends StatelessWidget {
  /// Creates a pill for [label].
  const WorldPill({
    super.key,
    required this.label,
    required this.icon,
    required this.foreground,
    required this.background,
    this.iconColor,
    this.textStyle,
    this.semanticLabel,
  });

  /// The status word, for example 「已读取」.
  final String label;

  /// The icon that encodes the status.
  final IconData icon;

  /// The colour of the label text.
  final Color foreground;

  /// The soft background of the capsule.
  final Color background;

  /// The colour of the icon. Defaults to [foreground].
  final Color? iconColor;

  /// The text style. Defaults to [TextTheme.labelMedium].
  final TextStyle? textStyle;

  /// Read by screen readers instead of the icon and label, for example
  /// 「状态：已读取」. Null reads the label text itself.
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final TextStyle? style =
        (textStyle ?? Theme.of(context).textTheme.labelMedium)?.copyWith(
          color: foreground,
        );
    final Widget pill = DecoratedBox(
      decoration: ShapeDecoration(color: background, shape: JyShapes.pill),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.md,
          JySpace.xs + 1,
          JySpace.md,
          JySpace.xs + 1,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(icon, size: 16, color: iconColor ?? foreground),
            ),
            const SizedBox(width: JySpace.xs + 2),
            // The labels are two to three characters; the capsule keeps one
            // line and the caller moves it below a title when the row is too
            // narrow (a flexible child here would need a bounded width).
            Text(label, style: style),
          ],
        ),
      ),
    );
    final String? semantics = semanticLabel;
    if (semantics == null) return pill;
    return Semantics(
      container: true,
      label: semantics,
      child: ExcludeSemantics(child: pill),
    );
  }
}
