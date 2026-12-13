import 'package:material_ui/material_ui.dart';

import '../../net/owner_history_context_api.dart';

/// 每 AI「把近期对话交给模型」开关卡：默认开、每 AI 可关，首次开启/升级
/// 披露「开启后近期对话会交给模型」。只读开关，不展示任何消息正文。
class OwnerHistoryContextSection extends StatefulWidget {
  const OwnerHistoryContextSection({
    super.key,
    required this.api,
    required this.profile,
    required this.aiLabel,
    required this.isCurrent,
    required this.canContactHost,
  });

  final OwnerHistoryContextApi api;
  final String profile;
  final String aiLabel;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  @override
  State<OwnerHistoryContextSection> createState() =>
      _OwnerHistoryContextSectionState();
}

class _OwnerHistoryContextSectionState
    extends State<OwnerHistoryContextSection> {
  OwnerHistoryContextSettings? _settings;
  bool _loading = false;
  bool _busy = false;
  bool _failed = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant OwnerHistoryContextSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profile != widget.profile) {
      setState(() {
        _settings = null;
        _notice = null;
        _failed = false;
      });
      _load();
    }
  }

  Future<void> _load() async {
    if (!widget.canContactHost() || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final settings = await widget.api.read(widget.profile);
      if (!mounted || !widget.isCurrent()) return;
      setState(() {
        _settings = settings;
        _failed = false;
      });
    } catch (_) {
      if (!mounted || !widget.isCurrent()) return;
      setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle(bool enabled) async {
    final current = _settings;
    if (current == null || _busy) return;
    if (enabled && !current.enabled) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          key: const Key('history-context-disclosure'),
          title: const Text('把近期对话交给模型？'),
          content: const Text(
            '开启后近期对话会交给模型。\n\n'
            '只包含已发布的完整问答轮次；撤回、编辑或未配对的消息不会进入。'
            '关闭后这个 AI 的对话不再附带历史。',
          ),
          actions: [
            TextButton(
              key: const Key('history-context-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('history-context-confirm'),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('确认开启'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted || !widget.isCurrent()) return;
    }
    setState(() => _busy = true);
    try {
      final saved = await widget.api.write(
        widget.profile,
        expectedRevision: current.revision,
        enabled: enabled,
      );
      if (!mounted || !widget.isCurrent()) return;
      setState(() {
        _settings = saved;
        _failed = false;
        _notice = enabled
            ? '已开启：这个 AI 的对话会附带近期对话。'
            : '已关闭：这个 AI 的对话不再附带历史。';
      });
    } catch (_) {
      if (!mounted || !widget.isCurrent()) return;
      setState(
        () => _notice = '开关保存失败或结果未知，请重新读取后重试；不会自动重试。',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final settings = _settings;
    return Card(
      key: const Key('history-context-card'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: settings == null
            ? Text(
                _failed
                    ? '暂时无法读取「把近期对话交给模型」开关，请重新读取后重试。'
                    : '正在读取对话历史开关…',
                key: const Key('history-context-status'),
                style: text.bodyMedium,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    key: const Key('history-context-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('把近期对话交给模型'),
                    subtitle: Text(
                      settings.enabled
                          ? '已开启：近期对话会交给模型。'
                          : '已关闭：这个 AI 的对话不再附带历史。',
                    ),
                    value: settings.enabled,
                    onChanged: _busy ? null : (value) => _toggle(value),
                  ),
                  if (settings.defaults)
                    Text(
                      '当前为默认开启（尚未显式确认）。开启后近期对话会交给模型；不需要可随时关闭。',
                      key: const Key('history-context-default-note'),
                      style: text.bodySmall,
                    ),
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _notice!,
                        key: const Key('history-context-notice'),
                        style: text.bodySmall,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}
