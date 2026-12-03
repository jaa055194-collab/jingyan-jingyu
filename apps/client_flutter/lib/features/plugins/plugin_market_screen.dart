import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_install_sheet.dart';
import 'plugin_labels.dart';
import 'plugin_remote_market_pane.dart';
import 'plugin_widgets.dart';

/// 私有市场 Tab：设备本地目录，不联网、不上传。
///
/// v3 版面：说明与「加入市场」是开放工具区；市场条目是开放列表（发丝线
/// 分隔），每条只显示真实的本地条目信息，没有推荐、评分或销量。
class PluginMarketPane extends StatefulWidget {
  const PluginMarketPane({super.key, required this.controller});

  final PluginController controller;

  @override
  State<PluginMarketPane> createState() => _PluginMarketPaneState();
}

class _PluginMarketPaneState extends State<PluginMarketPane> {
  bool busy = false;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    if (controller.initializing) {
      return const Padding(
        key: Key('plugin-market-loading'),
        padding: EdgeInsets.all(JySpace.xl),
        child: Center(child: JyBusyIndicator(label: '正在加载市场状态…')),
      );
    }
    final entries = controller.marketEntries;
    final canAdd = controller.canWrite && controller.canPick;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const PluginSubheading('设备本地私有市场'),
            const SizedBox(height: JySpace.xs),
            Text(
              '市场是设备本地目录：不会联网、不会上传插件包，也没有发布者身份校验（仅 sha256 完整性）。',
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.md),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Tooltip(
                message: !controller.canWrite
                    ? '状态不可读：请先修复市场状态文件，当前不会写入'
                    : !controller.canPick
                    ? '此设备未提供文件选择器，无法加入本机插件包'
                    : '从本机选择插件包加入市场',
                child: JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  enabled: canAdd && !busy,
                  child: OutlinedButton.icon(
                    key: const Key('plugin-market-add'),
                    onPressed: canAdd && !busy ? _addToMarket : null,
                    icon: const Icon(Icons.add),
                    label: const Text('把本地插件包加入市场…'),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (!controller.canWrite)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: JyBanner(
              message: '市场状态不可读，已禁用加入市场；请先修复坏快照（不会自动覆盖原文件）。',
              messageKey: const Key('plugin-market-load-error'),
            ),
          ),
        if (busy)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: JySpace.sm),
            child: JyBusyIndicator(label: '正在处理市场操作', linear: true),
          ),
        if (entries.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: JySpace.xl),
            child: StatusPanel(
              icon: Icons.inventory_2_outlined,
              title: '市场还是空的。',
              titleKey: const Key('plugin-market-empty'),
              detail:
                  '把本机的 .jingyu-plugin 插件包加入这里后，可离线安装或更新；'
                  '市场目录位于应用数据目录下，不访问公共商店。',
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < entries.length; index++)
                  JyEntrance(
                    key: ValueKey(
                      'plugin-market-entrance-${entries[index].bundleId}',
                    ),
                    index: index,
                    child: _MarketRow(
                      controller: controller,
                      entry: entries[index],
                      onInstall: busy ? null : _installFromMarket,
                      onRemove: busy ? null : _removeFromMarket,
                    ),
                  ),
              ],
            ),
          ),
        PluginRemoteMarketPane(controller: controller),
      ],
    );
  }

  Future<void> _addToMarket() async {
    final controller = widget.controller;
    if (!controller.canWrite || !controller.canPick) return;
    PickedPluginPackage? picked;
    try {
      picked = await controller.pickPackage();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法读取所选插件包：$error')));
      }
      return;
    }
    if (!mounted || picked == null) return;
    final package = picked;
    final preview = controller.market.previewPackage(package.bytes);
    if (!preview.ok || preview.bundle == null) {
      final messages = preview.issues.map((issue) => issue.message).join('；');
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('插件包校验未通过，未加入市场：$messages')));
      return;
    }
    final bundle = preview.bundle!;
    final dependencyIssues = preview.issues
        .where((issue) => issue.code == PluginLoadIssueCode.dependencyUnmet)
        .toList();
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('把插件包加入私有市场'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${bundle.name} · v${bundle.version}'),
              const SizedBox(height: JySpace.xs),
              Text('插件包 id：${bundle.id}'),
              Text('大小：${formatPluginBytes(package.sizeBytes)}'),
              Text('权限：${preview.permissions.length} 项'),
              if (dependencyIssues.isNotEmpty) ...[
                const SizedBox(height: JySpace.sm),
                JyBanner(
                  kind: JyBannerKind.info,
                  message:
                      '依赖尚未满足（可先加入市场，安装前需补齐）：'
                      '${dependencyIssues.map((issue) => issue.message).join('；')}',
                  messageKey: const Key('plugin-market-add-dependency-note'),
                ),
              ],
              const SizedBox(height: JySpace.sm),
              const Text('只保存到本机私有市场目录，不会安装、不会上传、不会联网。'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('plugin-market-add-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('加入市场'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => busy = true);
    final outcome = await controller.addToMarket(package.bytes);
    if (!mounted) return;
    setState(() => busy = false);
    if (outcome.ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已加入私有市场：${outcome.entry!.name}')));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(outcome.issue?.message ?? '加入市场失败')),
      );
    }
  }

  Future<void> _installFromMarket(PrivatePluginMarketEntry entry) async {
    final controller = widget.controller;
    setState(() => busy = true);
    Uint8List? bytes;
    try {
      bytes = await controller.readMarketPackage(entry);
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (!mounted) return;
    if (bytes == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('市场包文件缺失或不可读取，无法安装。')));
      return;
    }
    final preview = controller.preview(bytes);
    if (preview.sha256Hex != entry.sha256Hex) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('市场包文件 sha256 与市场条目不一致，已拒绝安装。')),
      );
      return;
    }
    final installed = await showPluginInstallSheet(
      context: context,
      controller: controller,
      package: PickedPluginPackage(name: entry.packageFileName, bytes: bytes),
      preview: preview,
      source: PluginInstallSource.market,
    );
    if (!mounted || installed != true) return;
    final name = preview.bundle?.bundle.name ?? entry.name;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已从私有市场安装：$name（本地安装完成，运行适配器接入前不会运行）')),
    );
  }

  Future<void> _removeFromMarket(PrivatePluginMarketEntry entry) async {
    final confirmed = await showJyDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('从市场移出'),
        content: Text(
          '确定把「${entry.name}」v${entry.version} 从私有市场移出吗？'
          '不会卸载已安装的插件，只删除市场中的本地包副本与条目。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('plugin-market-remove-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('移出市场'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => busy = true);
    final outcome = await widget.controller.removeFromMarket(entry.sha256Hex);
    if (!mounted) return;
    setState(() => busy = false);
    if (outcome.ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已从市场移出：${entry.name}')));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(outcome.issue?.message ?? '移出市场失败')),
      );
    }
  }
}

