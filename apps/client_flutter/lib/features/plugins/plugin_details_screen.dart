import 'package:material_ui/material_ui.dart';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';
import 'plugin_activation_section.dart';
import 'plugin_config_screen.dart';
import 'plugin_controller.dart';
import 'plugin_labels.dart';
import 'plugin_page_screen.dart';
import 'plugin_permissions.dart';
import 'plugin_widgets.dart';

/// 插件详情：版本、来源、安装时间、整包摘要、权限、入口、依赖与启停/卸载。
///
/// v3 版面（规格 6.1）：顶部是这个插件包的开放焦点区（名字、版本、状态），
/// 下面按真实分区用发丝线组织安装信息、权限组、入口与依赖；操作行保持在
/// 页面底部，主行动随真实状态变化（可运行则「运行页面插件」，未启用则
/// 「启用插件」，已启用不可运行则「停用插件」），配置与卸载是次级行动。
class PluginDetailsScreen extends StatefulWidget {
  const PluginDetailsScreen({
    super.key,
    required this.controller,
    required this.bundleId,
  });

  final PluginController controller;
  final String bundleId;

  @override
  State<PluginDetailsScreen> createState() => _PluginDetailsScreenState();
}

class _PluginDetailsScreenState extends State<PluginDetailsScreen> {
  String? _packageFileSha;
  Future<bool>? _hasPackageFileFuture;

  /// 缓存 `hasPackageFile` future：启停等重建不会重置 FutureBuilder，
  /// 避免已保存的包摘要闪成“缺失”；sha256 变化才重新查询。
  Future<bool> _hasPackageFile(String sha256Hex) {
    if (_packageFileSha != sha256Hex || _hasPackageFileFuture == null) {
      _packageFileSha = sha256Hex;
      _hasPackageFileFuture = widget.controller.hasPackageFile(sha256Hex);
    }
    return _hasPackageFileFuture!;
  }

