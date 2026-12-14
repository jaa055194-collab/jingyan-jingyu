import 'package:material_ui/material_ui.dart';

import '../../net/owner_diary_material_api.dart';

/// 每 AI「日记素材」卡：两个独立开关——写日记时是否读取她的行程、是否读取
/// 当天的聊天记录。默认都关；开启需二次确认并如实披露「这些内容会交给写日记
/// 所用的模型服务」。只读写开关，不展示任何正文。
class DiaryMaterialSection extends StatefulWidget {
  const DiaryMaterialSection({
    super.key,
    required this.api,
    required this.aiAccountId,
    required this.isCurrent,
    required this.canContactHost,
  });

  final OwnerDiaryMaterialApi api;
  final String aiAccountId;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  @override
  State<DiaryMaterialSection> createState() => _DiaryMaterialSectionState();
}

class _DiaryMaterialSectionState extends State<DiaryMaterialSection> {
  OwnerDiaryMaterialSettings? _settings;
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
  void didUpdateWidget(covariant DiaryMaterialSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.aiAccountId != widget.aiAccountId) {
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
      final settings = await widget.api.read(widget.aiAccountId);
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

  Future<bool> _confirm({
    required Key dialogKey,
    required String title,
    required String body,
  }) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: dialogKey,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            key: const Key('diary-material-cancel'),
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('diary-material-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认开启'),
          ),
        ],
      ),
    );
    return approved == true && mounted && widget.isCurrent();
  }

  Future<void> _write({
    required bool readItinerary,
    required bool readChat,
    required String doneNotice,
  }) async {
    final current = _settings;
    if (current == null || _busy) return;
    setState(() => _busy = true);
    try {
      final saved = await widget.api.write(
        widget.aiAccountId,
        expectedRevision: current.revision,
        readItinerary: readItinerary,
        readChat: readChat,
      );
      if (!mounted || !widget.isCurrent()) return;
      setState(() {
        _settings = saved;
        _failed = false;
        _notice = doneNotice;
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

  Future<void> _toggleItinerary(bool value) async {
    final current = _settings;
    if (current == null || _busy) return;
    if (value && !current.readItinerary) {
      final approved = await _confirm(
        dialogKey: const Key('diary-material-itinerary-disclosure'),
        title: '让日记读取她的行程？',
        body:
            '开启后，写日记时会把她当天的行程（时间、活动、地点、备注）交给'
            '写日记所用的模型服务。\n\n关闭后立即停止；两个开关互相独立。',
      );
      if (!approved) return;
    }
    await _write(
      readItinerary: value,
      readChat: current.readChat,
      doneNotice: value ? '已开启：日记会读取她的行程。' : '已关闭：日记不再读取她的行程。',
    );
  }

  Future<void> _toggleChat(bool value) async {
    final current = _settings;
    if (current == null || _busy) return;
    if (value && !current.readChat) {
      final approved = await _confirm(
        dialogKey: const Key('diary-material-chat-disclosure'),
        title: '让日记读取聊天记录？',
        body:
            '开启后，写日记时会把当天你们的私聊（当天最多 24 条，每条截断）交给'
            '写日记所用的模型服务；她可以转述话题，但提示词禁止逐字引用原句。\n\n'
            '关闭后立即停止；两个开关互相独立。',
      );
      if (!approved) return;
    }
    await _write(
      readItinerary: current.readItinerary,
      readChat: value,
      doneNotice: value ? '已开启：日记会读取当天的聊天记录。' : '已关闭：日记不再读取聊天记录。',
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final settings = _settings;
    return Card(
      key: const Key('diary-material-card'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: settings == null
            ? Text(
                _failed
                    ? '暂时无法读取日记素材开关，请重新打开页面后重试。'
                    : '正在读取日记素材开关…',
                key: const Key('diary-material-status'),
                style: text.bodyMedium,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('日记素材', style: text.titleSmall),
                  const SizedBox(height: 4),
                  Text(
                    '默认都关。开启哪一项，写日记时才会把对应内容交给模型。',
                    key: const Key('diary-material-default-note'),
                    style: text.bodySmall,
                  ),
                  SwitchListTile(
                    key: const Key('diary-material-itinerary-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('读取她的行程'),
                    subtitle: Text(
                      settings.readItinerary
                          ? '已开启：日记会读取她当天的行程。'
                          : '已关闭：日记不读取她的行程。',
                    ),
                    value: settings.readItinerary,
                    onChanged: _busy ? null : (value) => _toggleItinerary(value),
                  ),
                  SwitchListTile(
                    key: const Key('diary-material-chat-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('读取聊天记录'),
                    subtitle: Text(
                      settings.readChat
                          ? '已开启：日记会读取当天的私聊（不逐字引用）。'
                          : '已关闭：日记不读取任何聊天内容。',
                    ),
                    value: settings.readChat,
                    onChanged: _busy ? null : (value) => _toggleChat(value),
                  ),
                  if (_notice != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _notice!,
                        key: const Key('diary-material-notice'),
                        style: text.bodySmall,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}
