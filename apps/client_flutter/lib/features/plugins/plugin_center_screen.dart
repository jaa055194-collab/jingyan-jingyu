import 'package:material_ui/material_ui.dart';

import 'package:jingyu_client_kit/jingyu_client_kit.dart' show PluginRuntime;
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_activation.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';
import 'plugin_activation_section.dart';
import 'plugin_controller.dart';
import 'plugin_details_screen.dart';
import 'plugin_install_sheet.dart';
import 'plugin_labels.dart';
import 'plugin_market_screen.dart';
import 'plugin_page_screen.dart';
import 'plugin_trust_section.dart';
import 'plugin_widgets.dart';

/// 插件中心初始 Tab。
enum PluginCenterTab { installed, market }

String _importTooltip(PluginController controller) {
  if (!controller.canWrite) return '状态不可读：请先修复插件状态文件，当前不会写入或覆盖';
  if (!controller.canPick) return '此设备未提供文件选择器，无法从文件安装';
  return '从文件安装…';
}

/// 插件中心：真实状态焦点 + 已安装 / 私有市场。
///
/// [controller] 为空时仍可打开页面，但显示诚实不可用状态
/// （`Key('plugin-center-unavailable')`）。
///
/// v3 版面（规格 6.1）：首屏焦点是当前需要处理的插件包（激活失败 → 市场可
/// 更新 → 未启用 → 第一个已安装包），它的状态与主行动都来自真实数据；
/// 已安装与私有市场是下方的开放列表。概览计数、诚实说明、启停/卸载回调与
/// 全部 Key 保持不变；已安装、已启用与 Agent/MCP 激活始终分开陈述。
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
    final double pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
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
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: ListView(
              padding: EdgeInsetsDirectional.fromSTEB(
                pagePad,
                JySpace.sm,
                pagePad,
                JySpace.xxl,
              ),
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
                const Divider(height: 1, thickness: 1),
                // 激活与信任状态放在安装/市场内容之后：概览、清单与操作的
                // 主路径保持原有层级，诊断与信任设置作为可滚动的第二段。
                PluginActivationSection(view: controller),
                const SizedBox(height: JySpace.md),
                const Divider(height: 1, thickness: 1),
                PluginTrustSection(view: controller),
                const SizedBox(height: JySpace.xl),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 开放的首屏焦点区：计数、诚实说明，以及当前需要处理的插件包与它的
  /// 状态驱动主行动。不用装饰性卡片；所有状态都来自 controller。
  Widget _overview(BuildContext context, PluginController controller) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final loadError = controller.loadError;
    final notice = controller.packageFileNotice;
    final target = _focusTarget(controller);
    return Column(
      key: const Key('plugin-overview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '插件概览',
          style: text.headlineSmall?.copyWith(color: palette.text1),
        ),
        const SizedBox(height: JySpace.sm),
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
        if (target != null) ...[
          const SizedBox(height: JySpace.lg),
          Divider(height: 1, thickness: 1, color: palette.hairline),
          const SizedBox(height: JySpace.lg),
          _focusBlock(context, controller, target),
        ],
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

  /// 焦点插件：名字、分开的启停/运行状态与一个状态驱动的主行动。
  Widget _focusBlock(
    BuildContext context,
    PluginController controller,
    _PluginFocusTarget target,
  ) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final bundle = target.bundle;
    final bool canWrite = controller.canWrite;
    final String subtitle;
    final Color subtitleColor;
    final String actionLabel;
    final IconData actionIcon;
    final VoidCallback? action;
    switch (target.kind) {
      case _PluginFocusKind.failure:
        subtitle = 'Agent/MCP 激活失败；详情里给出无正文原因。';
        subtitleColor = palette.danger;
        actionLabel = '查看失败原因';
        actionIcon = Icons.error_outline;
        action = () => _openPluginDetails(context, controller, bundle.bundleId);
      case _PluginFocusKind.update:
        subtitle =
            '私有市场可更新到 v${target.update!.version}；当前 v${bundle.version}。';
        subtitleColor = palette.text2;
        actionLabel = '查看市场更新';
        actionIcon = Icons.system_update_alt_outlined;
        action = () => setState(() => _tab = PluginCenterTab.market);
      case _PluginFocusKind.disabled:
        subtitle = '启用后才可能运行；启用不等于正在运行。';
        subtitleColor = palette.text2;
        actionLabel = '启用插件';
        actionIcon = Icons.play_circle_outline;
        action = canWrite ? () => _enableFocus(context, controller, bundle) : null;
      case _PluginFocusKind.runnable:
        subtitle = '运行会打开插件自己的页面。';
        subtitleColor = palette.text2;
        actionLabel = '运行页面插件';
        actionIcon = Icons.open_in_new;
        action = () => _runFocus(context, controller, bundle);
      case _PluginFocusKind.details:
        subtitle = '启用状态不代表插件已在运行。';
        subtitleColor = palette.text2;
        actionLabel = '打开详情';
        actionIcon = Icons.info_outline;
        action = () => _openPluginDetails(context, controller, bundle.bundleId);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const JyIconTile(icon: Icons.extension_outlined),
            const SizedBox(width: JySpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${bundle.name} · v${bundle.version}',
                    style: text.titleLarge?.copyWith(color: palette.text1),
                  ),
                  const SizedBox(height: JySpace.xs),
                  Wrap(
                    spacing: JySpace.sm,
                    runSpacing: JySpace.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      PluginStatusPill(
                        label: bundle.enabled ? '已启用' : '已停用',
                        emphasis: bundle.enabled,
                      ),
                      Text(
                        subtitle,
                        style: text.bodySmall?.copyWith(color: subtitleColor),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: JySpace.md),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            enabled: action != null,
            child: FilledButton.icon(
              key: const Key('plugin-focus-action'),
              onPressed: action,
              icon: Icon(actionIcon),
              label: Text(actionLabel),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _enableFocus(
    BuildContext context,
    PluginController controller,
    InstalledPluginBundle bundle,
  ) async {
    final outcome = await controller.setEnabled(bundle.bundleId, true);
    if (!context.mounted || outcome.ok) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(outcome.issue?.message ?? '操作失败')));
  }

  /// 与详情页同一条真实运行链路：prepareLaunch → PluginPageScreen。
  Future<void> _runFocus(
    BuildContext context,
    PluginController controller,
    InstalledPluginBundle bundle,
  ) async {
    final result = await controller.prepareLaunch(bundle.bundleId);
    if (!context.mounted) return;
    if (result == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('此版本未接入插件页面运行适配器')));
      return;
    }
    if (!result.ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result.failure!.message)));
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            PluginPageScreen(target: result.target!, plugins: controller),
      ),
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
        labelStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: selected ? palette.onSignalSoft : palette.text2,
        ),
        selectedColor: palette.signalSoft,
        backgroundColor: palette.raised,
        side: BorderSide(color: palette.hairline),
        shape: JyShapes.pill,
        onSelected: (_) => setState(() => _tab = tab),
      );
    }

    // 开放的一行选择，不再给 tab 单独一块板。
    return Wrap(
      spacing: JySpace.sm,
      runSpacing: JySpace.sm,
      children: [
        tab(PluginCenterTab.installed, const Key('plugin-tab-installed'), '已安装'),
        tab(PluginCenterTab.market, const Key('plugin-tab-market'), '私有市场'),
      ],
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
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法读取所选插件包：$error')));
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

/// 当前需要处理的插件包：失败 > 可更新 > 未启用 > 第一个已安装包。
class _PluginFocusTarget {
  const _PluginFocusTarget(this.bundle, this.kind, [this.update]);

  final InstalledPluginBundle bundle;
  final _PluginFocusKind kind;
  final PrivatePluginMarketEntry? update;
}

enum _PluginFocusKind { failure, update, disabled, runnable, details }

_PluginFocusTarget? _focusTarget(PluginController controller) {
  final installed = controller.installed;
  if (installed.isEmpty) return null;
  for (final bundle in installed) {
    final status = controller.activation.forBundle(bundle.bundleId);
    if (status != null &&
        (status.state == PluginActivationState.failed || status.issue != null)) {
      return _PluginFocusTarget(bundle, _PluginFocusKind.failure);
    }
  }
  for (final bundle in installed) {
    for (final entry in controller.marketEntries) {
      if (entry.bundleId.toLowerCase() == bundle.bundleId.toLowerCase() &&
          comparePluginVersions(entry.version, bundle.version) > 0) {
        return _PluginFocusTarget(bundle, _PluginFocusKind.update, entry);
      }
    }
  }
  for (final bundle in installed) {
    if (!bundle.enabled) {
      return _PluginFocusTarget(bundle, _PluginFocusKind.disabled);
    }
  }
  final first = installed.first;
  final bool runnable =
      controller.canLaunchPlugins &&
      first.entries.any(
        (entry) => entry.runtime == PluginRuntime.webview && entry.entry != null,
      );
  return _PluginFocusTarget(
    first,
    runnable ? _PluginFocusKind.runnable : _PluginFocusKind.details,
  );
}

void _openPluginDetails(
  BuildContext context,
  PluginController controller,
  String bundleId,
) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          PluginDetailsScreen(controller: controller, bundleId: bundleId),
    ),
  );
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
            child: _InstalledRow(controller: controller, bundle: installed[index]),
          ),
      ],
    );
  }
}

/// 一条已安装插件：开放行 + 发丝线，不用卡片。名称、来源、权限、入口、启停
/// 开关与详情/卸载都保持原 Key、文案和回调。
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
      child: Column(
        key: Key('plugin-row-${bundle.bundleId}'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            minTileHeight: JySpace.rowMinHeight,
            contentPadding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.xs,
              JySpace.sm,
              JySpace.xs,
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
          Divider(
            height: JySpace.lg,
            thickness: 1,
            indent: JySpace.xs,
            endIndent: JySpace.xs,
            color: palette.hairline,
          ),
        ],
      ),
    );
  }

  void _openDetails(BuildContext context) {
    _openPluginDetails(context, controller, bundle.bundleId);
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