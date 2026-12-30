import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../../platform/native_platform.dart';
import 'public_vrm_service.dart';

/// Account-level public VRM management: consent-gated chunked upload, per-asset
/// visibility, deletion and the account-level public-avatar selection.
/// The selection is independent of the per-device active avatar (FR-38 fallback).
class PublicVrmPanel extends StatefulWidget {
  const PublicVrmPanel({
    super.key,
    required this.service,
    this.pickFile,
    this.readFile,
    this.allowPicker = true,
    this.isActive,
  });

  final PublicVrmService service;

  /// App-lock users can still revoke visibility without launching a picker.
  final bool allowPicker;
  final bool Function()? isActive;
  final Future<PickedAttachment?> Function()? pickFile;

  /// Reads the picked file; defaults to the real file system. Tests inject bytes.
  final Future<Uint8List> Function(PickedAttachment picked)? readFile;

  @override
  State<PublicVrmPanel> createState() => _PublicVrmPanelState();
}

class _PublicVrmPanelState extends State<PublicVrmPanel> {
  List<VrmPublicAsset> _assets = const [];
  PublicVrmSelection? _selection;
  bool _consent = false;
  bool _uploading = false;
  bool _picking = false;
  bool _loading = true;
  bool get _active => mounted && (widget.isActive?.call() ?? true);

  @override
  void dispose() {
    _cancel?.cancel();
    super.dispose();
  }

