import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_retirement_banner.dart';
import 'agent_run_history_ui.dart';
import 'agent_run_models.dart';

/// Metadata retained for one host-Agent run after host-Agent retirement.
final class AgentRunDetailScreen extends StatelessWidget {
  const AgentRunDetailScreen({super.key, required this.run});

  final AgentRunSummary run;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = JyPalette.of(context);
    final view = AgentRunStatusView.of(run.status);
    return Scaffold(
      appBar: AppBar(title: const Text('运行详情')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const AgentRetirementBanner(),
          const SizedBox(height: JySpace.lg),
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
              _tile(context, 'agent-run-detail-ai', 'AI 档案', run.aiId),
              _tile(
                context,
                'agent-run-detail-conversation',
                '会话',
                run.conversationId,
              ),
              _tile(
                context,
                'agent-run-detail-policy',
                '策略版本',
                'v${run.policyRevision}',
              ),
              _tile(
                context,
                'agent-run-detail-tools',
                '工具调用',
                '${run.toolsExecuted} 次',
              ),
              _tile(
                context,
                'agent-run-detail-created',
                '创建时间',
                formatRunDetailTime(run.createdAt),
              ),
              _tile(
                context,
                'agent-run-detail-updated',
                '更新时间',
                formatRunDetailTime(run.updatedAt),
              ),
              if (run.completedAt case final completedAt?)
                _tile(
                  context,
                  'agent-run-detail-completed',
                  '完成时间',
                  formatRunDetailTime(completedAt),
                ),
              if (run.errorCode case final code?)
                _tile(
                  context,
                  'agent-run-detail-error',
                  '错误码',
                  code,
                  failed: true,
                ),
              if (run.finalMessageId case final messageId?)
                _tile(
                  context,
                  'agent-run-detail-final-message',
                  '最终消息',
                  messageId,
                ),
            ],
          ),
          Padding(
            key: const Key('agent-run-detail-note'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '历史详情仅展示运行元数据，不显示事件回放、审批、取消或干预。',
              style: theme.textTheme.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tile(
    BuildContext context,
    String key,
    String label,
    String value, {
    bool failed = false,
  }) => ListTile(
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
}
