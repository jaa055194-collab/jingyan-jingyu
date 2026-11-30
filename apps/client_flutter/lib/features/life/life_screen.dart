import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/life_api.dart';
import '../../ui/ui.dart';

/// 「她的生活」页面（FR-42 / 人格框架 v2.1 §4）。
///
/// 只展示宿主回执里她真实的生活：此刻在干嘛、在哪、在线状态、今日日程、
/// 今天的小事、爱好进度和跟你有关的跟进。宿主不可达时展示本机上次成功读取
/// 的只读缓存并明确标注；没有缓存时如实说明「离线时她暂停」，绝不补造。
/// 不提供设置入口：入口由 shell/设置页接线，本页只读（「看看细节」是宿主
/// 按需补一次并永久存储的既有只读语义）。
class LifeScreen extends StatefulWidget {
  const LifeScreen({
    super.key,
    this.api,
    this.aiProfileId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
    this.now,
  });

  /// 宿主访问层；为空表示没有连接宿主，页面显示诚实未连接态。
  final LifeApi? api;

  /// 要查看的 AI 档案 id。
  final String? aiProfileId;

  /// 显示用的名字。
  final String? aiDisplayName;

  /// 一个非空的运行时会话标识；会话变化后旧回执立即作废。
  final Object? Function()? sessionContext;

  /// shell 在锁屏/切换账号等会话变化时通知。
  final Listenable? sessionChanges;

  /// 测试注入的当前时间；为空用设备本地时间。
  final DateTime Function()? now;

  @override
  State<LifeScreen> createState() => _LifeScreenState();
}

