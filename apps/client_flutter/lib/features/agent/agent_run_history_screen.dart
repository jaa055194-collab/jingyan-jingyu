import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_api_client.dart';
import 'agent_retirement_banner.dart';
import 'agent_run_detail_screen.dart';
import 'agent_run_history_ui.dart';
import 'agent_run_models.dart';

/// Owner-scoped, newest-first Agent run history.
///
/// This surface is read-only: every row comes from the host's bounded metadata
/// list, and the detail route displays only that retained metadata row.
/// A failed read never falls back to a cached or fabricated row.
final class AgentRunHistoryScreen extends StatefulWidget {
  const AgentRunHistoryScreen({
    super.key,
    required this.api,
    this.aiId,
    this.limit = AgentRunSummary.defaultLimit,
  });

  /// The host read surface; null (no connection) renders the error state.
  final AgentRunHistoryApi? api;

  /// Narrows the page to one AI profile, matching the host's optional filter.
  final String? aiId;

  /// Requested page size, bounded to 1..50 by the API client.
  final int limit;

  @override
  State<AgentRunHistoryScreen> createState() => _AgentRunHistoryScreenState();
}

final class _AgentRunHistoryScreenState extends State<AgentRunHistoryScreen> {
  List<AgentRunSummary>? _runs;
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
        _runs = null;
        _loading = false;
        _loaded = true;
        _error = '未连接到宿主，无法读取 Agent 运行历史。';
      });
      return;
    }
    try {
      final runs = await api.listRuns(limit: widget.limit, aiId: widget.aiId);
      if (!mounted) return;
      setState(() {
        _runs = runs;
        _loading = false;
        _loaded = true;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        // A failed read shows the failure alone: rows from an earlier read are
        // not a stand-in for what the host answered this time.
        _runs = null;
        _loading = false;
        _loaded = true;
        _error = '无法读取 Agent 运行历史；请检查连接后重试。';
      });
    }
  }

  void _open(AgentRunSummary run) {
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(builder: (_) => AgentRunDetailScreen(run: run)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final runs = _runs;
    final error = _error;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Agent 运行历史'),
        actions: [
          IconButton(
            key: const Key('agent-run-history-refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const AgentRetirementBanner(),
          const SizedBox(height: JySpace.lg),
          if (_loading && !_loaded)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: LinearProgressIndicator(
                key: Key('agent-run-history-loading'),
                semanticsLabel: '正在读取 Agent 运行历史',
              ),
            ),
          if (_loading && _loaded)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (widget.aiId != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '仅显示当前 AI 的运行记录。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text3,
                ),
              ),
            ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    error,
                    key: const Key('agent-run-history-error'),
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                  TextButton(
                    key: const Key('agent-run-history-retry'),
                    onPressed: _loading ? null : _load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          if (_loaded &&
              !_loading &&
              error == null &&
              (runs == null || runs.isEmpty))
            _empty(theme, palette),
          if (runs != null && runs.isNotEmpty) ...[
            JySectionHeader(
              title: '最近运行',
              trailing: Text(
                '${runs.length} 条',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: palette.text3,
                ),
              ),
            ),
            JyGroup(children: [for (final run in runs) _row(run, theme)]),
          ],
        ],
      ),
    );
  }

  Widget _empty(ThemeData theme, JyPalette palette) => Padding(
    key: const Key('agent-run-history-empty'),
    padding: const EdgeInsets.symmetric(vertical: 40),
    child: Column(
      children: [
        Icon(Icons.history_toggle_off, size: 40, color: palette.text3),
        const SizedBox(height: 12),
        Text('还没有 Agent 运行记录', style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          '宿主 Agent 退役前的运行记录会显示在这里。',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(color: palette.text3),
        ),
      ],
    ),
  );

  Widget _row(AgentRunSummary run, ThemeData theme) {
    final palette = JyPalette.of(context);
    final view = AgentRunStatusView.of(run.status);
    return ListTile(
      key: Key('agent-run-history-row-${run.runId}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
      leading: JyIconTile(icon: view.icon, color: view.accent(palette)),
      title: Text(view.label),
      subtitle: Text(
        '${formatRunListTime(run.createdAt)} · ${run.toolsExecuted} 次工具 · '
        '${run.conversationId}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _open(run),
    );
  }
}
