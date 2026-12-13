import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_api_client.dart';
import 'agent_run_controller.dart';
import 'agent_run_history_ui.dart';
import 'agent_run_models.dart';
import 'agent_run_timeline.dart';

/// One host-owned run: the history row plus the same live projection the chat
/// surface uses.
///
/// The row stays authoritative for metadata. When the run is still active the
/// screen attaches the existing [AgentRunTimeline], so approvals, tool steps,
/// cancel and steering keep working here. A run that had already finished when
/// it was opened has no retained event stream for this view, so only metadata
/// is shown — the screen never reconstructs an event log it did not receive.
final class AgentRunDetailScreen extends StatefulWidget {
  const AgentRunDetailScreen({super.key, required this.run, this.api});

  final AgentRunSummary run;

  /// The host read/control surface; null keeps the screen metadata-only.
  final AgentRunHistoryApi? api;

  @override
  State<AgentRunDetailScreen> createState() => _AgentRunDetailScreenState();
}

final class _AgentRunDetailScreenState extends State<AgentRunDetailScreen> {
  AgentRunController? _controller;
  late AgentRunStatus _status;

  /// True when the run was still active on open, so the live timeline stays
  /// attached even after it reaches a terminal status.
  late final bool _live;

  @override
  void initState() {
    super.initState();
    _status = widget.run.status;
    _live = !widget.run.isTerminal;
    final api = widget.api;
    if (api == null) return;
    final controller = AgentRunController(api: api)..addListener(_changed);
    _controller = controller;
    unawaited(controller.watch(widget.run.runId));
  }

  void _changed() {
    if (!mounted) return;
    final state = _controller?.state;
    setState(() {
      if (state != null) _status = state.status;
    });
  }

  @override
  void dispose() {
    final controller = _controller;
    controller?.removeListener(_changed);
    controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final run = widget.run;
    final view = AgentRunStatusView.of(_status);
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(title: const Text('运行详情')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          Row(
            children: [
              JyIconTile(icon: view.icon, color: view.accent(palette)),
              const SizedBox(width: JySpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      view.label,
                      key: const Key('agent-run-detail-status'),
                      style: theme.textTheme.titleMedium,
                    ),
                    Text(
                      '运行 ${run.runId}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: palette.text3,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const JySectionHeader(title: '概览'),
          JyGroup(
            children: [
              _tile('agent-run-detail-ai', 'AI 档案', run.aiId),
              _tile('agent-run-detail-conversation', '会话', run.conversationId),
              _tile(
                'agent-run-detail-policy',
                '策略版本',
                'v${run.policyRevision}',
              ),
              _tile('agent-run-detail-tools', '工具调用', '${run.toolsExecuted} 次'),
              _tile(
                'agent-run-detail-created',
                '创建时间',
                formatRunDetailTime(run.createdAt),
              ),
              _tile(
                'agent-run-detail-updated',
                '更新时间',
                formatRunDetailTime(run.updatedAt),
              ),
              if (run.completedAt case final completedAt?)
                _tile(
                  'agent-run-detail-completed',
                  '完成时间',
                  formatRunDetailTime(completedAt),
                ),
              if (run.errorCode case final code?)
                _tile('agent-run-detail-error', '错误码', code, failed: true),
              if (run.finalMessageId case final messageId?)
                _tile('agent-run-detail-final-message', '最终消息', messageId),
            ],
          ),
          if (_live && controller != null) ...[
            const JySectionHeader(title: '实时进度'),
            AgentRunTimeline(controller: controller),
          ] else if (controller == null)
            _note(theme, palette, '未连接到宿主，无法读取实时进度。')
          else
            _note(theme, palette, '本次运行已结束；历史视图只读取宿主提供的运行元数据，不显示事件回放。'),
        ],
      ),
    );
  }

  Widget _tile(String key, String label, String value, {bool failed = false}) =>
      ListTile(
        key: Key(key),
        contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
        dense: true,
        title: Text(label),
        subtitle: Text(
          value,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: failed ? Theme.of(context).colorScheme.error : null,
          ),
        ),
      );

  Widget _note(ThemeData theme, JyPalette palette, String message) => Padding(
    key: const Key('agent-run-detail-note'),
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      message,
      style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
    ),
  );
}
