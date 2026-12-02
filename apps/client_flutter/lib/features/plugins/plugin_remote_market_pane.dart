import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:jingyu_plugin_runtime/plugin_signature.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'plugin_controller.dart';
import 'plugin_inspected_install_sheet.dart';

class PluginRemoteMarketPane extends StatefulWidget {
  const PluginRemoteMarketPane({super.key, required this.controller});
  final PluginController controller;

  @override
  State<PluginRemoteMarketPane> createState() => _PluginRemoteMarketPaneState();
}

class _PluginRemoteMarketPaneState extends State<PluginRemoteMarketPane> {
  final _query = TextEditingController();
  PluginMarketIndexPage? _page;
  bool _busy = false;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  void _changed() {
    if (!mounted) return;
    if (!widget.controller.production.remoteEnabled && _page != null) {
      setState(() => _page = null);
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final enabled = widget.controller.production.remoteEnabled;
    final page = _page;
    return Padding(
      padding: const EdgeInsets.only(top: JySpace.sm),
      child: JySlab(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const JyIconTile(icon: Icons.public_outlined),
                const SizedBox(width: JySpace.md),
                Expanded(
                  child: Text(
                    enabled ? '远程索引（已启用）' : '远程索引（已关闭）',
                    style: text.titleSmall?.copyWith(color: palette.text1),
                  ),
                ),
                IconButton(
                  tooltip: _expanded ? '收起远程索引' : '展开远程索引',
                  onPressed: () => setState(() => _expanded = !_expanded),
                  icon: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
                ),
              ],
            ),
            Text(
              '默认不联网。启用后只读取你填写的索引和选择的插件包；名称、发布者和权限声明不经验证。',
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            if (_expanded) ...[
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.sm,
                children: [
                  OutlinedButton.icon(
                    key: const Key('plugin-remote-configure'),
                    onPressed: _busy ? null : _configure,
                    icon: const Icon(Icons.settings_ethernet),
                    label: Text(enabled ? '更改索引…' : '配置远程索引…'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('plugin-trust-configure'),
                    onPressed: _busy ? null : _configureTrust,
                    icon: const Icon(Icons.key_outlined),
                    label: const Text('发布者信任设置…'),
                  ),
                  if (enabled)
                    TextButton.icon(
                      key: const Key('plugin-remote-disable'),
                      onPressed: _disable,
                      icon: const Icon(Icons.link_off),
                      label: const Text('停用并清空结果'),
                    ),
                ],
              ),
              if (enabled) ...[
                const SizedBox(height: JySpace.md),
                TextField(
                  key: const Key('plugin-remote-query'),
                  controller: _query,
                  decoration: const InputDecoration(
                    labelText: '在本机筛选索引（不会上传查询）',
                  ),
                  onSubmitted: (_) => _search(),
                ),
                const SizedBox(height: JySpace.sm),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    key: const Key('plugin-remote-search'),
                    onPressed: _busy ? null : () => _search(refresh: true),
                    icon: const Icon(Icons.search),
                    label: const Text('读取并筛选'),
                  ),
                ),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(top: JySpace.sm),
                    child: JyBusyIndicator(label: '正在处理远程索引', linear: true),
                  ),
                if (page != null && !page.ok)
                  Padding(
                    padding: const EdgeInsets.only(top: JySpace.sm),
                    child: JyBanner(
                      kind: JyBannerKind.error,
                      messageKey: const Key('plugin-remote-error'),
                      message: page.issue?.message ?? '远程索引不可用',
                    ),
                  ),
                if (page != null && page.ok) ...[
                  const SizedBox(height: JySpace.md),
                  if (page.entries.isEmpty)
                    const Text('没有匹配的远程插件。')
                  else
                    for (final row in page.entries)
                      _RemoteRow(
                        row: row,
                        onInspect: _busy ? null : () => _inspect(row),
                      ),
                  if (page.nextOffset != null)
                    TextButton(
                      key: const Key('plugin-remote-next'),
                      onPressed: _busy
                          ? null
                          : () => _search(offset: page.nextOffset!),
                      child: const Text('下一页'),
                    ),
                ],
              ],
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _search({int offset = 0, bool refresh = false}) async {
    setState(() => _busy = true);
    final page = await widget.controller.searchRemote(
      query: _query.text,
      offset: offset,
      refresh: refresh,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _page = widget.controller.production.remoteEnabled ? page : null;
    });
  }

  void _disable() {
    widget.controller.disableRemoteIndex();
    setState(() => _page = null);
  }

