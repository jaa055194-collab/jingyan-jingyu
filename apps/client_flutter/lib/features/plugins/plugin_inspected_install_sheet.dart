import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show PluginBundleEntry;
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
  var _unsignedAcknowledged = false;
  String? _error;
  bool _technicalOpen = false;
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
    final unsigned = signature?.status == PluginSignatureStatus.unsignedAllowed;
    final canConfirm =
        prepared.ok &&
        !versionNotNewer &&
        !_saving &&
        (!unsigned || _unsignedAcknowledged);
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
              PluginInstallStepRail(current: _saving ? 3 : 2),
              const SizedBox(height: JySpace.md),
              if (bundle != null) ...[
                Text(
                  '${bundle.name} · v${bundle.version}',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  pluginImpactSummary(bundle.plugins),
                  style: text.bodySmall?.copyWith(color: palette.text2),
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
                PluginPermissionList(
                  permissions: inspection.permissions,
                  isUpdate: isUpdate,
                  newPermissions: newPermissions,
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
              if (bundle != null)
                PluginTechnicalDetails(
                  expanded: _technicalOpen,
                  onToggle: () =>
                      setState(() => _technicalOpen = !_technicalOpen),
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
                    const PluginIntegrityNote(),
                    for (final entry in bundle.plugins)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: JySpace.xs,
                        ),
                        child: Text(
                          '${entry.id ?? '(未命名行)'} · ${pluginRuntimeLabel(entry.runtime)}\n'
                          '${entry.entry == null ? '无代码入口（声明式）' : '入口：${entry.entry}'}',
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                      ),
                  ],
                ),
              if (unsigned)
                CheckboxListTile(
                  key: const Key('plugin-unsigned-ack'),
                  value: _unsignedAcknowledged,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  onChanged: _saving
                      ? null
                      : (value) => setState(
                          () => _unsignedAcknowledged = value ?? false,
                        ),
                  title: const Text('我已知晓发布者未验证，仍要安装'),
                  subtitle: const Text(
                    'sha256 只证明字节一致，不证明发布者身份；仅在你信任该来源时继续。',
                  ),
                ),
              if (_error != null)
                PluginInstallFailure(
                  message: _error!,
                  saving: _saving,
                  onRetry: _confirm,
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
              if (_saving) const PluginInstallProgress(),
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
    debugPrint('INSTALL CONFIRM begin unsigned=$unsigned ack=$_unsignedAcknowledged');
    setState(() {
      _saving = true;
      _error = null;
    });
    debugPrint('INSTALL CONFIRM calling applyPrepared');
    final result = await widget.controller.applyPrepared(_prepared);
    debugPrint('INSTALL CONFIRM result ok=${result.ok} issue=${result.issue?.code} mgr=${result.managerOutcome?.issue?.code}');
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
        ? '可信 keyId ${signature.keyId ?? '未知'} 已绑定插件 id、版本与整包 sha256。'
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
}

// ---------------------------------------------------------------------------
// Shared v3 install widgets (also used by plugin_install_sheet.dart).
// ---------------------------------------------------------------------------

/// Three honest steps of an install/update: pick a package, read the impact,
/// then confirm and see the result. [current] is 1-based.
class PluginInstallStepRail extends StatelessWidget {
  const PluginInstallStepRail({super.key, required this.current});

  final int current;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    const labels = ['1 选包', '2 看懂影响', '3 确认结果'];
    return Semantics(
      container: true,
      label: '安装步骤：选包 → 看懂影响 → 确认结果，当前第 $current 步',
      child: Row(
        children: [
          for (var index = 0; index < labels.length; index++) ...[
            if (index > 0)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: JySpace.sm),
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: palette.text3,
                ),
              ),
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: JySpace.sm,
                  vertical: JySpace.xs,
                ),
                decoration: ShapeDecoration(
                  color: index + 1 == current
                      ? palette.signalSoft
                      : palette.raised,
                  shape: JyShapes.pill,
                ),
                child: Text(
                  labels[index],
                  key: Key('plugin-install-step-${index + 1}'),
                  textAlign: TextAlign.center,
                  style: text.labelMedium?.copyWith(
                    color: index + 1 == current
                        ? palette.onSignalSoft
                        : palette.text2,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Plain-language impact summary: what the bundle does and where it appears.
String pluginImpactSummary(List<PluginBundleEntry> entries) {
  final slots = <String>{for (final entry in entries) ...entry.slots};
  final where = slots.isEmpty ? '不注册界面插槽' : '界面位置：${slots.join('、')}';
  return '共 ${entries.length} 个插件行；$where。';
}

/// One permission scope as a short sentence, its risk and its "new in this
/// update" flag. High-risk scopes are called out in words, not only by colour.
class PluginPermissionRow extends StatelessWidget {
  const PluginPermissionRow({
    super.key,
    required this.scope,
    required this.isNew,
  });

  final String scope;
  final bool isNew;

  @override
  Widget build(BuildContext context) {
    final info = pluginPermissionInfo(scope);
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final highRisk = info.risk == PluginPermissionRisk.high;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    highRisk ? Icons.gpp_maybe_outlined : Icons.shield_outlined,
                    size: 18,
                    color: highRisk ? palette.warning : palette.text3,
                  ),
                ),
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Text(
                  info.label,
                  style: text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
              if (isNew) PluginStatusPill(label: '新增', emphasis: true),
            ],
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 26),
            child: Text(
              '${info.riskLabel} · $scope',
              style: text.bodySmall?.copyWith(
                color: highRisk ? palette.warning : palette.text2,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 26),
            child: Text(
              info.description,
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
        ],
      ),
    );
  }
}

