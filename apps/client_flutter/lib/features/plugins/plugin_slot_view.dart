import 'package:material_ui/material_ui.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_page_screen.dart';
import 'plugin_runtime_controller.dart';

/// Render one host-owned slot. Plugins supply only registration data; every
/// visible control and WebView is created here by the host.
class PluginSlotView extends StatelessWidget {
  const PluginSlotView({
    super.key,
    required this.controller,
    required this.slot,
  });

  final PluginController controller;
  final String slot;

  bool get _inline =>
      slot == 'conversation.composer.dock' || slot == 'shell.overlay';

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final contributions = controller.slots.contributionsFor(slot);
      if (contributions.isEmpty) return const SizedBox.shrink();
      final children = <Widget>[
        for (final registration in contributions)
          _inline && registration.kind == PluginSlotRegistry.webviewKind
              ? _EmbeddedSlot(
                  key: ObjectKey(registration),
                  controller: controller,
                  registration: registration,
                  slot: slot,
                )
              : _Launcher(
                  controller: controller,
                  registration: registration,
                  slot: slot,
                ),
      ];
      if (slot == 'conversation.composer.actions') {
        return Row(mainAxisSize: MainAxisSize.min, children: children);
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    },
  );
}

String _label(PluginSlotRegistration registration) =>
    registration.title ??
    registration.props['label'] as String? ??
    registration.pluginId;

Future<void> _open(
  BuildContext context,
  PluginController controller,
  PluginSlotRegistration registration,
) async {
  final runtime = controller.runtime;
  if (runtime == null) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('当前平台未接入插件页面运行适配器')));
    return;
  }
  final result = await runtime.prepareSlot(registration);
  if (!context.mounted) return;
  if (!result.ok) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.failure?.message ?? '插件页面无法打开')),
    );
    return;
  }
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          PluginPageScreen(target: result.target!, plugins: controller),
    ),
  );
}

class _Launcher extends StatelessWidget {
  const _Launcher({
    required this.controller,
    required this.registration,
    required this.slot,
  });

  final PluginController controller;
  final PluginSlotRegistration registration;
  final String slot;

  @override
  Widget build(BuildContext context) {
    final label = _label(registration);
    final key = Key(
      'plugin-slot-open-${registration.pluginId}-${registration.handle}',
    );
    if (slot == 'conversation.composer.actions') {
      return IconButton(
        key: key,
        tooltip: label,
        onPressed: () => _open(context, controller, registration),
        icon: const Icon(Icons.extension_outlined),
      );
    }
    if (slot == 'settings.section' || slot == 'shell.sidebar.entry') {
      return ListTile(
        key: key,
        contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
        leading: const JyIconTile(icon: Icons.extension_outlined),
        title: Text(label),
        subtitle: Text(
          registration.kind == PluginSlotRegistry.hostKind
              ? '宿主组件 · 不执行任意宿主代码'
              : '受限 WebView · ${registration.entryUrl}',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _open(context, controller, registration),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(JySpace.xs),
      child: OutlinedButton.icon(
        key: key,
        onPressed: () => _open(context, controller, registration),
        icon: const Icon(Icons.extension_outlined),
        label: Text(label),
      ),
    );
  }
}

class _EmbeddedSlot extends StatefulWidget {
  const _EmbeddedSlot({
    super.key,
    required this.controller,
    required this.registration,
    required this.slot,
  });

  final PluginController controller;
  final PluginSlotRegistration registration;
  final String slot;

  @override
  State<_EmbeddedSlot> createState() => _EmbeddedSlotState();
}

class _EmbeddedSlotState extends State<_EmbeddedSlot> {
  Future<PluginLaunchResult>? _future;

  @override
  void initState() {
    super.initState();
    _future = widget.controller.runtime?.prepareSlot(widget.registration);
  }

  @override
  Widget build(BuildContext context) {
    final future = _future;
    return SizedBox(
      key: Key(
        widget.slot == 'conversation.composer.dock'
            ? 'plugin-slot-dock'
            : 'plugin-slot-overlay',
      ),
      height: 280,
      child: JySlab(
        padding: EdgeInsets.zero,
        tone: JyTone.overlay,
        child: future == null
            ? const Center(child: Text('当前平台未接入插件页面运行适配器'))
            : FutureBuilder<PluginLaunchResult>(
                future: future,
                builder: (context, snapshot) {
                  final result = snapshot.data;
                  if (result == null) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (!result.ok) {
                    return JyBanner(
                      message: result.failure?.message ?? '插件 slot 加载失败',
                    );
                  }
                  return PluginPageScreen(
                    target: result.target!,
                    plugins: widget.controller,
                    embedded: true,
                    onClose: () {
                      widget.controller.slots.unregister(
                        pluginId: widget.registration.pluginId,
                        handle: widget.registration.handle,
                      );
                    },
                  );
                },
              ),
      ),
    );
  }
}
