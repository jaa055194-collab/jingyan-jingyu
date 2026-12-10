import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'vrm_import.dart';
import 'vrm_kept_models.dart';

/// The user's acknowledgement before a VRM is stored on this device.
///
/// The product decision (2026-12-10) is that neither the app nor the server
/// checks model licences: the uploader carries the risk. The notice therefore
/// has to be explicit and blocking, while the technical checks stay as strict
/// as the Live2D import.
Future<bool> confirmVrmUsage(BuildContext context) async {
  final confirmed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => const VrmUsageDialog(),
  );
  return confirmed == true;
}

/// The VRM import section of the World page: pick a file, keep it on this
/// device, enable or disable it. Model bytes never leave the device.
class VrmImportPanel extends StatefulWidget {
  const VrmImportPanel({
    super.key,
    required this.enabled,
    this.openStore = openDeviceVrmStore,
    this.openFile = openLocalVrm,
    this.onAvatarEnabled,
    this.onAvatarReference,
  });

  final bool enabled;
  final Future<VrmFileStore> Function() openStore;
  final Future<VrmImportCandidate?> Function() openFile;

  /// Called after the enabled model changed, so the chat card reloads.
  final VoidCallback? onAvatarEnabled;

  /// Called with `('vrm', modelId)` after enabling, to write the host
  /// reference. Null hides the write-back (for example while offline).
  final Future<void> Function(String kind, String modelId)? onAvatarReference;

  @override
  State<VrmImportPanel> createState() => _VrmImportPanelState();
}

class _VrmImportPanelState extends State<VrmImportPanel> {
  VrmFileStore? _store;
  String? _storeError;
  bool _busy = false;
  String? _error;
  String? _notice;
  List<String> _errors = const [];