/// The permission list of an install/update preview. Permissions are never
/// folded away: they are what the user is agreeing to.
class PluginPermissionList extends StatelessWidget {
  const PluginPermissionList({
    super.key,
    required this.permissions,
    required this.isUpdate,
    required this.newPermissions,
  });

  final Set<String> permissions;
  final bool isUpdate;
  final Set<String> newPermissions;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final scope in sortedPluginPermissions(permissions))
          PluginPermissionRow(
            scope: scope,
            isNew: isUpdate && newPermissions.contains(scope),
          ),
        const SizedBox(height: JySpace.xs),
        Text(
          '只有点确认后才会授予上述权限；未授予前插件不会运行。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: palette.text3),
        ),
      ],
    );
  }
}

/// 「技术详情」：版本/ID/sha256/依赖/入口折叠，默认收起，打开用一次展开动效。
class PluginTechnicalDetails extends StatelessWidget {
  const PluginTechnicalDetails({
    super.key,
    required this.expanded,
    required this.onToggle,
    required this.children,
  });

  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: JySpace.md),
        Divider(height: 1, thickness: 1, color: palette.hairline),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const Key('plugin-technical-toggle'),
            onPressed: onToggle,
            icon: Icon(
              expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
            ),
            label: const Text('技术详情'),
          ),
        ),
        JyExpand(
          expanded: expanded,
          child: Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: children,
            ),
          ),
        ),
      ],
    );
  }
}

/// 只有完整性校验时的诚实说明：哈希不证明发布者身份。
class PluginIntegrityNote extends StatelessWidget {
  const PluginIntegrityNote({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: JySpace.xs, bottom: JySpace.xs),
      child: Text(
        'sha256 只证明整包字节一致性；来源未能验证发布者身份。',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: palette.text3),
      ),
    );
  }
}

/// 失败结果：原因 + 重试，不清空当前页面。
class PluginInstallFailure extends StatelessWidget {
  const PluginInstallFailure({
    super.key,
    required this.message,
    required this.saving,
    required this.onRetry,
  });

  final String message;
  final bool saving;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          JyBanner(
            kind: JyBannerKind.error,
            message: message,
            messageKey: const Key('plugin-install-error'),
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const Key('plugin-retry-install'),
              onPressed: saving ? null : onRetry,
              child: const Text('重试安装'),
            ),
          ),
        ],
      ),
    );
  }
}

/// 真实安装/校验阶段：只在操作真实进行中显示，不循环装饰。
class PluginInstallProgress extends StatelessWidget {
  const PluginInstallProgress({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const JyBusyIndicator(label: '正在安装插件', linear: true),
          const SizedBox(height: JySpace.xs),
          Text(
            '正在校验并安装…请不要关闭面板；失败会给出原因与重试。',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: palette.text3),
          ),
        ],
      ),
    );
  }
}
