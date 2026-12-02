import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_inspected_install_sheet.dart';
import 'plugin_labels.dart';
import 'plugin_permissions.dart';
import 'plugin_widgets.dart';

/// 打开安装/更新预览底部面板。返回 true 表示安装/更新成功。
Future<bool?> showPluginInstallSheet({
  required BuildContext context,
  required PluginController controller,
  required PickedPluginPackage package,
  required PluginBundleLoadResult preview,
  PluginInstallSource source = PluginInstallSource.imported,
  Object? signatureEnvelope,
}) async {
  final bundleId = preview.bundle?.bundle.id;
  final prepared = await controller.production.inspectLocal(
    package.bytes,
    name: package.name,
    source: source,
    signatureEnvelope: signatureEnvelope,
    update: bundleId != null && controller.installedBundle(bundleId) != null,
  );
  if (!context.mounted) return null;
  return showInspectedPluginInstallSheet(
    context: context,
    controller: controller,
    prepared: prepared,
    source: source,
    onSelectSignature: () async {
      final picked = await controller.pickPackage();
      if (picked == null) return prepared;
      if (picked.bytes.length > 64 * 1024) {
        throw const FormatException('签名 envelope 超过 64 KiB');
      }
      final envelope = jsonDecode(utf8.decode(picked.bytes));
      return controller.production.inspectLocal(
        package.bytes,
        name: package.name,
        source: source,
        signatureEnvelope: envelope,
        update:
            bundleId != null && controller.installedBundle(bundleId) != null,
      );
    },
  );
}

/// 安装/更新预览与显式确认。
class PluginInstallSheet extends StatefulWidget {
  const PluginInstallSheet({
    super.key,
    required this.controller,
    required this.package,
    required this.preview,
    this.source = PluginInstallSource.imported,
  });

  final PluginController controller;
  final PickedPluginPackage package;
  final PluginBundleLoadResult preview;
  final PluginInstallSource source;

  @override
  State<PluginInstallSheet> createState() => _PluginInstallSheetState();
}

class _PluginInstallSheetState extends State<PluginInstallSheet> {
  bool saving = false;
  String? installError;

