import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_usage.dart';

/// Owner-scoped, read-only Agent usage and cost window.
///
/// Every number on this screen comes from one host read of
/// `GET /api/v1/agent-usage`. Token counters stay the exact decimal strings the
/// host recorded, cost is the settled integer micros sum shown with its unit,
/// and a window whose rows are still unresolved says so instead of rounding
/// itself into a complete-looking total. A failed read shows the failure alone:
/// no cached window, no fabricated zero.
final class AgentUsageScreen extends StatefulWidget {
  const AgentUsageScreen({
    super.key,
    required this.api,
    this.aiId,
    this.aiLabel,
  });

  /// The host read surface; null (no connection) renders the error state.
  final AgentUsageApi? api;

  /// Narrows the window to one AI profile, matching the host's optional filter.
  final String? aiId;

  /// The display name of [aiId], shown so the scope is never ambiguous.
  final String? aiLabel;

  @override
  State<AgentUsageScreen> createState() => _AgentUsageScreenState();
}

final class _AgentUsageScreenState extends State<AgentUsageScreen> {
  /// The window lengths this panel offers; the host accepts 1..30.
  static const _windows = <int>[7, 14, 30];

  int _days = defaultAgentUsageDays;
  AgentUsageReport? _report;
  String? _error;
  bool _loading = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_loading) return;
    final api = widget.api;
    setState(() {
      _loading = true;
      _error = null;
    });
    if (api == null) {
      if (!mounted) return;
      setState(() {
        _report = null;
        _loading = false;
        _loaded = true;
        _error = '未连接到宿主，无法读取 Agent 用量。';
      });
      return;
    }
    try {
      final report = await api.readUsage(days: _days, aiId: widget.aiId);
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
        _loaded = true;
      });
    } on FormatException {
      if (!mounted) return;
      setState(() {
        // An answer this client cannot prove is never partially rendered.
        _report = null;
        _loading = false;
        _loaded = true;
        _error = '无法解析宿主返回的 Agent 用量数据。';
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        // The failure replaces the window; an earlier read is not a stand-in.
        _report = null;
        _loading = false;
        _loaded = true;
        _error = '无法读取 Agent 用量；请检查连接后重试。';
      });
    }
  }

  void _selectWindow(int days) {
    if (days == _days) return;
    setState(() => _days = days);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final report = _report;
    final error = _error;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Agent 用量与成本'),
        actions: [
          IconButton(
            key: const Key('agent-usage-refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      // A plain scroll view, not a lazy list: a window is at most 30 rows and
      // every recorded day must be reachable by scrolling alone.
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _windowSelector(),
            if (_loading && !_loaded)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: LinearProgressIndicator(
                  key: Key('agent-usage-loading'),
                  semanticsLabel: '正在读取 Agent 用量',
                ),
              ),
            if (_loading && _loaded)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            if (error != null) _errorBlock(error, theme),
            if (report != null) ..._content(report, theme, palette),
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
              key: Key('agent-usage-window-$days'),
              label: Text('$days 天'),
              selected: _days == days,
              onSelected: _loading ? null : (_) => _selectWindow(days),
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
          key: const Key('agent-usage-error'),
          style: TextStyle(color: theme.colorScheme.error),
        ),
        TextButton(
          key: const Key('agent-usage-retry'),
          onPressed: _loading ? null : _load,
          child: const Text('重试'),
        ),
      ],
    ),
  );

  List<Widget> _content(
    AgentUsageReport report,
    ThemeData theme,
    JyPalette palette,
  ) => [
    Padding(
      key: const Key('agent-usage-window-summary'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        '${report.startDay} 至 ${report.endDay} · '
        '${report.windowDays} 个已记录预算日',
        style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
      ),
    ),
    if (widget.aiLabel != null)
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          '仅显示 ${widget.aiLabel} 的 Agent 用量。',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
    if (report.isEmpty)
      _empty(theme, palette)
    else ...[
      if (report.incomplete) _incomplete(report.totals, theme),
      _totals(report.totals, theme, palette),
      _dayList(report, theme, palette),
    ],
  ];

  Widget _empty(ThemeData theme, JyPalette palette) => Padding(
    key: const Key('agent-usage-empty'),
    padding: const EdgeInsets.symmetric(vertical: 40),
    child: Column(
      children: [
        Icon(Icons.data_usage, size: 40, color: palette.text3),
        const SizedBox(height: 12),
        Text('所选窗口内没有已记录的 Agent 用量', style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          '开启完整 Agent 后产生的用量与成本会出现在这里。',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ],
    ),
  );

  /// Says plainly that the sums below are a lower bound, with the counts that
  /// prove it, so an unresolved row is never read as a zero.
  Widget _incomplete(AgentUsageCounters totals, ThemeData theme) => Padding(
    key: const Key('agent-usage-incomplete'),
    padding: const EdgeInsets.only(bottom: 8),
    child: Material(
      color: theme.colorScheme.errorContainer,
      shape: JyShapes.slab,
      child: Padding(
        padding: const EdgeInsets.all(JySpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '数据不完整：以下合计只是下限',
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
            const SizedBox(height: JySpace.xs),
            if (totals.unknownUsageRequests > 0)
              Text(
                '${totals.unknownUsageRequests} 次请求的用量尚未解析',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
            if (totals.unsettledCostRows > 0)
              Text(
                '${totals.unsettledCostRows} 条成本记录尚未结算',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
          ],
        ),
      ),
    ),
  );

  Widget _totals(
    AgentUsageCounters totals,
    ThemeData theme,
    JyPalette palette,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const JySectionHeader(title: '窗口合计'),
      JyGroup(
        children: [
          _metric('请求数', '${totals.requests}', 'agent-usage-total-requests', theme, palette),
          _metric(
            '输入 token',
            groupDecimalDigits(totals.inputTokens),
            'agent-usage-total-inputTokens',
            theme,
            palette,
          ),
          _metric(
            '输出 token',
            groupDecimalDigits(totals.outputTokens),
            'agent-usage-total-outputTokens',
            theme,
            palette,
          ),
          _metric(
            'token 合计',
            groupDecimalDigits(totals.totalTokens),
            'agent-usage-total-totalTokens',
            theme,
            palette,
          ),
          _metric(
            '已结算成本（micros）',
            '${groupDecimalDigits(totals.costMicros.toString())} micros',
            'agent-usage-total-costMicros',
            theme,
            palette,
          ),
        ],
      ),
      Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.lg,
          JySpace.sm,
          JySpace.lg,
          0,
        ),
        child: Text(
          '金额按 micros 原样显示，不做货币换算。',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
    ],
  );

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
        // Wraps rather than truncating: a counter wider than int64 must stay
        // readable in full, never cut to an ellipsis that hides digits.
        Text(
          value,
          key: const Key('agent-usage-value'),
          style: theme.textTheme.titleMedium,
        ),
      ],
    ),
  );

  Widget _dayList(
    AgentUsageReport report,
    ThemeData theme,
    JyPalette palette,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      JySectionHeader(
        title: '每日记录',
        trailing: Text(
          '${report.days.length} 天',
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ),
      JyGroup(
        children: [
          for (final day in report.days) _dayRow(day, theme, palette),
        ],
      ),
    ],
  );

  Widget _dayRow(AgentUsageDay day, ThemeData theme, JyPalette palette) {
    final counters = day.counters;
    final quiet =
        counters.requests == 0 &&
        counters.costMicros == 0 &&
        counters.unsettledCostRows == 0;
    return Padding(
      key: Key('agent-usage-day-${day.day}'),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.lg,
        vertical: JySpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(day.day, style: theme.textTheme.titleSmall),
          const SizedBox(height: JySpace.xs),
          Text(
            quiet
                ? '当日没有已记录的用量'
                : '请求 ${counters.requests} · '
                      'token ${groupDecimalDigits(counters.totalTokens)} · '
                      '${groupDecimalDigits(counters.costMicros.toString())} micros',
            style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
          ),
          if (counters.unknownUsageRequests > 0)
            Text(
              '未知用量 ${counters.unknownUsageRequests} 次请求',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          if (counters.unsettledCostRows > 0)
            Text(
              '未结算成本 ${counters.unsettledCostRows} 条',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
        ],
      ),
    );
  }
}