class _LifeScreenState extends State<LifeScreen> {
  LifeSnapshot? _snapshot;
  LifePlan? _plan;
  LifeDetail? _detail;
  bool _loading = false;
  bool _offline = false;
  bool _lifeFailed = false;
  bool _planFailed = false;
  bool _planLoading = false;
  bool _detailLoading = false;
  bool _detailFailed = false;
  DateTime? _cachedAt;
  String? _notice;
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
  void didUpdateWidget(LifeScreen oldWidget) {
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

  bool get _bound =>
      widget.api != null && (widget.aiProfileId?.isNotEmpty ?? false);

  DateTime _now() => (widget.now ?? DateTime.now)();

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _snapshot = null;
      _plan = null;
      _detail = null;
      _loading = false;
      _offline = false;
      _lifeFailed = false;
      _planFailed = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiProfileId;
    if (api == null || aiId == null || aiId.isEmpty || _loading) return;
    if (!mounted || !_sessionMatches) return;
    setState(() {
      _loading = true;
      _lifeFailed = false;
      _planFailed = false;
      _notice = null;
    });
    var offline = false;
    DateTime? cachedAt;
    LifeSnapshot? snapshot;
    try {
      snapshot = await api.read(aiId);
      offline = api.fromCache;
      cachedAt = api.cachedAt;
    } catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _snapshot = null;
        _plan = null;
        _detail = null;
        _offline = false;
        _cachedAt = null;
        _lifeFailed = true;
        _notice = _failureNotice(error);
      });
      return;
    }
    if (!mounted || !_sessionMatches) return;

    LifePlan? plan;
    var planFailed = false;
    try {
      plan = await api.readPlan(aiId);
      if (api.fromCache) {
        offline = true;
        cachedAt ??= api.cachedAt;
      }
    } catch (_) {
      planFailed = true;
    }
    if (!mounted || !_sessionMatches) return;
    final detail = _detail;
    setState(() {
      _snapshot = snapshot;
      _plan = plan;
      _planFailed = planFailed;
      _offline = offline;
      _cachedAt = cachedAt;
      _loading = false;
      _lifeFailed = false;
      // A new activity id invalidates the old detail; never show text for the
      // previous activity.
      if (detail != null && detail.activityId != snapshot!.activityId) {
        _detail = null;
        _detailFailed = false;
      }
    });
  }

  Future<void> _reloadPlan() async {
    final api = widget.api;
    final aiId = widget.aiProfileId;
    if (api == null || aiId == null || _planLoading || _offline) return;
    setState(() {
      _planLoading = true;
      _planFailed = false;
    });
    try {
      final plan = await api.readPlan(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _plan = plan;
        _planLoading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _planLoading = false;
        _planFailed = true;
      });
    }
  }

  Future<void> _openDetail() async {
    final api = widget.api;
    final aiId = widget.aiProfileId;
    final snapshot = _snapshot;
    final activityId = snapshot?.activityId;
    if (api == null ||
        aiId == null ||
        activityId == null ||
        _detailLoading ||
        _offline ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _detailLoading = true;
      _detailFailed = false;
    });
    try {
      final detail = await api.detail(aiId, activityId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _detail = detail;
        _detailLoading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _detailLoading = false;
        _detailFailed = true;
      });
    }
  }

  static String _failureNotice(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unavailable => '宿主暂不可用',
        FailureCode.unauthenticated || FailureCode.forbidden => '登录状态可能已失效',
        FailureCode.notFound => '没有找到她的生活档案',
        _ => '宿主回执无法使用',
      };
    }
    return '宿主回执无法使用';
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.aiDisplayName == null
        ? '她的生活'
        : '她的生活 · ${widget.aiDisplayName}';
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          IconButton(
            key: const Key('life-refresh'),
            tooltip: '刷新她的生活',
            onPressed: _bound && !_loading && !_sessionInvalid ? _load : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _body(context),
    );
  }

  Widget _body(BuildContext context) {
    if (_sessionInvalid) {
      return const StatusPanel(
        key: Key('life-session-changed'),
        icon: Icons.lock_outline,
        title: '登录状态已变化',
        detail: '为避免把上一个会话的生活数据展示给别人，页面已清空；重新打开即可读取当前账号。',
        tone: StatusTone.offline,
        fill: true,
      );
    }
    if (!_bound) {
      return const StatusPanel(
        key: Key('life-unbound'),
        icon: Icons.cloud_off_outlined,
        title: '还没有连接宿主',
        detail: '她的生活由宿主记录；连接宿主后才能看到她此刻在干嘛、在哪和今天的日程。',
        tone: StatusTone.offline,
        fill: true,
      );
    }
    if (_loading && _snapshot == null) {
      return const Center(
        child: JyBusyIndicator(
          key: Key('life-loading'),
          label: '正在读取她的生活',
        ),
      );
    }
    if (_lifeFailed && _snapshot == null) {
      final unavailable = _notice == '宿主暂不可用';
      return StatusPanel(
        key: Key(unavailable ? 'life-offline' : 'life-failed'),
        icon: unavailable ? Icons.cloud_off_outlined : Icons.error_outline,
        title: unavailable ? '离线时她暂停' : '读取她的生活失败',
        detail: unavailable
            ? '宿主关机或连不上时，她的生活就停在那里；开机后不会补写这段时间发生的事，也不会编造她此刻在干嘛。'
            : '宿主返回的生活数据无法使用（${_notice ?? '未知原因'}）。可以重试；不会显示猜测的内容。',
        tone: unavailable ? StatusTone.offline : StatusTone.error,
        fill: true,
        action: FilledButton(
          key: const Key('life-retry'),
          onPressed: _load,
          child: const Text('重试'),
        ),
      );
    }
    final snapshot = _snapshot;
    if (snapshot == null) {
      return const StatusPanel(
        key: Key('life-empty'),
        icon: Icons.wb_sunny_outlined,
        title: '她还没有今天的生活记录',
        detail: '宿主还没有写她的第一条生活记录；等她醒来后会从规则引擎开始推进。',
        tone: StatusTone.empty,
        fill: true,
      );
    }
    final plan = _plan;
    final detail = _detail;
    final now = _now();
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        JySpace.pageNarrow,
        JySpace.md,
        JySpace.pageNarrow,
        JySpace.xxl,
      ),
      children: [
        if (_offline) ...[
          _OfflineBanner(cachedAt: _cachedAt),
          const SizedBox(height: JySpace.md),
        ],
        if (_notice != null && !_offline) ...[
          JyBanner(
            key: const Key('life-notice'),
            message: '${_notice!}；显示的是上次读到的内容。',
            kind: JyBannerKind.info,
          ),
          const SizedBox(height: JySpace.md),
        ],
        _NowSection(
          snapshot: snapshot,
          detail: detail,
          detailLoading: _detailLoading,
          detailFailed: _detailFailed,
          offline: _offline,
          onDetail: _openDetail,
        ),
        const SizedBox(height: JySpace.lg),
        _PlanSection(
          plan: plan,
          planFailed: _planFailed,
          planLoading: _planLoading,
          offline: _offline,
          now: now,
          onRetry: _reloadPlan,
        ),
        const SizedBox(height: JySpace.lg),
        _SmallThingsSection(plan: plan),
        const SizedBox(height: JySpace.lg),
        _HobbiesSection(plan: plan),
        const SizedBox(height: JySpace.lg),
        _FollowupsSection(plan: plan, now: now),
        const SizedBox(height: JySpace.lg),
        Text(
          '她的生活来自宿主心跳：宿主关机时生活暂停，开机后不会补写关机期间发生了什么。'
          '街景里的位置与这里的文字同源。',
          key: const Key('life-honesty-note'),
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: JyPalette.of(context).text3),
        ),
      ],
    );
  }
}

