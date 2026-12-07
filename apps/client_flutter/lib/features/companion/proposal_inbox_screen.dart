import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/companion_api.dart';
import '../../ui/ui.dart';
import '../moments/generated_image_view.dart';
import 'companion_common.dart';

/// FR-56「统一提议收件箱」页面。
///
/// 聚合关于我档案提议、日记分享、约定候选、便利贴与生图审批待决事项。
/// 未批准不生效，过期自动失效；每条决定独立提交，不自动重试。
class ProposalInboxScreen extends StatefulWidget {
  const ProposalInboxScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.loadImage,
    this.sessionContext,
    this.sessionChanges,
  });

  final CompanionApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Future<Uint8List> Function(String generationId)? loadImage;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<ProposalInboxScreen> createState() => _ProposalInboxScreenState();
}

class _ProposalInboxScreenState extends State<ProposalInboxScreen> {
  InboxSnapshot? _snapshot;
  bool _loading = false;
  bool _failed = false;
  bool _fromCache = false;
  DateTime? _cachedAt;
  String? _notice;
  bool _busy = false;
  late final Object? _openingContext;
  late final Listenable? _sessionChanges;
  bool _sessionInvalid = false;

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    _load();
  }

  @override
  void didUpdateWidget(ProposalInboxScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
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

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _snapshot = null;
      _loading = false;
      _failed = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null ||
        aiId == null ||
        !mounted ||
        _loading ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final snapshot = await api.inbox(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _snapshot = snapshot;
        _fromCache = api.fromCache;
        _cachedAt = api.cachedAt;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _decide(InboxItem item, String decision) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null ||
        aiId == null ||
        _busy ||
        _fromCache ||
        !_sessionMatches) {
      return;
    }
    setState(() => _busy = true);
    try {
      await api.decideInbox(aiId, item.itemId, decision: decision);
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = decision == 'approve'
            ? '已同意「${item.title}」，改动已生效。'
            : '已拒绝「${item.title}」，不会生效。',
      );
      await _load();
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '处理失败，事项仍待决；请稍后手动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<Uint8List> _loadImage(String generationId) async {
    final injected = widget.loadImage;
    if (injected != null) return injected(generationId);
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null) throw StateError('inbox api unavailable');
    return (await api.readDiaryIllustration(aiId, generationId)).bytes;
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '提议收件箱'
              : '提议收件箱 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('inbox-refresh'),
            tooltip: '刷新收件箱',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches
              ? _body(context, bound)
              : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('inbox-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '收件箱已清除',
    detail: '登录、锁定或账号已变化；待决事项已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return Center(
        key: const ValueKey('inbox-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取待决事项'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('inbox-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '待决事项保存在宿主；离线时只展示本机缓存，处理需要连接。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('inbox-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取收件箱',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('inbox-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final snapshot = _snapshot;
    if (snapshot == null) return const SizedBox.shrink();
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final items = snapshot.items;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_fromCache) CompanionOfflineBanner(cachedAt: _cachedAt),
          const CompanionHint(
            '她的所有「需要你决定」事项会集中到这里；未批准不生效，过期自动失效并留审计。'
            '人格 P0 提议与 pending 记忆等其它子域尚未接入。',
          ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('inbox-notice'),
                tone: JyTone.raised,
                child: Text(
                  _notice!,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: Text(
              '待决 ${snapshot.total} 项 · '
              '档案 ${snapshot.counts[InboxItemType.aboutMe] ?? 0} · '
              '日记 ${snapshot.counts[InboxItemType.diaryShare] ?? 0} · '
              '候选约定 ${snapshot.counts[InboxItemType.commitmentCandidate] ?? 0} · '
              '便利贴 ${snapshot.counts[InboxItemType.stickyCandidate] ?? 0} · '
              '生图 ${snapshot.counts[InboxItemType.imageApproval] ?? 0}',
              key: const Key('inbox-counts'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
          if (items.isEmpty)
            CompanionStatusPanel(
              panelKey: const Key('inbox-empty'),
              icon: Icons.task_alt_rounded,
              title: '没有待决事项',
              detail: _fromCache
                  ? '本机缓存里没有待决事项；连上宿主后再确认一次。'
                  : '她目前不需要你决定什么。新的档案提议、日记分享或约定候选会出现在这里。',
            )
          else
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: JySlab(
                      key: Key('inbox-item-${item.itemId}'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              _InboxTypePill(type: item.type),
                              const Spacer(),
                              Text(
                                formatCompanionMoment(item.createdAt),
                                style: text.bodySmall?.copyWith(
                                  color: palette.text3,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: JySpace.sm),
                          Text(
                            item.title,
                            style: text.titleMedium?.copyWith(
                              color: palette.text1,
                            ),
                          ),
                          if (item.detail != null)
                            Padding(
                              padding: const EdgeInsets.only(top: JySpace.xs),
                              child: Text(
                                _detailLabel(item),
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                            ),
                          if (item.imageGenerationId != null)
                            Padding(
                              padding: const EdgeInsets.only(top: JySpace.sm),
                              child: SizedBox(
                                height: 120,
                                child: Ac12GeneratedImage(
                                  boxKey: Key('inbox-image-box-${item.itemId}'),
                                  loadingKey: Key(
                                    'inbox-image-loading-${item.itemId}',
                                  ),
                                  imageKey: Key(
                                    'inbox-image-preview-${item.itemId}',
                                  ),
                                  errorKey: Key(
                                    'inbox-image-error-${item.itemId}',
                                  ),
                                  identity: item.imageGenerationId,
                                  semanticLabel: '宿主生成的审批预览图片',
                                  load: () =>
                                      _loadImage(item.imageGenerationId!),
                                ),
                              ),
                            ),
                          if (item.expiresAt != null)
                            Padding(
                              padding: const EdgeInsets.only(top: JySpace.xs),
                              child: Text(
                                '${formatCompanionMoment(item.expiresAt!)} 前有效',
                                style: text.bodySmall?.copyWith(
                                  color: palette.text3,
                                ),
                              ),
                            ),
                          const SizedBox(height: JySpace.sm),
                          Row(
                            children: [
                              FilledButton.tonal(
                                key: Key('inbox-approve-${item.itemId}'),
                                onPressed: _busy || _fromCache
                                    ? null
                                    : () => _decide(item, 'approve'),
                                child: Text(_approveLabel(item.type)),
                              ),
                              const SizedBox(width: JySpace.sm),
                              TextButton(
                                key: Key('inbox-reject-${item.itemId}'),
                                onPressed: _busy || _fromCache
                                    ? null
                                    : () => _decide(item, 'reject'),
                                child: const Text('拒绝'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }

  static String _detailLabel(InboxItem item) {
    final detail = item.detail!;
    if (item.type == InboxItemType.commitmentCandidate) {
      final parsed = DateTime.tryParse(detail);
      if (parsed != null) return '约定时间：${formatCompanionMoment(parsed)}';
    }
    if (item.type == InboxItemType.stickyCandidate) {
      final kind = switch (item.stickyKind) {
        'todo' => '待办',
        'promise' => '承诺',
        'link' => '链接',
        'idea' => '想法',
        _ => '便利贴',
      };
      return item.stickyDueAt == null
          ? kind
          : '$kind · 到期：${formatCompanionMoment(item.stickyDueAt!)}';
    }
    return detail;
  }

  static String _approveLabel(InboxItemType type) => switch (type) {
    InboxItemType.aboutMe => '同意修改',
    InboxItemType.diaryShare => '让她给我看',
    InboxItemType.commitmentCandidate => '确认约定',
    InboxItemType.stickyCandidate => '确认便利贴',
    InboxItemType.imageApproval => '同意生图',
  };
}

class _InboxTypePill extends StatelessWidget {
  const _InboxTypePill({required this.type});

  final InboxItemType type;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final label = switch (type) {
      InboxItemType.aboutMe => '档案提议',
      InboxItemType.diaryShare => '日记分享',
      InboxItemType.commitmentCandidate => '约定候选',
      InboxItemType.stickyCandidate => '便利贴候选',
      InboxItemType.imageApproval => '生图审批',
    };
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.sm,
        vertical: JySpace.xs,
      ),
      decoration: BoxDecoration(
        color: palette.emberSoft,
        borderRadius: BorderRadius.circular(JyRadius.sm),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: palette.onEmberSoft),
      ),
    );
  }
}
