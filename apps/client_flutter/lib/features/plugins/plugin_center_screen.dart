import 'package:material_ui/material_ui.dart';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';
import 'plugin_activation_section.dart';
import 'plugin_controller.dart';
import 'plugin_details_screen.dart';
import 'plugin_install_sheet.dart';
import 'plugin_labels.dart';
import 'plugin_market_screen.dart';
import 'plugin_trust_section.dart';

/// 插件中心初始 Tab。
enum PluginCenterTab { installed, market }

String _importTooltip(PluginController controller) {
  if (!controller.canWrite) return '状态不可读：请先修复插件状态文件，当前不会写入或覆盖';
  if (!controller.canPick) return '此设备未提供文件选择器，无法从文件安装';
  return '从文件安装…';
}

/// 插件中心：概览 + 已安装 / 私有市场。
///
/// [controller] 为空时仍可打开页面，但显示诚实不可用状态
/// （`Key('plugin-center-unavailable')`）。
class PluginCenterScreen extends StatefulWidget {
  const PluginCenterScreen({
    super.key,
    this.controller,
    this.initialTab = PluginCenterTab.installed,
  });

  final PluginController? controller;
  final PluginCenterTab initialTab;

  @override
  State<PluginCenterScreen> createState() => _PluginCenterScreenState();
}