/// 离线缓存提示条：只读、带缓存时间。
class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({required this.cachedAt});

  final DateTime? cachedAt;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final stamp = cachedAt == null ? '' : '（${_formatMoment(cachedAt!)} 缓存）';
    return JySlab(
      key: const Key('life-offline-banner'),
      tone: JyTone.raised,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(
              Icons.cloud_off_outlined,
              size: 18,
              color: palette.text3,
            ),
          ),
          const SizedBox(width: JySpace.sm),
          Expanded(
            child: Text(
              '离线缓存$stamp：只读。宿主离线时她的生活暂停，页面不会补造这段时间发生的事。',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
        ],
      ),
    );
  }
}

/// 她此刻：在线状态、在干嘛、在哪，以及按需补的细节。
class _NowSection extends StatelessWidget {
  const _NowSection({
    required this.snapshot,
    required this.detail,
    required this.detailLoading,
    required this.detailFailed,
    required this.offline,
    required this.onDetail,
  });

  final LifeSnapshot snapshot;
  final LifeDetail? detail;
  final bool detailLoading;
  final bool detailFailed;
  final bool offline;
  final VoidCallback onDetail;

  @override
  Widget build(BuildContext context) {
    final state = snapshot.state;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final Widget content;
    if (state == null) {
      content = Text(
        '宿主还没有她今天的生活记录；等她醒来后这里会显示她在干嘛、在哪。',
        key: const Key('life-no-state'),
        style: text.bodyMedium?.copyWith(color: palette.text2),
      );
    } else {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _PresenceChip(presence: state.presence, label: state.presenceLabel),
              const SizedBox(width: JySpace.sm),
              Flexible(
                child: Text(
                  '在${snapshot.placeLabel}',
                  key: const Key('life-place'),
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Text(
            '正在：${state.activityLabel}',
            key: const Key('life-activity'),
            style: text.bodyLarge?.copyWith(color: palette.text1),
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '心情 ${state.moodLabel} · 精力 ${state.energy} · 专注 ${state.focus}',
            key: const Key('life-mood'),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
          const SizedBox(height: JySpace.md),
          if (detail != null)
            JySlab(
              key: const Key('life-detail-text'),
              tone: JyTone.raised,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(detail!.detail, style: text.bodyMedium),
                  const SizedBox(height: JySpace.xs),
                  Text(
                    '这段细节由宿主按需补写一次，之后不会再改。',
                    style: text.bodySmall?.copyWith(color: palette.text3),
                  ),
                ],
              ),
            )
          else if (snapshot.activityId != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                OutlinedButton.icon(
                  key: const Key('life-detail'),
                  onPressed: offline || detailLoading ? null : onDetail,
                  icon: const Icon(Icons.auto_stories_outlined, size: 18),
                  label: Text(detailLoading ? '正在补写细节…' : '看看细节'),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  offline
                      ? '离线缓存只读；连上宿主后才能让她补写这段细节。'
                      : '问一句她当时的样子：宿主会补写一两句并永久保存，之后不再改。',
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
                if (detailFailed)
                  Text(
                    '细节暂时读不到，稍后再试；这不影响上面的生活状态。',
                    key: const Key('life-detail-failed'),
                    style: text.bodySmall?.copyWith(color: palette.danger),
                  ),
              ],
            ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const JySectionHeader(title: '她此刻'),
        JySlab(
          key: const Key('life-now'),
          child: content,
        ),
      ],
    );
  }
}

/// 在线状态：圆点 + 文字（颜色之外还有文字，不靠颜色传达状态）。
class _PresenceChip extends StatelessWidget {
  const _PresenceChip({required this.presence, required this.label});

