import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_labels.dart';
import 'plugin_permissions.dart';
import 'plugin_production_service.dart';
import 'plugin_widgets.dart';

Future<bool?> showInspectedPluginInstallSheet({
  required BuildContext context,
  required PluginController controller,
  required PluginPreparedInstallation prepared,
  PluginInstallSource source = PluginInstallSource.imported,
  Future<PluginPreparedInstallation> Function()? onSelectSignature,
}) => showJySheet<bool>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => InspectedPluginInstallSheet(
    controller: controller,
    prepared: prepared,
    source: source,
    onSelectSignature: onSelectSignature,
  ),
);

class InspectedPluginInstallSheet extends StatefulWidget {
  const InspectedPluginInstallSheet({
    super.key,
    required this.controller,
    required this.prepared,
    this.source = PluginInstallSource.imported,
    this.onSelectSignature,
  });

  final PluginController controller;
  final PluginPreparedInstallation prepared;
  final PluginInstallSource source;
  final Future<PluginPreparedInstallation> Function()? onSelectSignature;

  @override
  State<InspectedPluginInstallSheet> createState() =>
      _InspectedPluginInstallSheetState();
}

class _InspectedPluginInstallSheetState
    extends State<InspectedPluginInstallSheet> {
  var _saving = false;
  String? _error;
  late PluginPreparedInstallation _prepared = widget.prepared;

  @override
  Widget build(BuildContext context) {
    final prepared = _prepared;
    final inspection = prepared.inspection;
    final bundle = inspection.bundle;
    final signature = inspection.signature;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final installed = bundle == null
        ? null
        : widget.controller.installedBundle(bundle.id);
    final isUpdate = installed != null;
    final version = bundle?.version.toString();
    final versionNotNewer =
        installed != null &&
        version != null &&
        comparePluginVersions(version, installed.version) <= 0;
    final canConfirm = prepared.ok && !versionNotNewer && !_saving;
    final unsigned = signature?.status == PluginSignatureStatus.unsignedAllowed;
    final action = isUpdate ? '更新' : '安装';
    final newPermissions = installed == null
        ? inspection.permissions
        : inspection.permissions.difference(installed.grantedPermissions);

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
                  const JyIconTile(icon: Icons.verified_user_outlined),
                  const SizedBox(width: JySpace.md),
                  Expanded(
                    child: Text(
                      '$action插件',
                      style: text.titleLarge?.copyWith(color: palette.text1),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.md),
              if (bundle != null) ...[
                Text(
                  '${bundle.name} · v${bundle.version}',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.sm),
                JySlab(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PluginFactRow(label: '插件包 id', value: bundle.id),
                      PluginFactRow(
                        label: '文件大小',
                        value: formatPluginBytes(prepared.sizeBytes),
                      ),
                      PluginFactRow(
                        label: 'sha256',
                        value:
                            '${inspection.sha256Hex?.substring(0, 12) ?? '未知'}…（整包完整性）',
                      ),
                      PluginFactRow(
                        label: '来源',
                        value: pluginInstallSourceLabel(widget.source),
                      ),
                    ],
                  ),
                ),
                if (installed != null)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: Text(
                      '当前已安装 v${installed.version} → 新版本 v${bundle.version}',
                      style: text.bodyMedium?.copyWith(color: palette.text2),
                    ),
                  ),
              ],
              if (prepared.issue != null || inspection.issue != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.md),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '插件包校验未通过',
                        style: text.titleSmall?.copyWith(color: palette.danger),
                      ),
                      const SizedBox(height: JySpace.xs),
                      JyBanner(
                        kind: JyBannerKind.error,
                        messageKey: const Key('plugin-install-error'),
                        message:
                            prepared.issue?.message ??
                            inspection.issue!.message,
                      ),
                    ],
                  ),
                ),
              if (signature != null) ...[
                const SizedBox(height: JySpace.md),
                _SignatureEvidence(signature: signature),
              ],
              if (widget.onSelectSignature != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const Key('plugin-select-signature'),
                      onPressed: _saving ? null : _selectSignature,
                      icon: const Icon(Icons.file_open_outlined),
                      label: const Text('选择签名 envelope…'),
                    ),
                  ),
                ),
              if (versionNotNewer)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: Text(
                    '已安装版本不低于新包，无法更新。',
                    key: const Key('plugin-install-error'),
                    style: text.bodyMedium?.copyWith(color: palette.danger),
                  ),
                ),
              const SizedBox(height: JySpace.md),
              const JySectionHeader(title: '权限（来自真实插件包）'),
              if (inspection.permissions.isEmpty)
                Text(
                  '此插件未声明额外权限。',
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                )
              else
                JySlab(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final scope in sortedPluginPermissions(
                        inspection.permissions,
                      ))
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: JySpace.xs,
                          ),
                          child: _PermissionLine(scope: scope),
                        ),
                    ],
                  ),
                ),
              if (isUpdate && newPermissions.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.sm),
                  child: JyBanner(
                    message:
                        '本次更新新增权限：${sortedPluginPermissions(newPermissions).map((scope) => pluginPermissionInfo(scope).label).join('、')}。确认后将一并授予。',
                    messageKey: const Key('plugin-new-permissions'),
                  ),
                ),
              if (bundle != null) ...[
                const SizedBox(height: JySpace.md),
                const JySectionHeader(title: '插件行与入口'),
                JySlab(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final entry in bundle.plugins)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: JySpace.xs,
                          ),
                          child: Text(
                            '${entry.id ?? '(未命名行)'} · ${pluginRuntimeLabel(entry.runtime)}\n'
                            '${entry.entry == null ? '无代码入口（声明式）' : '入口：${entry.entry}'}',
                            style: text.bodySmall?.copyWith(
                              color: palette.text2,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.md),
                  child: JyBanner(
                    kind: JyBannerKind.error,
                    message: _error!,
                    messageKey: const Key('plugin-install-error'),
                  ),
                ),
              const SizedBox(height: JySpace.xl),
              OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: JySpace.sm,
                overflowSpacing: JySpace.sm,
                children: [
                  TextButton(
                    key: const Key('plugin-cancel-install'),
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    key: Key(
                      isUpdate
                          ? 'plugin-confirm-update'
                          : 'plugin-confirm-install',
                    ),
                    onPressed: canConfirm ? _confirm : null,
                    child: Text(unsigned ? '确认$action未签名插件' : '确认$action'),
                  ),
                ],
              ),
              if (_saving)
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

  Future<void> _selectSignature() async {
    final select = widget.onSelectSignature;
    if (select == null) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final prepared = await select();
      if (!mounted) return;
      setState(() => _prepared = prepared);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = '签名文件读取失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _confirm() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await widget.controller.applyPrepared(_prepared);
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _error =
          result.managerOutcome?.issue?.message ??
          result.issue?.message ??
          '安装失败';
    });
  }
}

