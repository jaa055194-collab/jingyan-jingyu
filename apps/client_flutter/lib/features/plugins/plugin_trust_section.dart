import 'package:jingyu_plugin_runtime/plugin_trust.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// 信任配置保存结果；`message` 必须是可展示的无正文说明。
final class PluginTrustSaveResult {
  /// 创建保存结果。
  const PluginTrustSaveResult({required this.ok, this.message});

  /// 是否已成功写入设备本地。
  final bool ok;

  /// 失败原因或成功提示；不得包含公钥、私钥、异常正文等敏感内容。
  final String? message;
}

/// 信任界面依赖的窄接口。
///
/// 由插件控制器（或其适配器）实现：`trust` / `trustLoadError` 反映当前
/// 设备本地快照与读取错误，`saveTrust` 负责持久化并返回可展示结果。
/// 界面不直接接触文件、管理器或网络。
abstract interface class PluginTrustView {
  /// 最近一次成功读取（或保存后）的设备本地信任配置。
  PluginTrustState get trust;

  /// 信任配置文件不可读时的说明；非空时界面禁止保存，避免覆盖坏文件。
  String? get trustLoadError;

  /// 持久化新的信任配置；失败返回 `ok: false`，不得静默丢弃。
  Future<PluginTrustSaveResult> saveTrust({
    required List<List<int>> trustedPublicKeys,
    Set<String> revokedKeyIds = const <String>{},
    required bool requireSignatures,
  });
}

/// 发布者信任区块：概览计数、设备本地持久化说明与配置入口。
///
/// 只要传入的 [view] 更新，重建本组件即可刷新；修改通过对话框里的
/// [PluginTrustView.saveTrust] 完成。读取失败时显示不可读横幅并说明
/// `.bak` 恢复方式，对话框内同时禁用保存。
class PluginTrustSection extends StatelessWidget {
  /// 创建信任区块。
  const PluginTrustSection({super.key, required this.view});

  /// 信任配置的窄接口实现。
  final PluginTrustView view;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final trust = view.trust;
    final loadError = view.trustLoadError;
    return Column(
      key: const Key('plugin-trust-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        JySectionHeader(
          title: '发布者信任',
          trailing: TextButton.icon(
            key: const Key('plugin-trust-configure'),
            onPressed: () => _configure(context),
            icon: const Icon(Icons.key_outlined, size: 18),
            label: const Text('配置信任…'),
          ),
        ),
        // 开放区块：真实计数与本地持久化说明，不再包一层板。
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
                spacing: JySpace.xl,
                runSpacing: JySpace.sm,
                children: [
                  Text(
                    '可信公钥 ${trust.trustedPublicKeys.length} 个',
                    key: const Key('plugin-trust-trusted-count'),
                    style: text.titleSmall?.copyWith(
                      color: palette.text1,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                  Text(
                    '撤销 keyId ${trust.revokedKeyIds.length} 个',
                    key: const Key('plugin-trust-revoked-count'),
                    style: text.titleSmall?.copyWith(
                      color: palette.text1,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                  Text(
                    '远程市场：始终要求发布者签名',
                    key: const Key('plugin-trust-require-signatures-state'),
                    style: text.titleSmall?.copyWith(color: palette.text1),
                  ),
                  Text(
                    trust.requireSignatures
                        ? '本地导入：也要求签名'
                        : '本地导入：允许明确未签名包（需逐次确认）',
                    key: const Key('plugin-trust-local-signatures-state'),
                    style: text.titleSmall?.copyWith(color: palette.text2),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
              Text(
                '配置保存在本设备的 trust.json，重启后仍然生效；'
                '只接受你独立核实的 Ed25519 公钥，不接收私钥，'
                '也不会从远程索引或签名包自动建立信任。',
                key: const Key('plugin-trust-persistence-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
              if (loadError == null && trust.isEmpty) ...[
                const SizedBox(height: JySpace.sm),
                Text(
                  '尚未配置可信发布者公钥：远程市场包将全部拒绝安装；'
                  '请先添加发布者公钥，或改用经逐次确认的本地导入。',
                  key: const Key('plugin-trust-empty'),
                  style: text.bodySmall?.copyWith(color: palette.text2),
                ),
              ],
          ],
        ),
        if (loadError != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: JyBanner(
              kind: JyBannerKind.error,
              messageKey: const Key('plugin-trust-error'),
              message:
                  '信任配置不可读：$loadError。修复前不会写入本设备；'
                  '可尝试恢复 trust.json.bak 后再打开本页。',
            ),
          ),
      ],
    );
  }

  Future<void> _configure(BuildContext context) async {
    final result = await showPluginTrustDialog(context: context, view: view);
    if (result == null || !context.mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(result.message ?? '信任配置已保存到本设备')));
  }
}

/// 打开发布者信任配置对话框；保存成功后返回 [PluginTrustSaveResult]。
///
/// 对话框只解析 64 位十六进制公钥/撤销 keyId，输入会规范化为小写；
/// 当前快照不可读时禁用保存，并提示恢复 `.bak`。
Future<PluginTrustSaveResult?> showPluginTrustDialog({
  required BuildContext context,
  required PluginTrustView view,
}) => showJyDialog<PluginTrustSaveResult>(
  context: context,
  builder: (_) => _PluginTrustDialog(view: view),
);

/// 64 位十六进制（大小写均可，落盘前规范化为小写）。
final RegExp _hex64Pattern = RegExp(r'^[0-9a-fA-F]{64}$');

class _PluginTrustDialog extends StatefulWidget {
  const _PluginTrustDialog({required this.view});

  final PluginTrustView view;

  @override
  State<_PluginTrustDialog> createState() => _PluginTrustDialogState();
}

class _PluginTrustDialogState extends State<_PluginTrustDialog> {
  late final TextEditingController _trustedKeys;
  late final TextEditingController _revokedKeys;
  late bool _requireSignatures;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final trust = widget.view.trust;
    _trustedKeys = TextEditingController(
      text: <String>[for (final key in trust.trustedPublicKeys) _hexOf(key)]
          .join('\n'),
    );
    _revokedKeys = TextEditingController(
      text: <String>[...trust.revokedKeyIds].join('\n'),
    );
    _requireSignatures = trust.requireSignatures;
  }

  @override
  void dispose() {
    _trustedKeys.dispose();
    _revokedKeys.dispose();
    super.dispose();
  }

  bool get _unreadable => widget.view.trustLoadError != null;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final loadError = widget.view.trustLoadError;
    final error = _error;
    return AlertDialog(
      title: const Text('发布者信任设置'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loadError != null)
              JyBanner(
                kind: JyBannerKind.error,
                messageKey: const Key('plugin-trust-dialog-load-error'),
                message:
                    '信任配置不可读：$loadError。修复前不会写入本设备；'
                    '恢复 trust.json.bak 后可重新配置。',
              )
            else
              Text(
                '只添加你独立核实的 Ed25519 原始公钥（64 位十六进制，32 字节）；'
                '本对话框不接收、不保存私钥，也不会从远程索引自动建立信任。'
                '配置保存在本设备，重启后仍然生效。',
                style: text.bodySmall?.copyWith(color: palette.text2),
              ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('plugin-trusted-keys'),
              controller: _trustedKeys,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: '可信公钥 hex（每行一个，32 字节）',
                helperText: '只填公钥，不要填私钥；保存时按规范排序去重',
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('plugin-revoked-keys'),
              controller: _revokedKeys,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '撤销 keyId（每行一个，可选）',
                helperText: '64 位小写十六进制；可撤销尚未添加的公钥',
              ),
            ),
            CheckboxListTile(
              key: const Key('plugin-require-signatures'),
              value: _requireSignatures,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              onChanged: (value) =>
                  setState(() => _requireSignatures = value ?? false),
              title: const Text('本地导入包也要求有效签名（更严格）'),
              subtitle: const Text(
                '远程市场始终要求发布者签名；不勾选时，本地旧包需逐次确认未验证发布者。',
              ),
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: JyBanner(
                  kind: JyBannerKind.error,
                  messageKey: const Key('plugin-trust-dialog-error'),
                  message: error,
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('plugin-save-trust'),
          onPressed: _unreadable || _saving ? null : _save,
          child: Text(_saving ? '正在保存…' : '保存到本设备'),
        ),
      ],
    );
  }

