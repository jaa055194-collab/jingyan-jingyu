import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// The 3D street section of the world page: what the street shows, where it
/// runs so far, and the button that opens it.
///
/// WorldScreen mounts it once and keeps the page layout; the street content
/// stays in this widget. It is an open section (no card) so the page keeps its
/// flat v3 layout; the title is the section title.
class Street3DEntry extends StatelessWidget {
  const Street3DEntry({
    super.key,
    this.onOpen,
    this.enabled = true,
    this.prominent = true,
  });

  /// Opens the 3D street page; without it the section shows no button.
  final VoidCallback? onOpen;

  /// Whether the button can be pressed: the street reads the signed-in
  /// account's data from the host.
  final bool enabled;

  /// Whether the open button is the page's strongest action. The world page
  /// keeps it filled only once the optional setup is done; while the setup
  /// action is the page's main action this button stays outlined.
  final bool prominent;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    final open = onOpen;
    final Widget? button = open == null
        ? null
        : prominent
        ? FilledButton.icon(
            key: const Key('world-open-street3d'),
            onPressed: enabled ? open : null,
            icon: const Icon(Icons.location_city_outlined),
            label: const Text('打开 3D 街区'),
          )
        : OutlinedButton.icon(
            key: const Key('world-open-street3d'),
            onPressed: enabled ? open : null,
            icon: const Icon(Icons.location_city_outlined),
            label: const Text('打开 3D 街区'),
          );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Semantics(
          container: true,
          header: true,
          child: Text(
            '3D 街区',
            style: text.titleLarge?.copyWith(color: palette.text1),
          ),
        ),
        const SizedBox(height: JySpace.md),
        Text(
          '在独立页面里查看自己、自己的 AI 和好友的别墅，居民按宿主读到的位置走动。'
          '目前只有 Android 端接入（WebView + feiyu-room-template 的 Three.js），Windows 端的 WebView2 宿主尚未接入；真机（骁龙888，目标稳定30–60fps）测试单独验收。',
          style: text.bodyMedium?.copyWith(color: palette.text2),
        ),
        if (button != null) ...<Widget>[
          const SizedBox(height: JySpace.lg),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              enabled: enabled,
              child: button,
            ),
          ),
        ],
      ],
    );
  }
}