/// 一条真实的市场条目：开放行 + 发丝线，发布者、权限、大小与 sha256 都是
/// 本地目录里的真实字段；安装/更新/移出保持原 Key 与按钮类型。
class _MarketRow extends StatelessWidget {
  const _MarketRow({
    required this.controller,
    required this.entry,
    required this.onInstall,
    required this.onRemove,
  });

  final PluginController controller;
  final PrivatePluginMarketEntry entry;
  final Future<void> Function(PrivatePluginMarketEntry entry)? onInstall;
  final Future<void> Function(PrivatePluginMarketEntry entry)? onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final installed = controller.installedBundle(entry.bundleId);
    final comparison = installed == null
        ? 1
        : comparePluginVersions(entry.version, installed.version);
    final canInstall = comparison > 0;
    final actionLabel = installed == null
        ? '安装'
        : canInstall
        ? '更新'
        : '已安装';
    final statusLabel = installed == null
        ? '可安装'
        : canInstall
        ? '可更新'
        : '已安装';
    return Column(
      key: Key('market-row-${entry.bundleId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            JySpace.xs,
            JySpace.md,
            JySpace.xs,
            JySpace.sm,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const JyIconTile(icon: Icons.storefront_outlined),
                  const SizedBox(width: JySpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                '${entry.name} · v${entry.version}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: text.titleMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                            ),
                            const SizedBox(width: JySpace.sm),
                            PluginStatusPill(
                              label: statusLabel,
                              emphasis: canInstall,
                            ),
                          ],
                        ),
                        Text(
                          entry.publisher == null || entry.publisher!.isEmpty
                              ? '发布者：未提供'
                              : '发布者：${entry.publisher}',
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                        if (entry.description != null &&
                            entry.description!.isNotEmpty)
                          Text(
                            entry.description!,
                            style: text.bodyMedium?.copyWith(
                              color: palette.text2,
                            ),
                          ),
                        Text(
                          '权限 ${entry.permissions.length} 项 · 平台 '
                          '${entry.platforms.isEmpty ? '未声明' : entry.platforms.join('/')} · '
                          '${formatPluginBytes(entry.sizeBytes)}',
                          style: text.bodySmall?.copyWith(color: palette.text3),
                        ),
                        Text(
                          'sha256：${entry.sha256Hex.substring(0, 12)}…',
                          style: text.bodySmall?.copyWith(
                            color: palette.text3,
                            fontFeatures: JyTypography.tabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
              OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: JySpace.sm,
                overflowSpacing: JySpace.sm,
                children: [
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    child: TextButton(
                      key: Key('market-remove-${entry.bundleId}'),
                      onPressed: onRemove == null ? null : () => onRemove!(entry),
                      child: const Text('移出市场'),
                    ),
                  ),
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    enabled: canInstall && onInstall != null,
                    child: FilledButton(
                      key: Key('market-install-${entry.bundleId}'),
                      onPressed: canInstall && onInstall != null
                          ? () => onInstall!(entry)
                          : null,
                      child: Text(actionLabel),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Divider(
          height: 1,
          thickness: 1,
          indent: JySpace.xs,
          endIndent: JySpace.xs,
          color: palette.hairline,
        ),
      ],
    );
  }
}