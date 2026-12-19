import 'dart:async';

import 'package:flutter/services.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/model_access_api.dart' show ModelCapability;
import '../../net/usage_attempts_api.dart';
import '../../ui/ui.dart';

/// Owner-scoped, read-only 「用量与对账」 for one AI profile.
///
/// Every number comes from one host read of
/// `GET /api/v1/ai-profiles/{aiId}/usage/attempts` (plus its keyset pages).
/// Amounts stay the exact decimal strings the host recorded, with their own
/// unit and currency; they are never converted, never summed across units or
/// currencies and an unknown amount is shown as 未知 rather than 0. This page
/// only reads: there is no way here to fill a cost, clear a hold or force a
/// release. A failed read shows the failure alone — no cached page, no
/// fabricated zero — and a lock, logout or account switch discards whatever
/// was in flight.
final class UsageReconciliationScreen extends StatefulWidget {
  const UsageReconciliationScreen({
    super.key,
    required this.api,
    required this.aiId,
    this.aiLabel,
    this.isSessionCurrent,
  });

  /// The host read surface; null (no usable session) renders the error state.
  final UsageAttemptsApi? api;

  /// The AI profile whose attempts are read; the host scopes it to the owner.
  final String aiId;

  /// The display name of [aiId], shown so the scope is never ambiguous.
  final String? aiLabel;

  /// Optional session fence. A response that arrives after lock, logout or an
  /// account switch is dropped instead of refreshing this page.
  final bool Function()? isSessionCurrent;

  @override
  State<UsageReconciliationScreen> createState() =>
      _UsageReconciliationScreenState();
}