class _PluginCenterScreenState extends State<PluginCenterScreen> {
  late PluginCenterTab _tab;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    final controller = widget.controller;
    if (controller != null && !controller.ready) {
      // 惰性 getter 已触发；这里兜底保证直接构造 controller 的测试也会初始化。
      controller.initialize();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    if (controller == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('插件中心')),
        body: const StatusPanel(
          icon: Icons.extension_off_outlined,
          tone: StatusTone.offline,
          title: '插件功能在此版本不可用：本地插件目录尚未初始化。',
          titleKey: Key('plugin-center-unavailable'),
        ),
      );
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('插件中心'),
          actions: [
            IconButton(
              key: const Key('plugin-import'),
              tooltip: _importTooltip(controller),
              onPressed: controller.canWrite && controller.canPick
                  ? () => _importPackage(context, controller)
                  : null,
              icon: const Icon(Icons.file_open_outlined),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(JySpace.lg),
          children: [
            _overview(context, controller),
            const SizedBox(height: JySpace.md),
            _tabBar(context),
            const SizedBox(height: JySpace.md),
            JySwitcher(
              child: KeyedSubtree(
                key: ValueKey(_tab),
                child: _tab == PluginCenterTab.installed
                    ? _InstalledPane(
                        controller: controller,
                        onImport: () => _importPackage(context, controller),
                      )
                    : PluginMarketPane(controller: controller),
              ),
            ),
            const SizedBox(height: JySpace.xl),
            // 激活与信任状态放在安装/市场内容之后：概览、清单与操作的
            // 主路径保持原有层级，诊断与信任设置作为可滚动的第二段。
            PluginActivationSection(view: controller),
            const SizedBox(height: JySpace.md),
            PluginTrustSection(view: controller),
            const SizedBox(height: JySpace.xl),
          ],
        ),
      ),
    );
  }

  Widget _overview(BuildContext context, PluginController controller) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final loadError = controller.loadError;
    final notice = controller.packageFileNotice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const JySectionHeader(title: '插件概览'),
        JySlab(
          key: const Key('plugin-overview'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: JySpace.xl,
                runSpacing: JySpace.sm,
                children: [
                  Text(
                    '已安装 ${controller.installed.length}',
                    key: const Key('plugin-overview-installed'),
                    style: text.titleMedium?.copyWith(
                      color: palette.text1,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                  Text(
                    '已启用 ${controller.installed.where((bundle) => bundle.enabled).length}',
                    key: const Key('plugin-overview-enabled'),
                    style: text.titleMedium?.copyWith(
                      color: palette.text1,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                  Text(
                    '市场条目 ${controller.marketEntries.length}',
                    key: const Key('plugin-overview-market'),
                    style: text.titleMedium?.copyWith(
                      color: palette.text1,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
              Text(
                controller.canLaunchPlugins
                    ? '插件在设备本地管理；Android 已支持 WebView 页面、'
                          '受限宿主 slot、配置表单，以及启用后的 Agent/MCP 激活。'
                          '模型适配器暂不调用插件工具。'
                    : '插件在设备本地管理；当前平台尚未接入运行适配器，'
                          '启用状态不代表插件已在运行。',
                key: const Key('plugin-honest-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ],
          ),
        ),
        if (notice != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: JyBanner(message: notice, kind: JyBannerKind.info),
          ),
        if (loadError != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: JyBanner(
              message: '状态不可读：$loadError',
              messageKey: const Key('plugin-load-error'),
            ),
          ),
      ],
    );
  }

  Widget _tabBar(BuildContext context) {
    final palette = JyPalette.of(context);
    Widget tab(PluginCenterTab tab, Key key, String label) {
      final selected = _tab == tab;
      return ChoiceChip(
        key: key,
        showCheckmark: false,
        selected: selected,
        label: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.xs),
          child: Text(label),
        ),
        labelStyle: Theme.of(context).textTheme.labelLarge
            ?.copyWith(color: selected ? palette.onSignalSoft : palette.text2),
        selectedColor: palette.signalSoft,
        backgroundColor: palette.raised,
        side: BorderSide(color: palette.hairline),
        shape: JyShapes.pill,
        onSelected: (_) => setState(() => _tab = tab),
      );
    }

    return JySlab(
      padding: const EdgeInsets.all(JySpace.xs),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          tab(
            PluginCenterTab.installed,
            const Key('plugin-tab-installed'),
            '已安装',
          ),
          const SizedBox(width: JySpace.sm),
          tab(PluginCenterTab.market, const Key('plugin-tab-market'), '私有市场'),
        ],
      ),
    );
  }

  Future<void> _importPackage(
    BuildContext context,
    PluginController controller,
  ) async {
    if (!controller.canWrite || !controller.canPick) return;
    PickedPluginPackage? picked;
    try {
      picked = await controller.pickPackage();
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法读取所选插件包：$error')));
      }
      return;
    }
    if (!context.mounted || picked == null) return;
    final preview = controller.preview(picked.bytes);
    final name = preview.bundle?.bundle.name ?? picked.name;
    final installed = await showPluginInstallSheet(
      context: context,
      controller: controller,
      package: picked,
      preview: preview,
      source: PluginInstallSource.imported,
    );
    if (!context.mounted || installed != true) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          controller.canLaunchPlugins
              ? '已保存插件：$name（可在详情页启用后运行 WebView 页面）'
              : '已保存插件：$name（本地安装完成，当前平台尚未接入运行适配器）',
        ),
      ),
    );
  }
}

class _InstalledPane extends StatelessWidget {
  const _InstalledPane({required this.controller, required this.onImport});

  final PluginController controller;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    if (controller.initializing) {
      return const Padding(
        key: Key('plugin-loading'),
        padding: EdgeInsets.all(JySpace.xl),
        child: Center(child: JyBusyIndicator(label: '正在加载插件状态…')),
      );
    }
    final installed = controller.installed;
    if (installed.isEmpty) {
      final canImport = controller.canWrite && controller.canPick;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: JySpace.xl),
        child: StatusPanel(
          icon: Icons.extension_off_outlined,
          title: '还没有安装插件。',
          titleKey: const Key('plugin-installed-empty'),
          detail:
              '从本机选择 .jingyu-plugin 插件包，校验并预览后再确认安装。'
              '${controller.canLaunchPlugins ? '安装后可运行 WebView 页面插件。' : '当前平台尚未接入运行适配器。'}',
          action: Tooltip(
            message: _importTooltip(controller),
            child: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              enabled: canImport,
              child: FilledButton.icon(
                key: const Key('plugin-installed-empty-import'),
                onPressed: canImport ? onImport : null,
                icon: const Icon(Icons.file_open_outlined),
                label: const Text('从文件安装插件包…'),
              ),
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < installed.length; index++)
          JyEntrance(
            key: ValueKey('plugin-row-entrance-${installed[index].bundleId}'),
            index: index,
            child: Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: _InstalledRow(
                controller: controller,
                bundle: installed[index],
              ),
            ),
          ),
      ],
    );
  }
}