  final LifePresence presence;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final bool online = presence == LifePresence.available;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: palette.raised,
        shape: JyShapes.pill,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: JySpace.xs,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            JyStatusDot(online: online),
            const SizedBox(width: JySpace.xs),
            Text(
              label,
              key: const Key('life-presence'),
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: palette.text2,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 今日日程时间段。
class _PlanSection extends StatelessWidget {
  const _PlanSection({
    required this.plan,
    required this.planFailed,
    required this.planLoading,
    required this.offline,
    required this.now,
    required this.onRetry,
  });

  final LifePlan? plan;
  final bool planFailed;
  final bool planLoading;
  final bool offline;
  final DateTime now;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final items = plan?.items ?? const <LifeActivityItem>[];
    final Widget content;
    if (planFailed) {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '今日日程暂时读不到；她此刻的状态仍以上面为准。',
            key: const Key('life-plan-failed'),
            style: text.bodyMedium?.copyWith(color: palette.text2),
          ),
          if (!offline)
            TextButton(
              key: const Key('life-plan-retry'),
              onPressed: planLoading ? null : onRetry,
              child: Text(planLoading ? '正在重试…' : '重试读取今日日程'),
            ),
        ],
      );
    } else if (items.isEmpty) {
      content = Text(
        '今天还没有日程：她醒来后宿主才会排今天的计划，这里不会补造。',
        key: const Key('life-plan-empty'),
        style: text.bodyMedium?.copyWith(color: palette.text2),
      );
    } else {
      final current = _currentItem(items, now);
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, item) in items.indexed) ...[
            if (index > 0)
              Divider(height: 1, thickness: 1, color: palette.hairline),
            _PlanRow(
              item: item,
              index: index,
              current: identical(item, current),
            ),
          ],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        JySectionHeader(
          title: '今日日程',
          trailing: plan?.generatedAt == null
              ? null
              : Text(
                  '排于 ${_formatMoment(plan!.generatedAt!)}',
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
        ),
        JySlab(
          key: const Key('life-plan'),
          padding: planFailed || items.isEmpty
              ? const EdgeInsets.all(JySpace.slab)
              : EdgeInsets.zero,
          child: content,
        ),
      ],
    );
  }

  static LifeActivityItem? _currentItem(
    List<LifeActivityItem> items,
    DateTime now,
  ) {
    final minute = now.hour * 60 + now.minute;
    for (final item in items) {
      if (item.covers(minute)) return item;
    }
    return null;
  }
}

class _PlanRow extends StatelessWidget {
  const _PlanRow({
    required this.item,
    required this.index,
    required this.current,
  });

  final LifeActivityItem item;
  final int index;
  final bool current;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      key: Key('life-plan-item-$index'),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.slab,
        vertical: JySpace.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text(
              '${item.startLabel}–${item.endLabel}',
              style: text.bodySmall?.copyWith(
                color: palette.text2,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
          const SizedBox(width: JySpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        item.activityLabel,
                        style: text.bodyMedium?.copyWith(color: palette.text1),
                      ),
                    ),
                    if (item.place != null) ...[
                      const SizedBox(width: JySpace.xs),
                      Text(
                        '· ${item.placeLabel}',
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ],
                    if (current) ...[
                      const SizedBox(width: JySpace.sm),
                      _NowPill(),
                    ],
                  ],
                ),
                if (item.note != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    item.note!,
                    style: text.bodySmall?.copyWith(color: palette.text3),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NowPill extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return DecoratedBox(
      key: const Key('life-plan-now'),
      decoration: ShapeDecoration(
        color: palette.signalSoft,
        shape: JyShapes.pill,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.sm,
          vertical: 2,
        ),
        child: Text(
          '现在',
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(color: palette.onSignalSoft),
        ),
      ),
    );
  }
}

