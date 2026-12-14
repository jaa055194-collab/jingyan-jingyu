import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/owner_memory_library_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// 每 AI 只读「记忆库」页面。
///
/// 只读：页面只发 GET，不产生任何写请求，也不做本机缓存；切换 AI、账号或
/// 锁屏后立即清空。未交付的层显示「未接入」，不显示 0。
class MemoryLibraryScreen extends StatefulWidget {
  const MemoryLibraryScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
    this.onOpenAutoMemory,
  });

  final OwnerMemoryLibraryApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Opens this AI's configuration, where 「自动记忆」 lives. Null keeps the
  /// unauthorized state as honest text without a dead button.
  final VoidCallback? onOpenAutoMemory;

  @override
  State<MemoryLibraryScreen> createState() => _MemoryLibraryScreenState();
}

class _MemoryLibraryScreenState extends State<MemoryLibraryScreen> {
  MemoryLibraryContext? _context;
  MemoryLibraryHealth? _health;
  MemoryLibrarySection? _memories;
  MemoryLibrarySummarySection? _summaries;
  bool _summariesUnauthorized = false;
  bool _summariesFailed = false;
  bool _loading = false;
  bool _failed = false;
  bool _unauthorized = false;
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
  void didUpdateWidget(MemoryLibraryScreen oldWidget) {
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
      _context = null;
      _health = null;
      _memories = null;
      _summaries = null;
      _summariesUnauthorized = false;
      _summariesFailed = false;
      _loading = false;
      _failed = false;
      _unauthorized = false;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  void _clear() {
    _context = null;
    _health = null;
    _memories = null;
    _summaries = null;
    _summariesUnauthorized = false;
    _summariesFailed = false;
    _loading = false;
    _failed = false;
    _unauthorized = false;
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading || !_sessionMatches) {
      return;
    }
    setState(() {
      _clear();
      _loading = true;
    });
    try {
      final context = await api.context(aiId);
      final health = await api.health(aiId);
      final memories = await api.memories(aiId);
      MemoryLibrarySummarySection? summaries;
      var summariesUnauthorized = false;
      var summariesFailed = false;
      try {
        summaries = await api.summaries(aiId);
      } on HostRequestException catch (error) {
        if (error.failure.code == FailureCode.forbidden) {
          summariesUnauthorized = true;
        } else {
          summariesFailed = true;
        }
      } catch (_) {
        summariesFailed = true;
      }
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _context = context;
        _health = health;
        _memories = memories;
        _summaries = summaries;
        _summariesUnauthorized = summariesUnauthorized;
        _summariesFailed = summariesFailed;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _clear();
        _unauthorized = error.failure.code == FailureCode.forbidden;
        _failed = !_unauthorized;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _clear();
        _failed = true;
      });
    }
  }

  Future<void> _loadMore() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final section = _memories;
    if (api == null || aiId == null || section == null || _busy ||
        section.nextAfter == null || !_sessionMatches) {
      return;
    }
    setState(() => _busy = true);
    try {
      final next = await api.memories(aiId, after: section.nextAfter);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _memories = MemoryLibrarySection(
          available: section.available,
          reason: section.reason,
          items: [...section.items, ...next.items],
          nextAfter: next.nextAfter,
        );
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadMoreSummaries() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final section = _summaries;
    if (api == null || aiId == null || section == null || _busy ||
        section.nextAfter == null || !_sessionMatches) {
      return;
    }
    setState(() => _busy = true);
    try {
      final next = await api.summaries(aiId, after: section.nextAfter);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _summaries = MemoryLibrarySummarySection(
          available: section.available,
          reason: section.reason,
          items: [...section.items, ...next.items],
          nextAfter: next.nextAfter,
        );
      });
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
          widget.aiDisplayName == null
              ? '记忆库'
              : '记忆库 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('memory-library-refresh'),
            tooltip: '刷新',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches ? _body(context, bound) : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('memory-library-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '记忆库已清除',
    detail: '登录、锁定或账号已变化；内容已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return const Center(
        key: ValueKey('memory-library-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取记忆库'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('memory-library-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '记忆库需要接入宿主连接；离线时不显示任何内容，也不做本机缓存。',
      );
    }
    if (_unauthorized) {
      return CompanionStatusPanel(
        panelKey: const Key('memory-library-unauthorized'),
        icon: Icons.lock_outline_rounded,
        title: '还没有开启自动记忆',
        detail:
            '这个 AI 的「自动记忆」没有开启（或开启后接收条件变了），所以记忆库是空的。'
            '开启后她才会把你们的私聊记进记忆库；位置：AI 配置 → 高级配置 → 自动记忆。'
            '页面不显示任何条目或计数。',
        action: widget.onOpenAutoMemory == null
            ? null
            : FilledButton.tonal(
                key: const Key('memory-library-open-auto-memory'),
                onPressed: widget.onOpenAutoMemory,
                child: const Text('去开启自动记忆'),
              ),
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('memory-library-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取记忆库',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('memory-library-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final context_ = _context;
    final health = _health;
    final memories = _memories;
    final summaries = _summaries;
    if (context_ == null || health == null || memories == null) {
      return const SizedBox.shrink();
    }
    return ListView(
      key: const Key('memory-library-body'),
      padding: EdgeInsets.zero,
      children: [
        const CompanionHint(
          '只读页面：不产生任何写请求，也不做本机缓存。'
          '未交付的层显示「未接入」，不显示 0。',
        ),
        JySlab(
          key: const Key('memory-library-context'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('上下文用量', style: Theme.of(context).textTheme.titleSmall),
              Text(
                '近期消息 ${context_.recentMessages} 条 · ${_size(context_.recentBytes)}；'
                '长期记忆 ${_size(context_.memoryBytes)}。',
              ),
              Text(
                '口径：按字节统计（${context_.window}）；token 计数${context_.tokenAccounting == 'unavailable' ? '未接入' : context_.tokenAccounting}。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.sm),
        JySlab(
          key: const Key('memory-library-health'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('对话健康度', style: Theme.of(context).textTheme.titleSmall),
              for (final gate in health.gates)
                Padding(
                  key: Key('memory-library-gate-${gate.id}'),
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text('${_gateLabel(gate.id)}：${_stateLabel(gate.state)}（${gate.reason}）'),
                ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.sm),
        JySlab(
          key: const Key('memory-library-memories'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('长期记忆', style: Theme.of(context).textTheme.titleSmall),
              if (!memories.available)
                const Text('未接入')
              else if (memories.items.isEmpty)
                const Text('暂无已授权的长期记忆。')
              else
                for (final item in memories.items)
                  ListTile(
                    key: Key('memory-library-item-${item.id}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(item.preview),
                    subtitle: Text('${item.status} · ${item.tier} · ${item.createdAt}'),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => MemoryLibraryDetailScreen(
                          api: widget.api,
                          aiAccountId: widget.aiAccountId,
                          memoryId: item.id,
                          sessionContext: widget.sessionContext,
                          sessionChanges: widget.sessionChanges,
                        ),
                      ),
                    ),
                  ),
              if (memories.nextAfter != null)
                TextButton(
                  key: const Key('memory-library-load-more'),
                  onPressed: _busy ? null : _loadMore,
                  child: const Text('读取更多'),
                ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.sm),
        JySlab(
          key: const Key('memory-library-summaries'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('情景摘要', style: Theme.of(context).textTheme.titleSmall),
              if (_summariesUnauthorized)
                const Text(
                  '未授权：摘要开关未开启或已失效；不显示任何条目或计数。',
                  key: Key('memory-library-summaries-unauthorized'),
                )
              else if (_summariesFailed)
                const Text(
                  '读取失败，请稍后手动重试。',
                  key: Key('memory-library-summaries-failed'),
                )
              else if (summaries == null || !summaries.available)
                Text(
                  '未接入${summaries?.reason == null ? '' : '（${summaries!.reason}）'}',
                  key: const Key('memory-library-summaries-not-connected'),
                )
              else if (summaries.items.isEmpty)
                const Text('暂无情景摘要。')
              else
                for (final item in summaries.items)
                  ListTile(
                    key: Key('memory-library-summary-${item.summaryId}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(item.preview),
                    subtitle: Text(
                      '${item.status} · ${item.kind} · 来源 ${item.sourceCount} 条 · ${item.recordedAt}',
                    ),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => MemoryLibrarySummaryDetailScreen(
                          api: widget.api,
                          aiAccountId: widget.aiAccountId,
                          summaryId: item.summaryId,
                        ),
                      ),
                    ),
                  ),
              if (summaries?.nextAfter != null)
                TextButton(
                  key: const Key('memory-library-summaries-load-more'),
                  onPressed: _busy ? null : _loadMoreSummaries,
                  child: const Text('读取更多'),
                ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.xxl),
      ],
    );
  }

  static String _size(int bytes) =>
      bytes < 1024 ? '$bytes B' : '${(bytes / 1024).toStringAsFixed(1)} KB';

  static String _gateLabel(String id) => switch (id) {
    'memory_capture' => '记忆采集',
    'memory_inject' => '记忆注入',
    'semantic_ranking' => '语义排序',
    'about_me_context' => '关于我',
    'history_context' => '近期历史',
    'recall' => '召回',
    'summaries' => '摘要',
    _ => id,
  };

  static String _stateLabel(String state) => switch (state) {
    'granted' => '已授权',
    'denied' => '未授权',
    'not_connected' => '未接入',
    _ => state,
  };
}

/// 只读详情：重新鉴权后显示正文、状态与来源句柄（不含原文）。
class MemoryLibraryDetailScreen extends StatefulWidget {
  const MemoryLibraryDetailScreen({
    super.key,
    this.api,
    this.aiAccountId,
    required this.memoryId,
    this.sessionContext,
    this.sessionChanges,
  });

  final OwnerMemoryLibraryApi? api;
  final String? aiAccountId;
  final String memoryId;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<MemoryLibraryDetailScreen> createState() =>
      _MemoryLibraryDetailScreenState();
}

class _MemoryLibraryDetailScreenState extends State<MemoryLibraryDetailScreen> {
  MemoryLibraryDetail? _detail;
  bool _loading = false;
  bool _failed = false;
  bool _unauthorized = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
      _unauthorized = false;
    });
    try {
      final detail = await api.memory(aiId, widget.memoryId);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _unauthorized = error.failure.code == FailureCode.forbidden;
        _failed = !_unauthorized;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    return Scaffold(
      appBar: AppBar(title: const Text('记忆详情')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _loading
              ? const Center(
                  key: ValueKey('memory-library-detail-loading'),
                  child: JyBusyIndicator(label: '正在读取详情'),
                )
              : _unauthorized
                  ? CompanionStatusPanel(
                      panelKey: const Key('memory-library-detail-unauthorized'),
                      icon: Icons.lock_outline_rounded,
                      title: '尚未授权',
                      detail: '授权已失效；页面不显示任何正文或来源。',
                    )
                  : _failed || detail == null
                      ? CompanionStatusPanel(
                          panelKey: const Key('memory-library-detail-failed'),
                          tone: StatusTone.error,
                          icon: Icons.cloud_off_rounded,
                          title: '没能读取详情',
                          detail: '读取失败，请稍后手动重试。',
                        )
                      : ListView(
                          key: const Key('memory-library-detail'),
                          children: [
                            JySlab(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(detail.text),
                                  const SizedBox(height: JySpace.sm),
                                  Text(
                                    '${detail.status} · ${detail.tier} · ${detail.evidence} · ${detail.createdAt}',
                                    style: Theme.of(context).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: JySpace.sm),
                            JySlab(
                              key: const Key('memory-library-detail-sources'),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '来源句柄 ${detail.sourceCount} 条（不含原文）',
                                    style: Theme.of(context).textTheme.titleSmall,
                                  ),
                                  for (final source in detail.sources)
                                    Text('${source.sentAt} · ${source.messageId}'),
                                ],
                              ),
                            ),
                          ],
                        ),
        ),
      ),
    );
  }
}

/// 只读摘要详情：重新鉴权后显示正文、状态与来源句柄（不含原文）。
class MemoryLibrarySummaryDetailScreen extends StatefulWidget {
  const MemoryLibrarySummaryDetailScreen({
    super.key,
    this.api,
    this.aiAccountId,
    required this.summaryId,
  });

  final OwnerMemoryLibraryApi? api;
  final String? aiAccountId;
  final String summaryId;

  @override
  State<MemoryLibrarySummaryDetailScreen> createState() =>
      _MemoryLibrarySummaryDetailScreenState();
}

class _MemoryLibrarySummaryDetailScreenState
    extends State<MemoryLibrarySummaryDetailScreen> {
  MemoryLibrarySummaryDetail? _detail;
  bool _loading = false;
  bool _failed = false;
  bool _unauthorized = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
      _unauthorized = false;
    });
    try {
      final detail = await api.summary(aiId, widget.summaryId);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _unauthorized = error.failure.code == FailureCode.forbidden;
        _failed = !_unauthorized;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    return Scaffold(
      appBar: AppBar(title: const Text('摘要详情')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _loading
              ? const Center(
                  key: ValueKey('memory-library-summary-detail-loading'),
                  child: JyBusyIndicator(label: '正在读取摘要'),
                )
              : _unauthorized
                  ? CompanionStatusPanel(
                      panelKey: const Key(
                        'memory-library-summary-detail-unauthorized',
                      ),
                      icon: Icons.lock_outline_rounded,
                      title: '尚未授权',
                      detail: '授权已失效；页面不显示任何正文或来源。',
                    )
                  : _failed || detail == null
                      ? CompanionStatusPanel(
                          panelKey: const Key(
                            'memory-library-summary-detail-failed',
                          ),
                          tone: StatusTone.error,
                          icon: Icons.cloud_off_rounded,
                          title: '没能读取摘要',
                          detail: '读取失败，请稍后手动重试。',
                        )
                      : ListView(
                          key: const Key('memory-library-summary-detail'),
                          children: [
                            JySlab(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(detail.text),
                                  const SizedBox(height: JySpace.sm),
                                  Text(
                                    '${detail.status} · ${detail.kind} · v${detail.version} · ${detail.recordedAt}',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: JySpace.sm),
                            JySlab(
                              key: const Key(
                                'memory-library-summary-detail-sources',
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '来源句柄 ${detail.sourceCount} 条（不含原文）',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleSmall,
                                  ),
                                  for (final source in detail.sources)
                                    Text('${source.sentAt} · ${source.messageId}'),
                                ],
                              ),
                            ),
                          ],
                        ),
        ),
      ),
    );
  }
}