  String? _error;
  VrmUploadProgress? _progress;
  VrmUploadCancellation? _cancel;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final assets = await widget.service.ownAssets();
      if (!_active) return;
      final selection = await widget.service.selection();
      if (!_active) return;
      setState(() {
        _error = null;
        _loading = false;
        _assets = assets;
        _selection = selection;
      });
    } catch (_) {
      if (_active) {
        setState(() {
          _loading = false;
          _error = '无法读取公开形象，请检查连接后重试。';
        });
      }
    }
  }

  void _onProgress(VrmUploadProgress progress) {
    if (!mounted) return;
    setState(() => _progress = progress);
  }

  Future<void> _upload() async {
    if (!_active ||
        !_consent ||
        _uploading ||
        _picking ||
        !widget.allowPicker) {
      return;
    }
    setState(() => _picking = true);
    try {
      await _pickAndUpload();
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _pickAndUpload() async {
    setState(() {
      _error = null;
      _progress = null;
    });
    PickedAttachment? picked;
    try {
      picked =
          await (widget.pickFile?.call() ??
              NativePlatform().pickAttachment('file'));
    } catch (_) {
      if (_active) setState(() => _error = '无法打开文件选择器，请稍后重试。');
      return;
    }
    if (!_active || picked == null || !_consent || !widget.allowPicker) return;
    final Uint8List bytes;
    try {
      bytes =
          await (widget.readFile?.call(picked) ??
              File(picked.path).readAsBytes());
    } catch (_) {
      if (_active) setState(() => _error = '无法读取所选文件，请重新选择。');
      return;
    }
    if (!_active || !_consent || !widget.allowPicker) return;
    if (bytes.isEmpty || bytes.length > VrmPublicLimits.maxModelBytes) {
      setState(() => _error = 'VRM 文件不能超过 64 MiB（当前 ${bytes.length} 字节）');
      return;
    }
    final hash = vrmSha256Hex(bytes);
    setState(() {
      _uploading = true;
      _cancel = VrmUploadCancellation();
    });
    try {
      await widget.service.upload(
        bytes: bytes,
        assetId: hash,
        displayName: picked.name,
        onProgress: _onProgress,
        cancellation: _cancel,
      );
      if (_active) await _refresh();
    } on VrmUploadException catch (error) {
      if (mounted) setState(() => _error = _failureText(error.failure));
    } catch (_) {
      if (_active) setState(() => _error = '操作未能确认，请刷新后查看。');
    } finally {
      if (mounted) {
        setState(() {
          _uploading = false;
          _cancel = null;
          _progress = null;
        });
      }
    }
  }

  Future<void> _setVisibility(
    VrmPublicAsset asset,
    VrmAssetVisibility visibility,
  ) async {
    try {
      await widget.service.setVisibility(asset, visibility);
      if (_active) await _refresh();
    } catch (_) {
      if (_active) setState(() => _error = '操作未能确认，请刷新后查看。');
    }
  }

  Future<void> _select(VrmPublicAsset asset) async {
    try {
      await widget.service.selectPublic(asset);
      if (_active) await _refresh();
    } catch (_) {
      if (_active) setState(() => _error = '操作未能确认，请刷新后查看。');
    }
  }

  Future<void> _delete(VrmPublicAsset asset) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除已上传的形象？'),
        content: const Text('好友将无法再读取这个模型。删除无法撤销，本机导入的文件会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('public-vrm-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!_active || confirmed != true) return;
    try {
      await widget.service.deleteAsset(asset);
      if (_active) await _refresh();
    } catch (_) {
      if (_active) setState(() => _error = '操作未能确认，请刷新后查看。');
    }
  }

  Future<void> _clearSelection() async {
    try {
      await widget.service.clearPublic();
      if (_active) await _refresh();
    } catch (_) {
      if (_active) setState(() => _error = '取消公开未能确认，请刷新后查看。');
    }
  }

  String _failureText(VrmUploadFailure failure) {
    return switch (failure) {
      VrmUploadFailure.fileTooLarge => 'VRM 文件不能超过 64 MiB。',
      VrmUploadFailure.assetIdInvalid => '资产标识非法。',
      VrmUploadFailure.displayNameTooLong => '显示名过长。',
      VrmUploadFailure.quotaExceeded => '超出宿主配额（≤64 MiB/模型、≤10 个、≤2 GiB/账号）。',
      VrmUploadFailure.chunkRejected => '分片被拒绝，请重试。',
      VrmUploadFailure.shaMismatch => '哈希校验失败，已丢弃该模型。',
      VrmUploadFailure.network => '网络失败，请重试。',
      VrmUploadFailure.cancelled => '上传已取消。',
      VrmUploadFailure.server => '宿主拒绝请求。',
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('公开 VRM（好友可见）')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('服务器不校验授权，风险由上传者承担', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  const Text('上传的 VRM 仅对你和你的好友可见；不会进入聊天附件、备份或导出。'),
                  CheckboxListTile(
                    key: const Key('public-vrm-consent'),
                    value: _consent,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    onChanged: widget.allowPicker && !_picking && !_uploading
                        ? (value) => setState(() => _consent = value == true)
                        : null,
                    title: const Text('我确认我有权上传并公开此模型'),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          if (!widget.allowPicker) const Text('应用锁已开启，无法使用系统文件选择器。仍可管理已上传形象。'),
          FilledButton.icon(
            key: const Key('public-vrm-upload'),
            onPressed:
                widget.allowPicker && _consent && !_picking && !_uploading
                ? _upload
                : null,
            icon: const Icon(Icons.upload_file),
            label: Text(
              _uploading
                  ? '上传中…'
                  : _picking
                  ? '正在读取…'
                  : '选择并上传 VRM',
            ),
          ),
          if (_uploading) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(value: _progress?.fraction),
            const SizedBox(height: 4),
            Text(
              _progress == null
                  ? '准备上传…'
                  : '${_progress!.phase.name} · 第 ${_progress!.attempt} 次尝试 · 分片 ${_progress!.uploadedChunks}/${_progress!.totalChunks}',
            ),
            TextButton(
              onPressed: () => _cancel?.cancel(),
              child: const Text('取消上传'),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error!,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          const Divider(height: 24),
          if (_selection != null && _selection!.enabled) ...[
            Text('当前公开形象（账号级）', style: theme.textTheme.titleSmall),
            Text(
              'modelId：${_selection!.ref.modelId}\nassetId：${_selection!.ref.assetId}',
            ),
            TextButton.icon(
              onPressed: _clearSelection,
              icon: const Icon(Icons.visibility_off),
              label: const Text('取消公开'),
            ),
            const Divider(height: 24),
          ],
          Text(
            '我的 VRM 资产（${_assets.length}）',
            style: theme.textTheme.titleSmall,
          ),
          for (final asset in _assets) ...[
            Card(
              key: Key('public-vrm-asset-${asset.assetId}'),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(asset.displayName ?? asset.assetId),
                    Text(
                      '${(asset.sizeBytes / 1048576).toStringAsFixed(2)} MiB · ${asset.visibility == VrmAssetVisibility.friends ? '好友可见' : '仅自己'}',
                    ),
                    Wrap(
                      spacing: 4,
                      children: [
                        IconButton(
                          tooltip:
                              asset.visibility == VrmAssetVisibility.friends
                              ? '设为私有'
                              : '设为好友可见',
                          icon: Icon(
                            asset.visibility == VrmAssetVisibility.friends
                                ? Icons.people
                                : Icons.person,
                          ),
                          onPressed: () => _setVisibility(
                            asset,
                            asset.visibility == VrmAssetVisibility.friends
                                ? VrmAssetVisibility.private
                                : VrmAssetVisibility.friends,
                          ),
                        ),
                        IconButton(
                          tooltip: '设为公开形象',
                          icon: const Icon(Icons.public),
                          onPressed: () => _select(asset),
                        ),
                        IconButton(
                          tooltip: '删除',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _delete(asset),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (_loading)
            const LinearProgressIndicator()
          else if (_assets.isEmpty && _error == null)
            const Text('还没有上传过 VRM。'),
          if (_error != null)
            TextButton.icon(
              onPressed: _refresh,
              icon: const Icon(Icons.refresh),
              label: const Text('刷新公开形象'),
            ),
        ],
      ),
    );
  }
}