  Future<void> _configure() async {
    final uriText = await showJyDialog<String>(
      context: context,
      builder: (_) => _RemoteIndexDialog(
        initialValue: widget.controller.production.remoteIndexUri?.toString(),
      ),
    );
    if (uriText == null || uriText.trim().isEmpty || !mounted) return;
    try {
      widget.controller.configureRemoteIndex(Uri.parse(uriText.trim()), true);
      await _search(refresh: true);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('索引地址无效：$error')));
    }
  }

  Future<void> _inspect(PluginMarketIndexListing row) async {
    setState(() => _busy = true);
    final prepared = await widget.controller.inspectRemote(
      row.entry,
      update: row.status == PluginMarketIndexStatus.updateAvailable,
    );
    if (!mounted || !widget.controller.production.remoteEnabled) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    setState(() => _busy = false);
    final installed = await showInspectedPluginInstallSheet(
      context: context,
      controller: widget.controller,
      prepared: prepared,
      source: PluginInstallSource.market,
    );
    if (!mounted) return;
    if (installed == true) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已从远程索引安装真实检查通过的插件包')));
      await _search();
    }
  }

  Future<void> _configureTrust() async {
    final saved = await showJyDialog<_TrustConfiguration>(
      context: context,
      builder: (_) => const _TrustDialog(),
    );
    if (saved == null || !mounted) return;
    try {
      widget.controller.configureTrust(
        trustedKeys: _keys(saved.publicKeys)
            .map((bytes) => TrustedPublisherKey(publicKeyBytes: bytes)),
        revokedKeyIds: _lines(saved.revokedKeyIds).toSet(),
        requireSignatures: saved.required,
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('信任配置无效：$error')));
    }
  }
}

class _RemoteIndexDialog extends StatefulWidget {
  const _RemoteIndexDialog({this.initialValue});
  final String? initialValue;

  @override
  State<_RemoteIndexDialog> createState() => _RemoteIndexDialogState();
}

class _RemoteIndexDialogState extends State<_RemoteIndexDialog> {
  late final TextEditingController _input = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('配置远程插件索引'),
    content: TextFormField(
      key: const Key('plugin-remote-uri'),
      controller: _input,
      autofocus: true,
      decoration: const InputDecoration(
        labelText: 'HTTP(S) 索引地址',
        hintText: 'https://plugins.example/index.json',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('plugin-remote-enable'),
        onPressed: () => Navigator.of(context).pop(_input.text.trim()),
        child: const Text('启用并连接'),
      ),
    ],
  );
}

class _TrustConfiguration {
  const _TrustConfiguration(this.publicKeys, this.revokedKeyIds, this.required);
  final String publicKeys;
  final String revokedKeyIds;
  final bool required;
}

class _TrustDialog extends StatefulWidget {
  const _TrustDialog();

  @override
  State<_TrustDialog> createState() => _TrustDialogState();
}

class _TrustDialogState extends State<_TrustDialog> {
  final _keys = TextEditingController();
  final _revoked = TextEditingController();
  var _required = false;

  @override
  void dispose() {
    _keys.dispose();
    _revoked.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('发布者信任设置（仅本次会话）'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('只添加你独立核实的 Ed25519 原始公钥。此处不接收或保存私钥；市场公钥不会自动成为信任。'),
          TextField(
            key: const Key('plugin-trusted-keys'),
            controller: _keys,
            maxLines: 3,
            decoration: const InputDecoration(labelText: '公钥 hex（每行一个，32 字节）'),
          ),
          TextField(
            key: const Key('plugin-revoked-keys'),
            controller: _revoked,
            maxLines: 2,
            decoration: const InputDecoration(labelText: '撤销 keyId（每行一个，可选）'),
          ),
          CheckboxListTile(
            key: const Key('plugin-require-signatures'),
            value: _required,
            onChanged: (value) => setState(() => _required = value ?? false),
            title: const Text('要求后续安装均有有效签名'),
            subtitle: const Text('默认允许明确未签名包；失败的签名不会降级。'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const Key('plugin-save-trust'),
        onPressed: () =>
            Navigator.of(context)
                .pop(_TrustConfiguration(_keys.text, _revoked.text, _required)),
        child: const Text('保存本次信任配置'),
      ),
    ],
  );
}

class _RemoteRow extends StatelessWidget {
  const _RemoteRow({required this.row, required this.onInspect});
  final PluginMarketIndexListing row;
  final VoidCallback? onInspect;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final entry = row.entry;
    final action = row.status == PluginMarketIndexStatus.updateAvailable
        ? '检查并更新'
        : '检查并安装';
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.sm),
      child: JySlab(
        key: Key('plugin-remote-row-${entry.bundleId}'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${entry.name} · v${entry.version}',
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(color: palette.text1),
            ),
            Text(
              '索引声明的发布者：${entry.publisher ?? '未提供'}（未验证）',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: palette.text2),
            ),
            Text(
              '${entry.bundleId} · 权限 ${entry.permissions.length} 项（以包检为准） · 签名待检查',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.sm),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                key: Key('plugin-remote-install-${entry.bundleId}'),
                onPressed: row.canInstall ? onInspect : null,
                child: Text(row.canInstall ? action : row.status.name),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

List<String> _lines(String input) => input
    .split(RegExp(r'[\s,]+'))
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty)
    .toList();

List<int> _hex(String input) {
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(input)) {
    throw const FormatException('公钥必须是 64 位 hex（32 字节）');
  }
  return List<int>.generate(
    32,
    (index) => int.parse(input.substring(index * 2, index * 2 + 2), radix: 16),
  );
}

List<List<int>> _keys(String input) => _lines(input).map(_hex).toList();