  bool get _android => defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (_android) unawaited(_openStore());
  }

  Future<void> _openStore() async {
    try {
      final store = await widget.openStore();
      if (mounted) {
        setState(() {
          _store = store;
          _storeError = null;
        });
      }
    } on FormatException {
      if (mounted) setState(() => _storeError = '本机 VRM 记录无法读取。');
    } catch (_) {
      if (mounted) setState(() => _storeError = '无法打开本机 VRM 存储。');
    }
  }

  Future<void> _import() async {
    if (_busy || !widget.enabled) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _errors = const [];
    });
    try {
      final candidate = await widget.openFile();
      if (!mounted) return;
      if (candidate == null) return;
      final confirmed = await confirmVrmUsage(context);
      if (!mounted || !confirmed) return;
      final store = _store;
      if (store == null) {
        setState(() => _error = '本机 VRM 存储不可用。');
        return;
      }
      final replace = store.model(candidate.modelId) != null;
      final entry = await keepVrmCandidate(store, candidate, replace: replace);
      if (mounted) {
        setState(() {
          _notice = replace ? '已替换同名 VRM：${entry.displayName}' : '已保存到本机：${entry.displayName}';
        });
      }
    } on VrmImportFailure catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } catch (_) {
      if (mounted) setState(() => _error = '无法导入此 VRM，请重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _enable(VrmStoredModel model) async {
    final store = _store;
    if (store == null || _busy) return;
    setState(() {
      _busy = true;
      _errors = const [];
    });
    try {
      await store.setActive(model.id);
      widget.onAvatarEnabled?.call();
      final writeBack = widget.onAvatarReference;
      if (writeBack != null) {
        try {
          await writeBack('vrm', model.id);
        } catch (_) {
          // The local selection is authoritative for rendering; the host
          // reference is an audit mirror. Say so instead of failing the switch.
          if (mounted) setState(() => _errors = const ['已在本机启用，但宿主形象引用未能写入。']);
        }
      }
    } catch (_) {
      if (mounted) setState(() => _errors = const ['无法启用，请重试。']);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disable() async {
    final store = _store;
    if (store == null || _busy) return;
    setState(() {
      _busy = true;
      _errors = const [];
    });
    try {
      await store.clearActive();
      widget.onAvatarEnabled?.call();
    } catch (_) {
      if (mounted) setState(() => _errors = const ['无法停用，请重试。']);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(VrmStoredModel model) async {
    final store = _store;
    if (store == null || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('vrm-delete-dialog'),
        title: const Text('删除此 VRM？'),
        content: Text('将从本机删除「${model.displayName}」的文件，无法恢复。'),
        actions: [
          TextButton(
            key: const Key('vrm-delete-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('vrm-delete-confirm'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _busy) return;
    setState(() {
      _busy = true;
      _errors = const [];
    });
    try {
      await store.delete(model.id);
      widget.onAvatarEnabled?.call();
    } catch (_) {
      if (mounted) setState(() => _errors = const ['无法删除，请重试。']);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errorStyle = TextStyle(color: theme.colorScheme.error);
    final store = _store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '从本机导入 VRM（.vrm / .glb）：只保存在本机，不上传宿主或备份。'
          '未启用或文件损坏时，聊天页显示内置默认 VRM。',
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('vrm-import'),
          onPressed: widget.enabled && !_busy ? _import : null,
          icon: const Icon(Icons.view_in_ar_outlined),
          label: const Text('导入 VRM'),
        ),
        if (_busy)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(semanticsLabel: '正在处理本机 VRM'),
          ),
        if (_error case final error?)
          Semantics(liveRegion: true, child: Text(error, style: errorStyle)),
        if (_notice case final notice?) ...[
          const SizedBox(height: 4),
          Semantics(liveRegion: true, child: Text(notice, key: const Key('vrm-import-notice'))),
        ],
        if (!_android) const Text('仅 Android 支持本机 VRM 导入。'),
        if (_android) ..._keptSection(theme, errorStyle, store),
      ],
    );
  }

  List<Widget> _keptSection(
    ThemeData theme,
    TextStyle errorStyle,
    VrmFileStore? store,
  ) {
    return [
      const Divider(height: 24),
      Text('本机保存的 VRM', style: theme.textTheme.titleSmall),
      const SizedBox(height: 4),
      const Text('宿主只登记形象引用（kind + modelId），不接收模型文件。'),
      if (store == null)
        if (_storeError case final error?)
          Row(
            children: [
              Expanded(
                child: Text(
                  error,
                  key: const Key('vrm-store-error'),
                  style: errorStyle,
                ),
              ),
              TextButton(
                key: const Key('vrm-store-retry'),
                onPressed: () {
                  setState(() => _storeError = null);
                  unawaited(_openStore());
                },
                child: const Text('重试'),
              ),
            ],
          )
        else
          const Text('正在读取本机保存的 VRM…', key: Key('vrm-store-loading'))
      else ...[
        if (store.models.isEmpty)
          const Text('还没有保存的 VRM。', key: Key('vrm-kept-empty')),
        for (final model in store.models) _keptRow(theme, store, model),
        if (_errors.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Column(
              key: const Key('vrm-kept-errors'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in _errors) Text(line, style: errorStyle),
              ],
            ),
          ),
      ],
    ];
  }

  Widget _keptRow(
    ThemeData theme,
    VrmFileStore store,
    VrmStoredModel model,
  ) {
    final id = model.id;
    final active = store.activeModelId == id;
    final can = widget.enabled && !_busy;
    return Padding(
      key: Key('vrm-kept-$id'),
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(model.displayName, overflow: TextOverflow.ellipsis),
          Text(
            active ? '已启用' : '未启用',
            key: Key('vrm-kept-state-$id'),
            style: theme.textTheme.bodySmall,
          ),
          Wrap(
            spacing: 8,
            children: [
              if (active)
                TextButton(
                  key: Key('vrm-disable-$id'),
                  onPressed: can ? _disable : null,
                  child: const Text('停用'),
                )
              else
                TextButton(
                  key: Key('vrm-enable-$id'),
                  onPressed: can ? () => _enable(model) : null,
                  child: const Text('启用'),
                ),
              TextButton(
                key: Key('vrm-delete-$id'),
                onPressed: can ? () => _delete(model) : null,
                child: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The blocking acknowledgement shown before a VRM is stored.
class VrmUsageDialog extends StatefulWidget {
  const VrmUsageDialog({super.key});

  @override
  State<VrmUsageDialog> createState() => VrmUsageDialogState();
}

class VrmUsageDialogState extends State<VrmUsageDialog> {
  var _acknowledged = false;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('vrm-usage-dialog'),
      title: const Text('确认模型来源与许可'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '应用与服务器不校验模型授权。请确保你有权使用与分发该模型；'
            '风险由上传者承担。',
          ),
          const SizedBox(height: 8),
          const Text('导入仍会做技术安全检查（文件结构、外部资源、纹理上限），但不会替你判断版权。'),
          const SizedBox(height: 12),
          CheckboxListTile(
            key: const Key('vrm-usage-ack'),
            value: _acknowledged,
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            onChanged: (value) => setState(() => _acknowledged = value ?? false),
            title: const Text('我确认有权使用该模型，并同意仅保存在本人设备本机'),
            subtitle: const Text('模型文件只保存在本机；不会随安装包、备份或聊天附件分发。'),
          ),
        ],
      ),
      actions: [
        TextButton(
          key: const Key('vrm-usage-cancel'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('vrm-usage-continue'),
          onPressed: _acknowledged ? () => Navigator.of(context).pop(true) : null,
          child: const Text('继续导入'),
        ),
      ],
    );
  }
}
