import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// The shell supplies its account-scoped timeline. The timeline owns the
/// composer and refresh callbacks, so Space shares its toolbar and scroll view.
class SpaceScreen extends InheritedWidget {
  const SpaceScreen({
    super.key = const Key('space-page'),
    required Widget moments,
    this.offline = false,
    this.onOpenCompanion,
    this.onOpenWorld,
  }) : super(child: moments);

  final bool offline;
  final VoidCallback? onOpenCompanion;
  final VoidCallback? onOpenWorld;

  static SpaceScreen? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SpaceScreen>();

  @override
  bool updateShouldNotify(SpaceScreen oldWidget) =>
      offline != oldWidget.offline ||
      onOpenCompanion != oldWidget.onOpenCompanion ||
      onOpenWorld != oldWidget.onOpenWorld;

  Widget toolbar(BuildContext context, List<Widget> actions) {
    final palette = JyPalette.of(context);
    final title = Semantics(
      header: true,
      child: Text(
        '空间',
        key: const Key('space-title'),
        style: Theme.of(context).textTheme.headlineSmall
            ?.copyWith(color: palette.text1),
      ),
    );
    final controls = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.end,
      children: [
        if (onOpenWorld != null || onOpenCompanion != null)
          PopupMenuButton<String>(
            key: const Key('space-more'),
            tooltip: '空间更多操作',
            onSelected: (value) {
              if (value == 'world') onOpenWorld?.call();
              if (value == 'companion') onOpenCompanion?.call();
            },
            itemBuilder: (_) => [
              if (onOpenCompanion != null)
                const PopupMenuItem(
                  key: Key('space-open-companion'),
                  value: 'companion',
                  child: Text('记忆与陪伴'),
                ),
              if (onOpenWorld != null)
                const PopupMenuItem(
                  key: Key('space-open-world'),
                  value: 'world',
                  child: Text('打开世界'),
                ),
            ],
          ),
        ...actions,
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final twoLines =
            constraints.maxWidth < 300 ||
            MediaQuery.textScalerOf(context).scale(1) > 1.35;
        final heading = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: title),
            if (offline) ...[
              const SizedBox(width: JySpace.sm),
              Tooltip(
                message: '当前离线',
                child: Icon(
                  Icons.cloud_off_outlined,
                  color: palette.text2,
                  size: 18,
                ),
              ),
            ],
          ],
        );
        if (twoLines) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [heading, controls],
          );
        }
        return Row(
          children: [
            Expanded(child: heading),
            controls,
          ],
        );
      },
    );
  }
}
