import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import '../moments/moments_screen.dart';

/// The redesigned Space destination.
///
/// [MomentsScreen] remains the source of truth for the timeline.  The shell
/// builds it with the account-scoped repository, so this page does not invent
/// feed rows or duplicate publish/like/comment writes.  Keeping the existing
/// screen as an injected child also means offline, empty, malformed and
/// session-invalid states keep their honest copy and retry behaviour.
class SpaceScreen extends StatelessWidget {
  const SpaceScreen({
    super.key,
    this.moments,
    this.momentsBuilder,
    this.offline = false,
    this.onOpenCompanion,
    this.onOpenWorld,
  });

  /// A fully wired moments page.  Prefer this in the shell so all existing
  /// repository callbacks and session guards are preserved.
  final Widget? moments;

  /// Lazily creates the wired moments page when a shell needs the current
  /// [BuildContext] while constructing its callbacks.
  final WidgetBuilder? momentsBuilder;

  /// Mirrors the repository's current offline state in the Space header.  The
  /// child still owns the detailed offline banner and queued counts.
  final bool offline;

  /// Optional shortcut to the existing companion surface.
  final VoidCallback? onOpenCompanion;

  /// Optional shortcut to the World destination.
  final VoidCallback? onOpenWorld;

  Widget _timeline(BuildContext context) {
    final Widget? injected = moments;
    if (injected != null) return injected;
    final WidgetBuilder? builder = momentsBuilder;
    return builder == null ? const MomentsScreen() : builder(context);
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final double pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
    return Scaffold(
      key: const Key('space-page'),
      backgroundColor: palette.canvas,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                pagePad,
                JySpace.md,
                pagePad,
                JySpace.sm,
              ),
              child: _SpaceHeader(
                offline: offline,
                onOpenCompanion: onOpenCompanion,
                onOpenWorld: onOpenWorld,
                titleStyle: text.titleLarge?.copyWith(color: palette.text1),
                subtitleStyle: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
            Expanded(child: _timeline(context)),
          ],
        ),
      ),
    );
  }
}

class _SpaceHeader extends StatelessWidget {
  const _SpaceHeader({
    required this.offline,
    required this.onOpenCompanion,
    required this.onOpenWorld,
    required this.titleStyle,
    required this.subtitleStyle,
  });

  final bool offline;
  final VoidCallback? onOpenCompanion;
  final VoidCallback? onOpenWorld;
  final TextStyle? titleStyle;
  final TextStyle? subtitleStyle;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Semantics(
                container: true,
                header: true,
                child: Text(
                  '空间',
                  key: const Key('space-title'),
                  style: titleStyle,
                ),
              ),
            ),
            if (onOpenWorld != null)
              IconButton(
                key: const Key('space-open-world'),
                tooltip: '打开世界',
                onPressed: onOpenWorld,
                icon: const Icon(Icons.public_rounded),
              ),
            if (onOpenCompanion != null)
              IconButton(
                key: const Key('space-open-companion'),
                tooltip: '打开记忆与陪伴',
                onPressed: onOpenCompanion,
                icon: const Icon(Icons.favorite_border_rounded),
              ),
          ],
        ),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '和伙伴分享日常，也看看朋友正在记录什么。',
                key: const Key('space-subtitle'),
                style: subtitleStyle,
              ),
            ),
            if (offline)
              _SpaceStatusPill(
                label: '离线缓存',
                icon: Icons.cloud_off_rounded,
                color: palette.warning,
              ),
          ],
        ),
      ],
    );
  }
}

class _SpaceStatusPill extends StatelessWidget {
  const _SpaceStatusPill({
    required this.label,
    required this.icon,
    required this.color,
  });

  final String label;
  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return Semantics(
      container: true,
      label: label,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: color.withValues(alpha: 0.14),
          shape: JyShapes.pill,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.sm),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ExcludeSemantics(child: Icon(icon, size: 16, color: color)),
              const SizedBox(width: JySpace.xs),
              Text(
                label,
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(color: palette.text1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