/// 今天的小事。
class _SmallThingsSection extends StatelessWidget {
  const _SmallThingsSection({required this.plan});

  final LifePlan? plan;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final things = plan?.smallThings ?? const <LifeSmallThing>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const JySectionHeader(title: '今天的小事'),
        JySlab(
          key: const Key('life-small-things'),
          padding: EdgeInsets.zero,
          child: things.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(JySpace.slab),
                  child: Text(
                    '今天还没有记下小事。',
                    key: const Key('life-small-things-empty'),
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, thing) in things.indexed) ...[
                      if (index > 0)
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: palette.hairline,
                        ),
                      Padding(
                        key: Key('life-small-thing-$index'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.slab,
                          vertical: JySpace.sm,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ExcludeSemantics(
                              child: Icon(
                                Icons.auto_awesome_outlined,
                                size: 16,
                                color: palette.ember,
                              ),
                            ),
                            const SizedBox(width: JySpace.sm),
                            Expanded(
                              child: Text(
                                thing.text,
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// 长线爱好与累计进度。
class _HobbiesSection extends StatelessWidget {
  const _HobbiesSection({required this.plan});

  final LifePlan? plan;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final hobbies = plan?.hobbies ?? const <LifeHobby>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const JySectionHeader(title: '爱好进度'),
        JySlab(
          key: const Key('life-hobbies'),
          padding: EdgeInsets.zero,
          child: hobbies.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(JySpace.slab),
                  child: Text(
                    '还没有长线爱好；她开始做一件长期的事后，这里会累积进度。',
                    key: const Key('life-hobbies-empty'),
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, hobby) in hobbies.indexed) ...[
                      if (index > 0)
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: palette.hairline,
                        ),
                      Padding(
                        key: Key('life-hobby-${hobby.name}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.slab,
                          vertical: JySpace.sm,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                hobby.name,
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                            ),
                            Text(
                              '${hobby.progress} ${hobby.unit}',
                              style: text.labelMedium?.copyWith(
                                color: palette.text2,
                                fontFeatures: JyTypography.tabularFigures,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// 跟你有关的跟进。
class _FollowupsSection extends StatelessWidget {
  const _FollowupsSection({required this.plan, required this.now});

  final LifePlan? plan;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final followups = plan?.followups ?? const <LifeFollowup>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const JySectionHeader(title: '跟你有关的跟进'),
        JySlab(
          key: const Key('life-followups'),
          padding: EdgeInsets.zero,
          child: followups.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(JySpace.slab),
                  child: Text(
                    '还没有跟你有关的待跟进事项。',
                    key: const Key('life-followups-empty'),
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, followup) in followups.indexed) ...[
                      if (index > 0)
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: palette.hairline,
                        ),
                      Padding(
                        key: Key('life-followup-${followup.id}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.slab,
                          vertical: JySpace.sm,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Text(
                                followup.what,
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                            ),
                            const SizedBox(width: JySpace.sm),
                            Text(
                              _dueLabel(followup.dueAt, now),
                              style: text.bodySmall?.copyWith(
                                color: followup.dueAt.isBefore(now)
                                    ? palette.warning
                                    : palette.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  static String _dueLabel(DateTime dueAt, DateTime now) {
    final due = dueAt.toLocal();
    final local = now.toLocal();
    final day = DateTime(due.year, due.month, due.day);
    final today = DateTime(local.year, local.month, local.day);
    final days = day.difference(today).inDays;
    if (days < 0) return '已到期';
    if (days == 0) return '今天';
    if (days == 1) return '明天';
    return '$days 天后';
  }
}

/// 设备本地时间：`YYYY-MM-DD HH:mm`（宿主 UTC 时刻换算到本地）。
String _formatMoment(DateTime moment) {
  final local = moment.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}