  @override
  void didUpdateWidget(covariant PluginDetailsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bundleId != widget.bundleId ||
        !identical(oldWidget.controller, widget.controller)) {
      _packageFileSha = null;
      _hasPackageFileFuture = null;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final bundle = widget.controller.installedBundle(widget.bundleId);
      return Scaffold(
        appBar: AppBar(title: const Text('插件详情')),
        body: bundle == null
            ? const StatusPanel(
                icon: Icons.extension_off_outlined,
                tone: StatusTone.offline,
                title: '插件未安装或已被卸载。',
                titleKey: Key('plugin-details-missing'),
              )
            : _body(context, bundle),
      );
    },
  );

  Widget _body(BuildContext context, InstalledPluginBundle bundle) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final double pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: ListView(
          key: const Key('plugin-details-list'),
          padding: EdgeInsetsDirectional.fromSTEB(
            pagePad,
            JySpace.lg,
            pagePad,
            JySpace.xxl,
          ),
          children: [
            // 开放焦点区：插件包本身 + 启停状态；不包卡片。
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
                        bundle.name,
                        style: text.titleLarge?.copyWith(color: palette.text1),
                      ),
                      Text(
                        'v${bundle.version} · ${bundle.bundleId}',
                        style: text.bodySmall?.copyWith(
                          color: palette.text2,
                          fontFeatures: JyTypography.tabularFigures,
                        ),
                      ),
                    ],
                  ),
                ),
                PluginStatusPill(
                  key: const Key('plugin-details-state'),
                  label: bundle.enabled ? '已启用' : '已停用',
                  emphasis: bundle.enabled,
                ),
              ],
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              bundle.enabled ? '启用状态不代表插件已在运行。' : '启用后才可能运行。',
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.md),
            Divider(height: 1, thickness: 1, color: palette.hairline),
            const JySectionHeader(title: '安装信息'),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PluginFactRow(
                  label: '安装来源',
                  value: pluginInstallSourceLabel(bundle.source),
                ),
                PluginFactRow(
                  label: '安装时间',
                  value: formatPluginDateTime(bundle.installedAt),
                ),
                PluginFactRow(
                  label: '整包 sha256',
                  value:
                      '${bundle.sha256Hex.substring(0, 12)}…（完整值仅用于完整性比对）',
                ),
                FutureBuilder<bool>(
                  future: _hasPackageFile(bundle.sha256Hex),
                  builder: (context, snapshot) {
                    final hasFile = snapshot.data == true;
                    return Padding(
                      padding: const EdgeInsets.only(top: JySpace.sm),
                      child: JyBanner(
                        kind: hasFile ? JyBannerKind.info : JyBannerKind.error,
                        message: hasFile
                            ? '插件包文件已保存到本机（运行适配器接入后仍需另行启用）。'
                            : '插件包文件缺失：当前只有安装元数据。',
                        messageKey: const Key('plugin-package-file-status'),
                      ),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            Divider(height: 1, thickness: 1, color: palette.hairline),
            JySectionHeader(title: '权限（${bundle.grantedPermissions.length}）'),
            if (bundle.grantedPermissions.isEmpty)
              Text(
                '此插件未声明额外权限。',
                style: text.bodyMedium?.copyWith(color: palette.text2),
              )
            else
              for (final risk in const [
                PluginPermissionRisk.high,
                PluginPermissionRisk.medium,
                PluginPermissionRisk.low,
              ])
                if (bundle.grantedPermissions.any(
                  (scope) => pluginPermissionInfo(scope).risk == risk,
                )) ...[
                  PluginSubheading('${pluginPermissionRiskLabel(risk)}权限'),
                  const SizedBox(height: JySpace.xs),
                  // 权限组是一块真实的分组表面；内容按风险逐条列出。
                  JySlab(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final scope
                            in sortedPluginPermissions(bundle.grantedPermissions)
                                .where(
                                  (scope) =>
                                      pluginPermissionInfo(scope).risk == risk,
                                ))
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: JySpace.xs,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  pluginPermissionInfo(scope).label,
                                  style: text.bodyMedium?.copyWith(
                                    color: palette.text1,
                                  ),
                                ),
                                Text(
                                  '${pluginPermissionInfo(scope).description}（$scope）',
                                  style: text.bodySmall?.copyWith(
                                    color: palette.text2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: JySpace.sm),
                ],
            Divider(height: 1, thickness: 1, color: palette.hairline),
            const JySectionHeader(title: '插件行与入口'),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                PluginSubheading('插件行（${bundle.entries.length}）'),
                for (final entry in bundle.entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${entry.id} · ${pluginRuntimeLabel(entry.runtime)}',
                          style: text.bodyMedium?.copyWith(color: palette.text1),
                        ),
                        Text(
                          entry.entry == null ? '无代码入口（声明式）' : '入口：${entry.entry}',
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                        if (entry.slots.isNotEmpty)
                          Text(
                            '插槽：${entry.slots.join('、')}',
                            style: text.bodySmall?.copyWith(color: palette.text3),
                          ),
                        Text(
                          '网络策略：${entry.network == 'deny' ? '禁网' : '仅经宿主网关'}'
                          '${entry.configSchema == null ? '' : ' · 可编辑配置'}',
                          style: text.bodySmall?.copyWith(color: palette.text3),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            PluginActivationSection(
              view: widget.controller,
              bundleId: bundle.bundleId,
            ),
            const SizedBox(height: JySpace.md),
            Divider(height: 1, thickness: 1, color: palette.hairline),
            const JySectionHeader(title: '依赖'),
            bundle.dependencies.isEmpty
                ? Text(
                    '未声明依赖。',
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final dependency in bundle.dependencies)
                        Text(
                          '${dependency.id} ${dependency.raw}',
                          style: text.bodyMedium?.copyWith(color: palette.text1),
                        ),
                    ],
                  ),
            const SizedBox(height: JySpace.xl),
            OverflowBar(
              alignment: MainAxisAlignment.start,
              spacing: JySpace.md,
              overflowSpacing: JySpace.sm,
              children: [
                if (bundle.entries.any((entry) => entry.configSchema != null))
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    child: OutlinedButton.icon(
                      key: Key('plugin-details-config-${bundle.bundleId}'),
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => PluginConfigScreen(
                            controller: widget.controller,
                            bundleId: bundle.bundleId,
                          ),
                        ),
                      ),
                      icon: const Icon(Icons.tune_outlined),
                      label: const Text('插件配置'),
                    ),
                  ),
                if (bundle.enabled && widget.controller.canLaunchPlugins)
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    child: FilledButton.icon(
                      key: Key('plugin-details-run-${bundle.bundleId}'),
                      onPressed: () => _launch(context, bundle),
                      icon: const Icon(Icons.open_in_new),
                      label: const Text('运行页面插件'),
                    ),
                  ),
                JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: bundle.enabled && widget.controller.canLaunchPlugins
                      ? OutlinedButton.icon(
                          key: Key('plugin-details-toggle-${bundle.bundleId}'),
                          onPressed: () => _toggle(context, bundle),
                          icon: const Icon(Icons.pause_circle_outline),
                          label: const Text('停用插件'),
                        )
                      : FilledButton.icon(
                          key: Key('plugin-details-toggle-${bundle.bundleId}'),
                          onPressed: () => _toggle(context, bundle),
                          icon: Icon(
                            bundle.enabled
                                ? Icons.pause_circle_outline
                                : Icons.play_circle_outline,
                          ),
                          label: Text(bundle.enabled ? '停用插件' : '启用插件'),
                        ),
                ),
                JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: OutlinedButton.icon(
                    key: Key('plugin-details-uninstall-${bundle.bundleId}'),
                    onPressed: () => _uninstall(context, bundle),
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('卸载插件'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: JySpace.md),
            Text(
              '说明：Android 已接入 WebView 页面插件运行；启用后可在本页运行页面。'
              '已声明的配置可在此生成表单并保存；启用后本页显示 Agent/MCP 激活状态。'
              'Dart 运行行只支持宿主编译期预注册的受信任工厂，模型适配器暂不调用插件工具；'
              'Windows 页面适配仍未接入。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _launch(
    BuildContext context,
    InstalledPluginBundle bundle,
  ) async {
    final result = await widget.controller.prepareLaunch(bundle.bundleId);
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
        builder: (_) => PluginPageScreen(
          target: result.target!,
          plugins: widget.controller,
        ),
      ),
    );
  }

  Future<void> _toggle(
    BuildContext context,
    InstalledPluginBundle bundle,
  ) async {
    final outcome = await widget.controller.setEnabled(
      bundle.bundleId,
      !bundle.enabled,
    );
    if (!context.mounted) return;
    if (!outcome.ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(outcome.issue?.message ?? '操作失败')));
    }
  }

  Future<void> _uninstall(
    BuildContext context,
    InstalledPluginBundle bundle,
  ) async {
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
    final outcome = await widget.controller.uninstall(bundle.bundleId);
    if (!context.mounted) return;
    if (outcome.ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已卸载：${bundle.name}')));
      Navigator.of(context).pop();
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(outcome.issue?.message ?? '卸载失败')));
  }
}