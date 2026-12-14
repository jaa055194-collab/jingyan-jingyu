import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/owner_meme_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// 每 AI 梗库最小页：列表 + 启停（默认关）。
///
/// 页面只发 GET 与显式启停 PUT；不做本机缓存，切换 AI、账号或锁屏即清空。
/// 开启前显示披露（「仅本机处理，远程服务默认关闭」）并要求二次确认。
class OwnerMemeScreen extends StatefulWidget {
  const OwnerMemeScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final OwnerMemeApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<OwnerMemeScreen> createState() => _OwnerMemeScreenState();
}

class _OwnerMemeScreenState extends State<OwnerMemeScreen> {
  List<MemeItem>? _items;
  bool _loading = false;
  bool _failed = false;
  bool _busy = false;
  bool _sessionInvalid = false;
  late final Object? _openingContext;
  late final Listenable? _sessionChanges;

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    _load();
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _openingContext != null &&
                widget.sessionContext!() == _openingContext);

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) {
      setState(() {
        _sessionInvalid = true;
        _items = null;
        _loading = false;
        _failed = false;
      });
    }
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading || !_sessionMatches) {
      return;
    }
    setState(() {
      _items = null;
      _failed = false;
      _loading = true;
    });
    try {
      final items = await api.list(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = null;
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _toggle(MemeItem item) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || !_sessionMatches) return;
    if (!item.enabled) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          key: const Key('owner-meme-confirm'),
          title: const Text('开启这条梗？'),
          content: const Text('仅本机处理，远程服务默认关闭。开启后它才可能成为主动消息候选。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('owner-meme-confirm-enable'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('确认开启'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || !_sessionMatches) return;
    }
    setState(() => _busy = true);
    try {
      await api.setEnabled(
        aiId,
        item.memeId,
        enabled: !item.enabled,
        expectedRevision: item.revision,
      );
      final items = await api.list(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() => _items = items);
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null ? '梗库' : '梗库 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('owner-meme-refresh'),
            tooltip: '刷新',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: !_sessionMatches
              ? CompanionStatusPanel(
                  panelKey: const Key('owner-meme-session-invalid'),
                  icon: Icons.lock_outline_rounded,
                  title: '内容已清除',
                  detail: '登录、锁定或账号已变化；请重新打开页面。',
                )
              : _body(context, bound),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return const Center(
        key: ValueKey('owner-meme-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取梗库'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('owner-meme-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '梗库需要接入宿主连接；离线时不显示任何内容，也不做本机缓存。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('owner-meme-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取梗库',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('owner-meme-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final items = _items;
    if (items == null) return const SizedBox.shrink();
    return ListView(
      key: const Key('owner-meme-body'),
      padding: EdgeInsets.zero,
      children: [
        const CompanionHint(
          '默认关、每 AI 独立。仅本机处理，远程服务默认关闭；'
          '每条梗有独立冷却窗口与每 AI 每日上限，暂停只影响该条。',
        ),
        JySlab(
          key: const Key('owner-meme-list'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('梗库', style: Theme.of(context).textTheme.titleSmall),
              if (items.isEmpty)
                const Text('暂无梗；没有行即默认关。')
              else
                for (final item in items)
                  ListTile(
                    key: Key('owner-meme-item-${item.memeId}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(item.triggerTerms),
                    subtitle: Text(
                      '${item.responseTemplate} · ${item.enabled ? '已启用' : '未启用'} · '
                      '下次可发起 ${item.nextEligibleAt ?? '现在'}（${item.reason}）',
                    ),
                    trailing: TextButton(
                      key: Key('owner-meme-toggle-${item.memeId}'),
                      onPressed: _busy ? null : () => _toggle(item),
                      child: Text(item.enabled ? '关闭' : '开启'),
                    ),
                  ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.xxl),
      ],
    );
  }
}
