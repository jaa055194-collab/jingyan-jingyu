import 'package:material_ui/material_ui.dart';

import '../../net/owner_recall_authorization_api.dart';

/// 每 AI 召回授权开关卡：默认关、每 AI 独立授权，开启需二次确认并展示披露
/// 文案。只读开关，不展示任何证据正文。
class OwnerRecallAuthorizationSection extends StatefulWidget {
  const OwnerRecallAuthorizationSection({
    super.key,
    required this.api,
    required this.profile,
    required this.aiLabel,
    required this.isCurrent,
    required this.canContactHost,
  });

  final OwnerRecallAuthorizationApi api;
  final String profile;
  final String aiLabel;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  @override
  State<OwnerRecallAuthorizationSection> createState() =>
      _OwnerRecallAuthorizationSectionState();
}

class _OwnerRecallAuthorizationSectionState
    extends State<OwnerRecallAuthorizationSection> {
  OwnerRecallAuthorizationSettings? _settings;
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
  void didUpdateWidget(covariant OwnerRecallAuthorizationSection oldWidget) {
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
          key: const Key('recall-auth-disclosure'),
          title: const Text('允许该 AI 检索你的历史与记忆？'),
          content: const Text(
            '开启后该 AI 会在回复前检索你的历史与记忆；仅本机处理，'
            '远程能力仍默认关闭。\n\n'
            '关闭后该 AI 立即停止检索；每项用途仍各自独立授权。',
          ),
          actions: [
            TextButton(
              key: const Key('recall-auth-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('recall-auth-confirm'),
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
            ? '已开启：该 AI 会在回复前检索你的历史与记忆。'
            : '已关闭：该 AI 不再检索你的历史与记忆。';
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
      key: const Key('recall-auth-card'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: settings == null
            ? Text(
                _failed
                    ? '暂时无法读取「允许该 AI 检索我的历史与记忆」开关，请重新读取后重试。'
                    : '正在读取召回授权开关…',
                key: const Key('recall-auth-status'),
                style: text.bodyMedium,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    key: const Key('recall-auth-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('允许该 AI 检索我的历史与记忆'),
                    subtitle: Text(
                      settings.enabled
                          ? '已开启：该 AI 会在回复前检索你的历史与记忆。'
                          : '已关闭：该 AI 不会检索你的历史与记忆。',
                    ),
                    value: settings.enabled,
                    onChanged: _busy ? null : (value) => _toggle(value),
                  ),
                  if (settings.defaults)
                    Text(
                      '当前为默认关闭。开启后该 AI 会在回复前检索你的历史与记忆；'
                      '仅本机处理，远程能力仍默认关闭。',
                      key: const Key('recall-auth-default-note'),
                      style: text.bodySmall,
                    ),
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _notice!,
                        key: const Key('recall-auth-notice'),
                        style: text.bodySmall,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}