final class _UsageReconciliationScreenState
    extends State<UsageReconciliationScreen> {
  /// The window lengths this page offers; the host accepts 1..30.
  static const _windows = <int>[7, 14, 30];

  int _days = defaultUsageAttemptsDays;
  UsageAttemptsQuery? _query;
  UsageAttemptsPage? _page;
  List<UsageAttempt> _items = const [];
  String? _error;
  bool _unconfigured = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _loaded = false;

  /// Bumped on every read so a slow answer can never overwrite a newer one.
  int _generation = 0;

  bool get _sessionOk => widget.isSessionCurrent?.call() ?? true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _resetForInvalidSession() {
    _query = null;
    _page = null;
    _items = const [];
    _unconfigured = false;
    _loading = false;
    _loadingMore = false;
    _loaded = true;
    _error = '登录、解锁或账号状态已变更，请重新打开此页。';
  }

  Future<void> _load() async {
    if (_loading) return;
    final api = widget.api;
    final generation = ++_generation;
    final query = UsageAttemptsQuery(days: _days);
    setState(() {
      _loading = true;
      _error = null;
    });
    if (api == null) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _query = null;
        _page = null;
        _items = const [];
        _unconfigured = false;
        _loading = false;
        _loaded = true;
        _error = '未连接到宿主，无法读取用量与对账。';
      });
      return;
    }
    if (!_sessionOk) {
      if (!mounted || generation != _generation) return;
      setState(_resetForInvalidSession);
      return;
    }
    try {
      final read = await api.readPage(aiId: widget.aiId, query: query);
      if (!mounted || generation != _generation) return;
      if (!_sessionOk) {
        setState(_resetForInvalidSession);
        return;
      }
      switch (read) {
        case UsageAttemptsUnconfigured():
          setState(() {
            // A configuration gap is not an empty ledger and not zero.
            _query = null;
            _page = null;
            _items = const [];
            _unconfigured = true;
            _loading = false;
            _loaded = true;
          });
        case UsageAttemptsLoaded(:final page):
          setState(() {
            _query = query;
            _page = page;
            _items = page.items;
            _unconfigured = false;
            _loading = false;
            _loaded = true;
          });
      }
    } on FormatException {
      if (!mounted || generation != _generation) return;
      setState(() {
        // An answer this client cannot prove is never partially rendered.
        _query = null;
        _page = null;
        _items = const [];
        _unconfigured = false;
        _loading = false;
        _loaded = true;
        _error = '无法解析宿主返回的用量与对账数据。';
      });
    } on Object {
      if (!mounted || generation != _generation) return;
      setState(() {
        // The failure replaces the page; an earlier read is not a stand-in.
        _query = null;
        _page = null;
        _items = const [];
        _unconfigured = false;
        _loading = false;
        _loaded = true;
        _error = '无法读取用量与对账；请检查连接后重试。';
      });
    }
  }

  Future<void> _loadMore() async {
    final api = widget.api;
    final page = _page;
    final query = _query;
    final cursor = page?.nextCursor;
    if (api == null ||
        page == null ||
        query == null ||
        cursor == null ||
        _loading ||
        _loadingMore) {
      return;
    }
    final generation = _generation;
    setState(() => _loadingMore = true);
    try {
      final read = await api.readPage(
        aiId: widget.aiId,
        query: query.nextPage(cursor),
      );
      if (!mounted || generation != _generation) return;
      if (!_sessionOk) {
        setState(_resetForInvalidSession);
        return;
      }
      if (read case UsageAttemptsUnconfigured()) {
        // The configuration cannot change between two pages of one read.
        setState(() {
          _loadingMore = false;
          _error = '宿主返回的配置状态与当前页不一致，已停止翻页；请刷新后重试。';
        });
        return;
      }
      final next = (read as UsageAttemptsLoaded).page;
      final seen = {for (final item in _items) item.publicId};
      final added = <UsageAttempt>[
        for (final item in next.items)
          if (seen.add(item.publicId)) item,
      ];
      setState(() {
        _loadingMore = false;
        if (added.isEmpty && next.items.isNotEmpty) {
          // A page that repeats already-shown rows would loop forever.
          _page = UsageAttemptsPage(
            schemaVersion: page.schemaVersion,
            asOfUtc: page.asOfUtc,
            budgetDay: page.budgetDay,
            zoneRevision: page.zoneRevision,
            summary: page.summary,
            outstanding: page.outstanding,
            items: page.items,
            nextCursor: null,
          );
          _error = '翻页结果与已显示内容重复，已停止翻页；请刷新后重试。';
          return;
        }
        _items = List<UsageAttempt>.unmodifiable([..._items, ...added]);
        _page = UsageAttemptsPage(
          schemaVersion: page.schemaVersion,
          asOfUtc: page.asOfUtc,
          budgetDay: page.budgetDay,
          zoneRevision: page.zoneRevision,
          summary: page.summary,
          outstanding: page.outstanding,
          items: page.items,
          nextCursor: next.nextCursor,
        );
      });
    } on FormatException {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loadingMore = false;
        _error = '无法解析宿主返回的用量与对账数据。';
      });
    } on Object {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loadingMore = false;
        _error = '无法读取更多用量与对账；请检查连接后重试。';
      });
    }
  }

  void _selectWindow(int days) {
    if (days == _days || _loading || _loadingMore) return;
    setState(() => _days = days);
    unawaited(_load());
  }

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// Copies the host-assigned, desensitized request locator. The raw request
  /// id, task id and provider references are never shown or copied here.
  Future<void> _copyPublicId(String publicId) async {
    try {
      await Clipboard.setData(ClipboardData(text: publicId));
      _notice('已复制请求编号');
    } on Object {
      _notice('无法复制，请手动记录请求编号');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final page = _page;
    final error = _error;
    return Scaffold(
      key: const Key('usage-reconciliation-screen'),
      appBar: AppBar(
        title: const Text('用量与对账'),
        actions: [
          IconButton(
            key: const Key('usage-reconciliation-refresh'),
            tooltip: '刷新',
            onPressed: _loading || _loadingMore ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      // A plain scroll view, not a lazy list: one page is at most 100 rows and
      // every recorded attempt must be reachable by scrolling alone.
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _windowSelector(),
            if (_loading && !_loaded)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: KeyedSubtree(
                  key: Key('usage-reconciliation-loading'),
                  child: JyBusyIndicator(
                    label: '正在读取用量与对账',
                    linear: true,
                  ),
                ),
              ),
            if (_loading && _loaded)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: JyBusyIndicator(label: '正在读取用量与对账', linear: true),
              ),
            if (error != null) _errorBlock(error, theme),
            if (_unconfigured) _unconfiguredPanel(),
            if (page != null) ..._content(page, theme, palette),
          ],
        ),
      ),
    );
  }

  Widget _windowSelector() => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        for (final days in _windows)
          Padding(
            padding: const EdgeInsetsDirectional.only(end: JySpace.sm),
            child: ChoiceChip(
              key: Key('usage-reconciliation-window-$days'),
              label: Text('$days 天'),
              selected: _days == days,
              onSelected: _loading || _loadingMore
                  ? null
                  : (_) => _selectWindow(days),
            ),
          ),
      ],
    ),
  );

  Widget _errorBlock(String error, ThemeData theme) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          error,
          key: const Key('usage-reconciliation-error'),
          style: TextStyle(color: theme.colorScheme.error),
        ),
        TextButton(
          key: const Key('usage-reconciliation-retry'),
          onPressed: _loading || _loadingMore ? null : _load,
          child: const Text('重试'),
        ),
      ],
    ),
  );

  List<Widget> _content(
    UsageAttemptsPage page,
    ThemeData theme,
    JyPalette palette,
  ) => [
    Padding(
      key: const Key('usage-reconciliation-window-summary'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        '${page.summary.startDay} 至 ${page.summary.endDay} · '
        '预算日 ${page.budgetDay} · 读取于 ${_stamp(page.asOfUtc)}',
        style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
      ),
    ),
    if (widget.aiLabel != null)
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          '仅显示 ${widget.aiLabel} 的用量与对账；本页只读，不会修改任何记录。',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
    _outstanding(page.outstanding, theme, palette),
    if (page.summary.buckets.isNotEmpty)
      _buckets(page.summary.buckets, page.budgetDay, theme, palette),
    if (_items.isEmpty && page.outstanding.pendingCount == 0)
      _empty()
    else ...[
      if (_items.isEmpty)
        Padding(
          key: const Key('usage-reconciliation-no-items'),
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Text(
            '所选窗口内没有可显示的明细；待核实记录见上方受影响范围。',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
          ),
        ),
      _itemsList(theme, palette),
    ],
    if (page.nextCursor != null)
      Padding(
        padding: const EdgeInsets.only(top: JySpace.md),
        child: OutlinedButton(
          key: const Key('usage-reconciliation-load-more'),
          onPressed: _loading || _loadingMore ? null : _loadMore,
          child: Text(_loadingMore ? '正在读取更多…' : '加载更多'),
        ),
      ),
  ];

  Widget _unconfiguredPanel() => const Padding(
    key: Key('usage-reconciliation-unconfigured'),
    padding: EdgeInsets.symmetric(vertical: 40),
    child: StatusPanel(
      icon: Icons.settings_suggest_outlined,
      title: '尚未配置预算',
      detail: '宿主没有该 AI 的完整预算配置，会拒绝模型调用；本页不显示任何用量数字。',
    ),
  );

  Widget _empty() => const Padding(
    key: Key('usage-reconciliation-empty'),
    padding: EdgeInsets.symmetric(vertical: 40),
    child: StatusPanel(
      icon: Icons.receipt_long_outlined,
      title: '所选窗口内没有已记录的用量尝试',
      detail: '模型或媒体调用发生后，预留、结算与待核实记录会出现在这里。',
    ),
  );

  Widget _outstanding(
    UsageOutstanding outstanding,
    ThemeData theme,
    JyPalette palette,
  ) => Column(
    key: const Key('usage-reconciliation-outstanding'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const JySectionHeader(title: '待核实与受影响范围'),
      JyGroup(
        children: [
          _metric(
            '待核实笔数',
            '${outstanding.pendingCount}',
            'usage-reconciliation-pending-count',
            theme,
            palette,
          ),
          _metric(
            '最早待核实时间',
            outstanding.oldestStartedAtUtc == null
                ? '无'
                : _stamp(outstanding.oldestStartedAtUtc!),
            'usage-reconciliation-pending-oldest',
            theme,
            palette,
          ),
          _metric(
            '受影响能力',
            outstanding.affectedCapabilities.isEmpty
                ? '无'
                : outstanding.affectedCapabilities
                      .map((capability) => capability.label)
                      .join('、'),
            'usage-reconciliation-affected-capabilities',
            theme,
            palette,
          ),
          _metric(
            '受影响额度',
            outstanding.affectedBuckets.isEmpty
                ? '无'
                : outstanding.affectedBuckets
                      .map(
                        (bucket) =>
                            '${_bucketLabel(bucket.bucketKind)} · ${_scopeLabel(bucket.scope)}',
                      )
                      .join('、'),
            'usage-reconciliation-affected-buckets',
            theme,
            palette,
          ),
        ],
      ),
      if (outstanding.outsideWindow)
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.lg,
            JySpace.sm,
            JySpace.lg,
            0,
          ),
          child: Text(
            '另有待核实记录在所选窗口之外；本页不会把它们当作已结清。',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.warning),
          ),
        ),
    ],
  );

  Widget _buckets(
    List<UsageSummaryBucket> buckets,
    String budgetDay,
    ThemeData theme,
    JyPalette palette,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      JySectionHeader(
        title: '当前预算日额度',
        trailing: Text(
          '预算日 $budgetDay',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
      for (var index = 0; index < buckets.length; index++)
        Padding(
          padding: const EdgeInsets.only(bottom: JySpace.md),
          child: JySlab(
            key: Key('usage-reconciliation-bucket-$index'),
            tone: JyTone.raised,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${_bucketLabel(buckets[index].bucketKind)} · '
                  '${_scopeLabel(buckets[index].scope)}',
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: JySpace.xs),
                if (buckets[index].boundState == UsageBoundState.unknown)
                  Text(
                    '上界未知，已暂停此额度',
                    key: Key('usage-reconciliation-bucket-$index-bound'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.warning,
                    ),
                  ),
                if (buckets[index].boundState ==
                    UsageBoundState.notApplicable)
                  Text(
                    '此额度不适用上界',
                    key: Key('usage-reconciliation-bucket-$index-bound'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: palette.text3,
                    ),
                  ),
                const SizedBox(height: JySpace.xs),
                _line(
                  '已确认量',
                  _amount(buckets[index].settled, buckets[index]),
                  theme,
                  palette,
                ),
                _line(
                  '仍预留量',
                  _amount(buckets[index].held, buckets[index]),
                  theme,
                  palette,
                ),
                _line(
                  '剩余可用量',
                  buckets[index].boundState == UsageBoundState.unknown
                      ? '未知'
                      : _amount(buckets[index].available, buckets[index]),
                  theme,
                  palette,
                ),
                _line(
                  '上限',
                  buckets[index].limit == null
                      ? '本轮无显式上限'
                      : _amount(buckets[index].limit, buckets[index]),
                  theme,
                  palette,
                ),
              ],
            ),
          ),
        ),
      Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.lg,
          JySpace.sm,
          JySpace.lg,
          0,
        ),
        child: Text(
          '额度是预算日 $budgetDay 的状态；下方明细覆盖所选窗口。'
          '金额按币种与单位原样显示；未知不显示为 0，不同单位或币种不会相加。',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
    ],
  );

  Widget _itemsList(ThemeData theme, JyPalette palette) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      JySectionHeader(
        title: '用量尝试',
        trailing: Text(
          '${_items.length} 条',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
      JyGroup(
        children: [for (final item in _items) _itemRow(item, theme, palette)],
      ),
    ],
  );

  Widget _itemRow(UsageAttempt item, ThemeData theme, JyPalette palette) {
    final pending = item.state == UsageAttemptState.pendingReview;
    return Padding(
      key: Key('usage-reconciliation-item-${item.publicId}'),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.lg,
        vertical: JySpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${item.capability.label} · ${_layerLabel(item.budgetLayer)}',
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '${_stateLabel(item.state)} · 预算日 ${item.budgetDay} · '
            '发起 ${_stamp(item.startedAtUtc)}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: pending ? palette.warning : palette.text2,
            ),
          ),
          Text(
            '${_originLabel(item.origin)} · 执行端 ${_executorLabel(item.executor)} · '
            '${_backendLabel(item.backend)}',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
          ),
          for (final measure in item.measures)
            Text(
              '计量 ${measure.metric}：'
              '${measure.actual == null ? '未知' : '${measure.actual} ${_unitLabel(measure.unit)}'}'
              '${measure.conversionVersion == null ? '' : ' · 换算 ${measure.conversionVersion}'}',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
          for (final hold in item.holds)
            Text(
              '${_bucketLabel(hold.bucketKind)} · ${_scopeLabel(hold.scope)}：'
              '预留 ${_holdAmount(hold.initialBound, hold)} · '
              '已结 ${_holdAmount(hold.charged, hold)} · '
              '仍预留 ${_holdAmount(hold.remainingHold, hold)}',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
          Text(
            _costLabel(item),
            style: theme.textTheme.bodySmall?.copyWith(
              color: item.costStatus == UsageAttemptCostStatus.unknown
                  ? palette.warning
                  : palette.text2,
            ),
          ),
          if (item.reason != null)
            Text(
              '原因：${_reasonLabel(item.reason!)}',
              key: Key('usage-reconciliation-reason-${item.publicId}'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: pending ? palette.warning : palette.text2,
              ),
            ),
          const SizedBox(height: JySpace.xs),
          Row(
            children: [
              Expanded(
                child: Text(
                  '请求编号 ${item.publicId}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.text3,
                  ),
                ),
              ),
              IconButton(
                key: Key('usage-reconciliation-copy-${item.publicId}'),
                tooltip: '复制请求编号',
                onPressed: () => unawaited(_copyPublicId(item.publicId)),
                icon: const Icon(Icons.copy_all_outlined, size: 18),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metric(
    String label,
    String value,
    String key,
    ThemeData theme,
    JyPalette palette,
  ) => Padding(
    key: Key(key),
    padding: const EdgeInsets.symmetric(
      horizontal: JySpace.lg,
      vertical: JySpace.md,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
        ),
        const SizedBox(height: JySpace.xs),
        // Wraps rather than truncating: an amount wider than int64 must stay
        // readable in full, never cut to an ellipsis that hides digits.
        Text(value, style: theme.textTheme.titleMedium),
      ],
    ),
  );

  Widget _line(String label, String value, ThemeData theme, JyPalette palette) =>
      Padding(
        padding: const EdgeInsets.only(top: JySpace.xs),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 96,
              child: Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text3,
                ),
              ),
            ),
            Expanded(
              child: Text(value, style: theme.textTheme.bodyMedium),
            ),
          ],
        ),
      );

  static String _stamp(DateTime instant) {
    final utc = instant.toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-'
        '${two(utc.month)}-${two(utc.day)} '
        '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)} UTC';
  }

  /// A known amount with its own unit and currency; unknown stays 未知.
  static String _amount(String? amount, UsageSummaryBucket bucket) {
    if (amount == null) return '未知';
    final text = '$amount ${_unitLabel(bucket.unit)}';
    return bucket.currency == null ? text : '$text（${bucket.currency}）';
  }

  static String _holdAmount(String? amount, UsageHold hold) {
    if (amount == null) return '未知';
    final text = '$amount ${_unitLabel(hold.unit)}';
    return hold.currency == null ? text : '$text（${hold.currency}）';
  }

  static String _costLabel(UsageAttempt item) => switch (item.costStatus) {
    UsageAttemptCostStatus.known => '费用：已确认',
    UsageAttemptCostStatus.unknown => '费用未知（待核实），不显示为 0',
    UsageAttemptCostStatus.notApplicable => '费用不适用（本机或无云费用）',
  };

  static String _unitLabel(String unit) => switch (unit) {
    'token' => 'token',
    'character' => '字符',
    'millisecond' => '毫秒',
    'second' => '秒',
    'image' => '张',
    _ => unit,
  };

  static String _bucketLabel(UsageBucketKind kind) => switch (kind) {
    UsageBucketKind.dailyTokens => '每日额度',
    UsageBucketKind.layerTokens => '预算层额度',
    UsageBucketKind.capabilityTokens => '能力额度',
    UsageBucketKind.capabilityUnit => '能力单位额度',
    UsageBucketKind.parentTask => '父任务额度',
  };

  static String _stateLabel(UsageAttemptState state) => switch (state) {
    UsageAttemptState.reserved => '已预留',
    UsageAttemptState.settled => '已结算',
    UsageAttemptState.noCharge => '确认未扣',
    UsageAttemptState.pendingReview => '待核实',
  };

  static String _reasonLabel(UsageAttemptReason reason) => switch (reason) {
    UsageAttemptReason.limitExceeded => '超出可用额度',
    UsageAttemptReason.boundUnavailable => '上界不可证，未做数值预留',
    UsageAttemptReason.awaitingReceipt => '等待供应商回单',
    UsageAttemptReason.evidenceConflict => '回单与已记录内容冲突',
    UsageAttemptReason.legacyUnknownUnbounded => '旧记录：未知且无上界',
    UsageAttemptReason.offlineAllocationRequired => '需要离线额度分配',
  };

  static String _executorLabel(UsageAttemptExecutor executor) =>
      switch (executor) {
        UsageAttemptExecutor.host => '宿主',
        UsageAttemptExecutor.android => '手机',
      };

  static String _backendLabel(UsageAttemptBackend backend) => switch (backend) {
    UsageAttemptBackend.cloud => '云端',
    UsageAttemptBackend.hostLocal => '宿主本机',
    UsageAttemptBackend.deviceLocal => '设备本机',
  };

  static String _originLabel(UsageAttemptOrigin origin) => switch (origin) {
    UsageAttemptOrigin.owner => '主人发起',
    UsageAttemptOrigin.agent => 'Agent',
    UsageAttemptOrigin.proactive => '主动联系',
    UsageAttemptOrigin.group => '群聊',
    UsageAttemptOrigin.call => '通话',
    UsageAttemptOrigin.room => '语音房',
    UsageAttemptOrigin.preview => '试听/预览',
    UsageAttemptOrigin.transcription => '转写',
  };

  static String _layerLabel(BudgetLayer layer) => switch (layer) {
    BudgetLayer.b0Life => 'B0 生活心跳',
    BudgetLayer.b1FastBrain => 'B1 快脑',
    BudgetLayer.b2DeepChat => 'B2 深聊',
    BudgetLayer.b3Proactive => 'B3 主动社交',
    BudgetLayer.b4Maintenance => 'B4 维护',
  };

  /// A host scope string is shown as sent; only known ids get a readable name.
  static String _scopeLabel(String scope) {
    for (final layer in BudgetLayer.values) {
      if (layer.name == scope) return _layerLabel(layer);
    }
    final capability = ModelCapability.tryParse(scope);
    if (capability != null) return capability.label;
    // A unit bucket is scoped `<capability>:<metric>`.
    final separator = scope.indexOf(':');
    if (separator > 0) {
      final head = ModelCapability.tryParse(scope.substring(0, separator));
      if (head != null) return '${head.label} · ${scope.substring(separator + 1)}';
    }
    return scope;
  }
}
