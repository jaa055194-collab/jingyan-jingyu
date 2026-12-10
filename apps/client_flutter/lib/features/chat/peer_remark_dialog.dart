import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_presence.dart';
import 'peer_identity.dart';

/// Opens the private remark editor for one direct-chat peer.
///
/// The remark is stored only on this device for the signed-in account and is
/// never sent to the host, so the dialog says so in plain words. An empty
/// value clears the remark and brings the peer's default name back. A peer
/// whose account id is unknown (a cached chat before the next host read) has
/// nothing to save against, so no dialog is opened.
Future<void> showPeerRemarkDialog(
  BuildContext context, {
  required ShellViewModel model,
  required ShellPeer peer,
}) {
  final String? accountId = peer.accountId;
  if (accountId == null) return Future<void>.value();
  return showDialog<void>(
    context: context,
    builder: (_) => _PeerRemarkDialog(model: model, peer: peer),
  );
}

class _PeerRemarkDialog extends StatefulWidget {
  const _PeerRemarkDialog({required this.model, required this.peer});

  final ShellViewModel model;
  final ShellPeer peer;

  @override
  State<_PeerRemarkDialog> createState() => _PeerRemarkDialogState();
}

class _PeerRemarkDialogState extends State<_PeerRemarkDialog> {
  late final TextEditingController _input = TextEditingController(
    text: widget.peer.remark,
  );
  String? _failure;
  bool _saving = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _save(String value) async {
    final String? problem = peerRemarkError(value.trim());
    if (problem != null) {
      setState(() => _failure = problem);
      return;
    }
    setState(() {
      _failure = null;
      _saving = true;
    });
    try {
      await widget.model.setPeerRemark(widget.peer.accountId!, value);
      if (mounted) Navigator.of(context).pop();
    } on FormatException catch (error) {
      if (!mounted) return;
      setState(() {
        _failure = error.message;
        _saving = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failure = '备注保存失败，请稍后重试';
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final ThemeData theme = Theme.of(context);
    final ShellPeer peer = widget.peer;
    final String defaultName = peer.defaultName.isNotEmpty
        ? peer.defaultName
        : '暂未读取到名称';
    return AlertDialog(
      title: const Text('设置备注'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                JyAvatar(
                  label: peer.displayName.isEmpty ? '?' : peer.displayName,
                  size: 40,
                  kind: peer.isAi ? JyAvatarKind.ai : JyAvatarKind.person,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        peer.isAi ? '默认名称（人格卡）' : '默认名称',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: palette.text2,
                        ),
                      ),
                      Text(
                        defaultName,
                        key: const Key('peer-remark-default-name'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('peer-remark-input'),
              controller: _input,
              autofocus: true,
              enabled: !_saving,
              maxLength: peerRemarkMaxCharacters,
              textInputAction: TextInputAction.done,
              onSubmitted: _saving ? null : _save,
              decoration: const InputDecoration(
                labelText: '备注',
                hintText: '给 TA 起一个只有你能看到的名字',
              ),
            ),
            Text(
              '备注只保存在这台设备上，只有你能看到；清空后恢复默认名称。',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
            if (_failure != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _failure!,
                  key: const Key('peer-remark-error'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            if (_saving)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: LinearProgressIndicator(),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('peer-remark-cancel'),
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (peer.hasRemark)
          TextButton(
            key: const Key('peer-remark-clear'),
            onPressed: _saving ? null : () => _save(''),
            child: const Text('清除备注'),
          ),
        FilledButton(
          key: const Key('peer-remark-save'),
          onPressed: _saving ? null : () => _save(_input.text),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
