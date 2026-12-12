import 'package:material_ui/material_ui.dart';

import 'agent_policy.dart';
import 'agent_redaction.dart';
import 'agent_run_models.dart';

/// Inline approval for one exact host-owned tool invocation.
///
/// The server supplies the expiry and tier. The client applies a second
/// bounded/redacted summary boundary and never offers a session grant for a
/// write, external or shell action.
final class AgentApprovalCard extends StatelessWidget {
  const AgentApprovalCard({
    super.key,
    required this.request,
    required this.now,
    required this.onDecision,
    required this.onDenyAndStop,
  });

  final AgentApprovalRequest request;
  final DateTime now;
  final ValueChanged<AgentApprovalDecision> onDecision;
  final VoidCallback onDenyAndStop;

  static String tierLabel(AgentToolTier tier) => switch (tier) {
    AgentToolTier.read => '读取',
    AgentToolTier.write => '写入',
    AgentToolTier.external => '外部',
    AgentToolTier.execute => '命令行',
  };

  /// Per-tool label of the write payload block.
  static String _previewLabel(String toolName) => switch (toolName) {
    'send_message' || 'create_scheduled_message' => '即将发送的正文',
    'write_memory' => '即将记住的内容',
    'publish_moment' => '即将发布的动态',
    _ => '即将写入的内容',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final expired = request.isExpired(now);
    final summary = AgentSafeSummary.summarize(request.argumentsSummary);
    final reason = AgentSafeSummary.summarize(request.reason);
    final expiry = request.expiresAt.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    final ttl =
        '有效期至 ${two(expiry.hour)}:${two(expiry.minute)}:${two(expiry.second)}';

    return Card(
      key: Key('agent-approval-${request.approvalId}'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  expired ? Icons.timer_off_outlined : Icons.shield_outlined,
                  color: expired ? colors.error : colors.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    expired ? '审批已过期' : '需要批准工具调用',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    request.toolName,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  tierLabel(request.tier),
                  style: theme.textTheme.labelLarge,
                ),
              ],
            ),
            const SizedBox(height: 12),
            // C1: the write payload the owner is approving, verbatim and
            // unmasked, above the body-free summary box. Plain text only: no
            // Markdown and no link parsing, because this is untrusted model
            // output rendered inside the chat surface.
            if (request.preview case final preview?) ...[
              Text(_previewLabel(request.toolName), style: theme.textTheme.labelMedium),
              const SizedBox(height: 4),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    preview,
                    maxLines: 8,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ),
              if (request.previewTruncated)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '内容较长，已截断显示。',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              const SizedBox(height: 8),
            ],
            Text('参数摘要（已限长并脱敏）', style: theme.textTheme.labelMedium),
            const SizedBox(height: 4),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  summary.isEmpty ? '（无参数摘要）' : summary,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text('原因：${reason.isEmpty ? '宿主未提供' : reason}'),
            const SizedBox(height: 4),
            Text(ttl, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            if (expired)
              Semantics(
                liveRegion: true,
                child: Text(
                  '已过期，宿主已按超时拒绝；工具未执行。',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.error,
                  ),
                ),
              )
            else if (request.resolvedDecision case final decision?)
              Text(
                '已处理：${switch (decision) {
                  AgentApprovalDecision.once => '允许一次',
                  AgentApprovalDecision.always => '本会话允许',
                  AgentApprovalDecision.deny => '拒绝',
                }}',
              )
            else if (request.deniedByTimeout)
              const Text('已按超时拒绝；工具未执行。')
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: Key('agent-approval-once-${request.approvalId}'),
                    onPressed: () => onDecision(AgentApprovalDecision.once),
                    child: const Text('允许一次'),
                  ),
                  if (request.offersSessionAllow)
                    OutlinedButton(
                      key: Key('agent-approval-always-${request.approvalId}'),
                      onPressed: () => onDecision(AgentApprovalDecision.always),
                      child: const Text('本会话允许'),
                    ),
                  OutlinedButton(
                    key: Key('agent-approval-deny-${request.approvalId}'),
                    onPressed: () => onDecision(AgentApprovalDecision.deny),
                    child: const Text('拒绝'),
                  ),
                  TextButton(
                    key: Key('agent-approval-stop-${request.approvalId}'),
                    style: TextButton.styleFrom(foregroundColor: colors.error),
                    onPressed: onDenyAndStop,
                    child: const Text('拒绝并停止'),
                  ),
                ],
              ),
              if (!request.offersSessionAllow)
                Text(
                  '写入、外部与命令行操作每次都需要确认。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
