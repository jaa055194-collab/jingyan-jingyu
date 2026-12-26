import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

const agentRetirementMessage = '宿主 Agent 已退役，由本机 DSH 执行；历史仅只读';

/// Explains why a former host-Agent surface contains history but no controls.
final class AgentRetirementBanner extends StatelessWidget {
  const AgentRetirementBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      key: const Key('agent-retirement-banner'),
      padding: const EdgeInsets.all(JySpace.md),
      decoration: BoxDecoration(
        color: colors.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, color: colors.onSecondaryContainer),
          const SizedBox(width: JySpace.md),
          Expanded(
            child: Text(
              agentRetirementMessage,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colors.onSecondaryContainer),
            ),
          ),
        ],
      ),
    );
  }
}