  Future<void> _save() async {
    if (_unreadable || _saving) return;

    final List<List<int>> trustedKeys;
    final Set<String> revokedKeyIds;
    try {
      trustedKeys = _parseTrustedKeys(_trustedKeys.text);
      revokedKeyIds = _parseRevokedKeyIds(_revokedKeys.text);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }

    setState(() {
      _saving = true;
      _error = null;
    });

    PluginTrustSaveResult result;
    try {
      result = await widget.view.saveTrust(
        trustedPublicKeys: trustedKeys,
        revokedKeyIds: revokedKeyIds,
        requireSignatures: _requireSignatures,
      );
    } on Object {
      // 不把异常正文（可能含路径或键材料）带进界面。
      result = const PluginTrustSaveResult(
        ok: false,
        message: '保存失败：信任配置未写入本设备',
      );
    }
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop(result);
      return;
    }
    setState(() {
      _saving = false;
      _error = result.message ?? '保存失败：信任配置未写入本设备';
    });
  }
}

/// 解析公钥输入：按空白/逗号分行，规范化为小写，重复项由模型去重。
List<List<int>> _parseTrustedKeys(String input) {
  final keys = <String, List<int>>{};
  final tokens = _splitHexTokens(input);
  for (var index = 0; index < tokens.length; index++) {
    final token = tokens[index].toLowerCase();
    if (!_hex64Pattern.hasMatch(token)) {
      throw FormatException('第 ${index + 1} 个公钥不是 64 位十六进制（32 字节公钥）');
    }
    keys[token] = _bytesOf(token);
  }
  return <List<int>>[...keys.values];
}

/// 解析撤销 keyId 输入：按空白/逗号分行，规范化为小写并去重。
Set<String> _parseRevokedKeyIds(String input) {
  final ids = <String>{};
  final tokens = _splitHexTokens(input);
  for (var index = 0; index < tokens.length; index++) {
    final token = tokens[index].toLowerCase();
    if (!_hex64Pattern.hasMatch(token)) {
      throw FormatException('第 ${index + 1} 个撤销 keyId 不是 64 位十六进制');
    }
    ids.add(token);
  }
  return ids;
}

List<String> _splitHexTokens(String input) => input
    .split(RegExp(r'[\s,]+'))
    .map((token) => token.trim())
    .where((token) => token.isNotEmpty)
    .toList();

List<int> _bytesOf(String hex) => List<int>.generate(
  32,
  (index) => int.parse(hex.substring(index * 2, index * 2 + 2), radix: 16),
);

String _hexOf(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