class _SignatureEvidence extends StatelessWidget {
  const _SignatureEvidence({required this.signature});
  final PluginSignatureVerificationResult signature;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final verified = signature.isPublisherVerified;
    final unsigned = signature.status == PluginSignatureStatus.unsignedAllowed;
    final title = verified
        ? '发布者密钥已验证'
        : unsigned
        ? '未签名：无法验证发布者'
        : '签名未通过，已阻止安装';
    final detail = verified
        ? '可信 keyId ${_short(signature.keyId)} 已绑定插件 id、版本与整包 sha256。'
        : unsigned
        ? 'sha256 仅证明字节一致性，不证明发布者身份。'
        : '状态：${pluginSignatureStatusLabel(signature.status)}。不会降级为未签名安装。';
    return JySlab(
      key: Key('plugin-signature-${signature.status.name}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                verified ? Icons.verified_outlined : Icons.gpp_maybe_outlined,
                color: verified ? palette.success : palette.warning,
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(color: palette.text1),
                ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            detail,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text2),
          ),
        ],
      ),
    );
  }

  static String _short(String? value) =>
      value == null ? '未知' : '${value.substring(0, 12)}…';
}

class _PermissionLine extends StatelessWidget {
  const _PermissionLine({required this.scope});
  final String scope;

  @override
  Widget build(BuildContext context) {
    final info = pluginPermissionInfo(scope);
    final palette = JyPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          info.label,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: palette.text1),
        ),
        Text(
          '${info.riskLabel} · $scope',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: palette.text2),
        ),
        Text(
          info.description,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: palette.text2),
        ),
      ],
    );
  }
}