class _InstalledRow extends StatelessWidget {
  const _InstalledRow({required this.controller, required this.bundle});

  final PluginController controller;
  final InstalledPluginBundle bundle;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final permissionCount = bundle.entries
        .expand((entry) => entry.permissions)
        .toSet()
        .length;
    return JyPressable(
      borderRadius: BorderRadius.circular(JyRadius.lg),
      onTap: () => _openDetails(context),
      child: JySlab(
        key: Key('plugin-row-${bundle.bundleId}'),
        padding: EdgeInsets.zero,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              minTileHeight: JySpace.rowMinHeight,
              contentPadding: const EdgeInsetsDirectional.fromSTEB(
                JySpace.lg,
                JySpace.sm,
                JySpace.md,
                JySpace.xs,
              ),
              leading: const JyIconTile(icon: Icons.extension_outlined),
              title: Row(
                children: [
                  Flexible(
                    child: Text(
                      bundle.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.titleMedium?.copyWith(color: palette.text1),
                    ),
                  ),
                  const SizedBox(width: JySpace.sm),
                  Text(
                    'v${bundle.version}',
                    style: text.labelSmall?.copyWith(
                      color: palette.text3,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                ],
              ),
              subtitle: Text(
                '${bundle.bundleId}\n'
                '${pluginInstallSourceLabel(bundle.source)} · 权限 $permissionCount · '
                '入口 ${bundle.entries.length}',
                style: text.bodySmall?.copyWith(color: palette.text2),
              ),
              isThreeLine: true,
              onTap: () => _openDetails(context),
              trailing: Switch(
                key: Key('plugin-toggle-${bundle.bundleId}'),
                value: bundle.enabled,
                onChanged: (value) => _toggle(context, value),
              ),
            ),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: JySpace.sm,
              overflowSpacing: JySpace.sm,
              children: [
                JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: TextButton.icon(
                    key: Key('plugin-details-${bundle.bundleId}'),
                    onPressed: () => _openDetails(context),
                    icon: const Icon(Icons.info_outline, size: 18),
                    label: const Text('详情'),
                  ),
                ),
                JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: TextButton.icon(
                    key: Key('plugin-uninstall-${bundle.bundleId}'),
                    onPressed: () => _uninstall(context),
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('卸载'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: JySpace.xs),
          ],
        ),
      ),
    );
  }

  void _openDetails(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PluginDetailsScreen(
          controller: controller,
          bundleId: bundle.bundleId,
        ),
      ),
    );
  }

  Future<void> _toggle(BuildContext context, bool enabled) async {
    final outcome = await controller.setEnabled(bundle.bundleId, enabled);
    if (!context.mounted || outcome.ok) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(outcome.issue?.message ?? '操作失败')));
  }

  Future<void> _uninstall(BuildContext context) async {
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('卸载插件'),
        content: Text(
          '确定卸载「${bundle.name}」v${bundle.version} 吗？'
          '若其它已启用插件依赖它，管理器会拒绝卸载。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('plugin-uninstall-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认卸载'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final outcome = await controller.uninstall(bundle.bundleId);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          outcome.ok ? '已卸载：${bundle.name}' : outcome.issue?.message ?? '卸载失败',
        ),
      ),
    );
  }
}
