import 'package:material_ui/material_ui.dart';

import '../../net/owner_image_vision_api.dart';

/// 每 AI 图片视觉授权卡：默认关、仅本机处理、远程默认关闭；开启需二次确认
/// 并回传披露确认。只读开关，不展示任何图片、描述或模型输出。
class OwnerImageVisionSection extends StatefulWidget {
  const OwnerImageVisionSection({
    super.key,
    required this.api,
    required this.profile,
    required this.aiLabel,
    required this.isCurrent,
    required this.canContactHost,
  });

  final OwnerImageVisionApi api;
  final String profile;
  final String aiLabel;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  @override
  State<OwnerImageVisionSection> createState() =>
      _OwnerImageVisionSectionState();
}

class _OwnerImageVisionSectionState extends State<OwnerImageVisionSection> {
  OwnerImageVisionSettings? _settings;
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
  void didUpdateWidget(covariant OwnerImageVisionSection oldWidget) {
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
          key: const Key('image-vision-disclosure'),
          title: const Text('允许该 AI 查看我发的图片？'),
          content: const Text(
            '图片只在本机处理；远程视觉服务默认关闭，开启需单独授权并可能产生费用。\n\n'
            '开启后，本会话的图片会在本轮临时交给视觉接收方处理；'
            '描述仅本轮使用、不写长期记忆，撤回或撤权后立即失效。',
          ),
          actions: [
            TextButton(
              key: const Key('image-vision-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('image-vision-confirm'),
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
        acknowledgeDisclosure: enabled,
      );
      if (!mounted || !widget.isCurrent()) return;
      setState(() {
        _settings = saved;
        _failed = false;
        _notice = enabled
            ? '已开启：该 AI 会在本轮临时查看你发的图片。'
            : '已关闭：该 AI 不再查看你发的图片。';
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
      key: const Key('image-vision-card'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: settings == null
            ? Text(
                _failed
                    ? '暂时无法读取「允许该 AI 查看我发的图片」开关，请重新读取后重试。'
                    : '正在读取图片视觉授权开关…',
                key: const Key('image-vision-status'),
                style: text.bodyMedium,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    key: const Key('image-vision-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('允许该 AI 查看我发的图片'),
                    subtitle: Text(
                      settings.enabled
                          ? '已开启：该 AI 会在本轮临时查看你发的图片。'
                          : '已关闭：该 AI 不会查看你发的图片。',
                    ),
                    value: settings.enabled,
                    onChanged: _busy ? null : (value) => _toggle(value),
                  ),
                  Text(
                    '图片只在本机处理；远程视觉服务默认关闭，开启需单独授权并可能产生费用。',
                    key: const Key('image-vision-disclosure-note'),
                    style: text.bodySmall,
                  ),
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _notice!,
                        key: const Key('image-vision-notice'),
                        style: text.bodySmall,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}