  @override
  Widget build(BuildContext context) {
    final preview = widget.preview;
    final loaded = preview.bundle;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final installed = loaded == null
        ? null
        : widget.controller.installedBundle(loaded.bundle.id);
    final isUpdate = installed != null;
    final version = loaded?.bundle.version.toString();
    final versionNotNewer =
        installed != null &&
        version != null &&
        comparePluginVersions(version, installed.version) <= 0;
    final permissions = loaded == null
        ? const <String>{}
        : <String>{for (final entry in loaded.entries) ...entry.permissions};
    final newPermissions = installed == null
        ? permissions
        : permissions.difference(installed.grantedPermissions);
    final canConfirm =
        preview.ok && !versionNotNewer && !saving && loaded != null;

    return Padding(
      padding: EdgeInsets.only(
        left: JySpace.lg,
        right: JySpace.lg,
        top: JySpace.xl,
        bottom: MediaQuery.of(context).viewInsets.bottom + JySpace.lg,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  JyIconTile(
                    icon: isUpdate
                        ? Icons.system_update_alt
                        : Icons.extension_outlined,
                  ),
                  const SizedBox(width: JySpace.md),
                  Expanded(
                    child: Text(
                      isUpdate ? '更新插件' : '安装插件',
                      style: text.titleLarge?.copyWith(color: palette.text1),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              if (!preview.ok) ...[
                JyBanner(
                  message: '插件包校验未通过',
                  messageKey: const Key('plugin-install-error'),
                ),
                if (preview.issues.isNotEmpty) ...[
                  const SizedBox(height: JySpace.sm),
                  JySlab(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final issue in preview.issues)
                          Padding(
                            padding: const EdgeInsets.only(top: JySpace.xs),
                            child: Text(
                              '• ${issue.code.name}：${issue.message}',
                              style: text.bodySmall?.copyWith(
                                color: palette.text2,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ] else if (loaded != null) ...[
                Text(
                  '${loaded.bundle.name} · v${loaded.bundle.version}',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.sm),
                JySlab(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PluginFactRow(label: '插件包 id', value: loaded.bundle.id),
                      PluginFactRow(
                        label: '文件大小',
                        value: formatPluginBytes(widget.package.sizeBytes),
                      ),
                      PluginFactRow(
                        label: 'sha256',
                        value: '${preview.sha256Hex.substring(0, 12)}…（整包完整性）',
                      ),
                      PluginFactRow(
                        label: '来源',
                        value: pluginInstallSourceLabel(widget.source),
                      ),
                    ],
                  ),
                ),
                if (isUpdate)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      '当前已安装 v${installed.version} → 新版本 v${loaded.bundle.version}',
                      key: const Key('plugin-update-summary'),
                      style: text.bodyMedium?.copyWith(color: palette.text2),
                    ),
                  ),
                if (versionNotNewer)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      '已安装版本 v${installed.version} 不低于新包 v$version，无法更新。',
                      key: const Key('plugin-install-error'),
                      style: text.bodyMedium?.copyWith(color: palette.danger),
                    ),
                  ),
                const SizedBox(height: JySpace.md),
                const JySectionHeader(title: '权限'),
                if (permissions.isEmpty)
                  Text(
                    '此插件未声明额外权限。',
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  )
                else
                  JySlab(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final scope in sortedPluginPermissions(
                          permissions,
                        ))
                          _PermissionRow(
                            scope: scope,
                            isNew: isUpdate && newPermissions.contains(scope),
                          ),
                      ],
                    ),
                  ),
                if (isUpdate && newPermissions.isNotEmpty) ...[
                  const SizedBox(height: JySpace.sm),
                  JyBanner(
                    message:
                        '本次更新新增权限：'
                        '${sortedPluginPermissions(newPermissions).map((scope) => pluginPermissionInfo(scope).label).join('、')}。'
                        '确认后将一并授予。',
                    messageKey: const Key('plugin-new-permissions'),
                  ),
                ],
                const SizedBox(height: JySpace.md),
                const JySectionHeader(title: '插件行与入口'),
                JySlab(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final entry in loaded.entries)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: JySpace.xs,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${entry.id} · ${pluginRuntimeLabel(entry.runtime)}',
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                              Text(
                                entry.entry == null
                                    ? '无代码入口（声明式）'
                                    : '入口：${entry.entry}',
                                style: text.bodySmall?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                              if (entry.slots.isNotEmpty)
                                Text(
                                  '插槽：${entry.slots.join('、')}',
                                  style: text.bodySmall?.copyWith(
                                    color: palette.text3,
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              if (installError != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.md),
                  child: JyBanner(
                    kind: JyBannerKind.error,
                    message: installError!,
                    messageKey: const Key('plugin-install-error'),
                  ),
                ),
              const SizedBox(height: JySpace.xl),
              OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: JySpace.sm,
                overflowSpacing: JySpace.sm,
                children: [
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    child: TextButton(
                      key: const Key('plugin-cancel-install'),
                      onPressed: saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: const Text('取消'),
                    ),
                  ),
                  JyPressable(
                    borderRadius: BorderRadius.circular(JyRadius.md),
                    enabled: canConfirm,
                    child: FilledButton(
                      key: Key(
                        isUpdate
                            ? 'plugin-confirm-update'
                            : 'plugin-confirm-install',
                      ),
                      onPressed: canConfirm
                          ? () => _confirm(
                              loaded: loaded,
                              permissions: permissions,
                              isUpdate: isUpdate,
                            )
                          : null,
                      child: Text(isUpdate ? '确认更新' : '确认安装'),
                    ),
                  ),
                ],
              ),
              if (saving)
                const Padding(
                  padding: EdgeInsets.only(top: JySpace.md),
                  child: JyBusyIndicator(label: '正在安装插件', linear: true),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirm({
    required LoadedPluginBundle loaded,
    required Set<String> permissions,
    required bool isUpdate,
  }) async {
    setState(() {
      saving = true;
      installError = null;
    });
    PluginInstallOutcome outcome;
    try {
      outcome = await widget.controller.installPackage(
        widget.package.bytes,
        source: widget.source,
        grantedPermissions: permissions,
        expectedSha256Hex: widget.preview.sha256Hex,
        update: isUpdate,
      );
    } catch (error) {
      outcome = PluginInstallOutcome(
        ok: false,
        issue: PluginManagerIssue(
          PluginManagerIssueCode.loadFailed,
          '安装失败：$error',
        ),
      );
    }
    if (!mounted) return;
    if (outcome.ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      saving = false;
      installError = _issueMessage(outcome.issue);
    });
  }

  static String _issueMessage(PluginManagerIssue? issue) {
    if (issue == null) return '安装失败：未知原因';
    return '安装失败（${issue.code.name}）：${issue.message}';
  }
}

class _PermissionRow extends StatelessWidget {
  const _PermissionRow({required this.scope, required this.isNew});

  final String scope;
  final bool isNew;

  @override
  Widget build(BuildContext context) {
    final info = pluginPermissionInfo(scope);
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  info.label,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
              if (isNew)
                Padding(
                  padding: const EdgeInsets.only(left: JySpace.sm),
                  child: PluginStatusPill(label: '新增', emphasis: true),
                ),
              const SizedBox(width: JySpace.sm),
              Flexible(
                child: Text(
                  '${info.riskLabel} · $scope',
                  textAlign: TextAlign.end,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
              ),
            ],
          ),
          Text(
            info.description,
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
        ],
      ),
    );
  }
}
