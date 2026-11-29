import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// A small status pill for plugin rows (installed / updatable / enabled).
///
/// Colour comes from [JyPalette]; it never relies on colour alone: the label
/// always states the status in words.
class PluginStatusPill extends StatelessWidget {
  const PluginStatusPill({
    super.key,
    required this.label,
    this.emphasis = false,
  });

  final String label;

  /// Uses the signal tint for actionable or positive states.
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: emphasis ? palette.signalSoft : palette.raised,
        shape: JyShapes.roundedBy(
          const BorderRadius.all(Radius.circular(JyRadius.pill)),
          side: BorderSide(
            color: emphasis ? palette.signalSoft : palette.hairline,
          ),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: JySpace.xs,
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: emphasis ? palette.onSignalSoft : palette.text2,
          ),
        ),
      ),
    );
  }
}

/// One read-only fact line: label on the start side, value wrapped on the end.
class PluginFactRow extends StatelessWidget {
  const PluginFactRow({
    super.key,
    required this.label,
    required this.value,
    this.valueKey,
  });

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              key: valueKey,
              style: text.bodyMedium?.copyWith(color: palette.text1),
            ),
          ),
        ],
      ),
    );
  }
}

/// A heading inside a plugin slab, using the design-system type scale.
class PluginSubheading extends StatelessWidget {
  const PluginSubheading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Text(
      text,
      style: Theme.of(context).textTheme.titleSmall
          ?.copyWith(color: palette.text1),
    );
  }
}
