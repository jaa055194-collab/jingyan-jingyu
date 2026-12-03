import 'package:material_ui/material_ui.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../app/status_panel.dart';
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
    _future = _prepare();
  }

  Future<PluginLaunchResult>? _prepare() =>
      widget.controller.runtime?.prepareSlot(widget.registration);

  void _retry() {
    setState(() => _future = _prepare());
  }

  @override
  Widget build(BuildContext context) {
    final future = _future;
    // 固定高度：加载前预留空间，加载成功/失败都不顶跳宿主页面。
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
            // 未接入运行适配器：静态状态，不伪造插件页面。
            ? const StatusPanel(
                icon: Icons.devices_other_outlined,
                tone: StatusTone.offline,
                title: '当前平台未接入插件页面运行适配器',
                titleKey: Key('plugin-slot-unavailable'),
                detail: '此插槽需要 Android 页面运行适配器；宿主不伪造页面内容。',
              )
            : FutureBuilder<PluginLaunchResult>(
                future: future,
                builder: (context, snapshot) {
                  // 启动抛错与返回 failure 都给出静态失败态，不能一直转圈。
                  if (snapshot.hasError) {
                    return StatusPanel(
                      icon: Icons.error_outline_rounded,
                      tone: StatusTone.error,
                      title: '插件页面无法打开',
                      titleKey: const Key('plugin-slot-error'),
                      detail: '${snapshot.error}',
                      action: OutlinedButton(
                        key: const Key('plugin-slot-retry'),
                        onPressed: _retry,
                        child: const Text('重试打开'),
                      ),
                    );
                  }
                  final result = snapshot.data;
                  if (result == null) {
                    // 真实启动进行中：只有真实等待才有进度。
                    return const Center(
                      child: JyBusyIndicator(label: '正在打开插件页面'),
                    );
                  }
                  if (!result.ok) {
                    return StatusPanel(
                      icon: Icons.error_outline_rounded,
                      tone: StatusTone.error,
                      title: '插件页面无法打开',
                      titleKey: const Key('plugin-slot-error'),
                      detail: result.failure?.message ?? '插件 slot 加载失败',
                      action: OutlinedButton(
                        key: const Key('plugin-slot-retry'),
                        onPressed: _retry,
                        child: const Text('重试打开'),
                      ),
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
