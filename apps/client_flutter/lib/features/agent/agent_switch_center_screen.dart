import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_api_client.dart';
import 'agent_retirement_banner.dart';
import 'agent_run_history_screen.dart';
import 'agent_usage.dart';
import 'agent_usage_screen.dart';

final class AgentAiOption {
  const AgentAiOption({required this.id, required this.label});

  final String id;
  final String label;
}

/// Read-only run history and usage retained after host-Agent retirement.
final class AgentSwitchCenterScreen extends StatefulWidget {
  const AgentSwitchCenterScreen({
    super.key,
    required this.profiles,
    this.historyApi,
    this.usageApi,
  });

  final List<AgentAiOption> profiles;

  /// Read-only run history for the selected AI. Null leaves the entry disabled.
  final AgentRunHistoryApi? historyApi;

  /// Read-only usage and cost for the selected AI. Null leaves the entry disabled.
  final AgentUsageApi? usageApi;

  @override
  State<AgentSwitchCenterScreen> createState() =>
      _AgentSwitchCenterScreenState();
}

final class _AgentSwitchCenterScreenState
    extends State<AgentSwitchCenterScreen> {
  late String _aiId = widget.profiles.isEmpty ? '' : widget.profiles.first.id;

  void _selectAi(String? id) {
    if (id == null || id == _aiId) return;
    setState(() => _aiId = id);
  }

  void _openRunHistory() {
    final api = widget.historyApi;
    if (api == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            AgentRunHistoryScreen(api: api, aiId: _aiId.isEmpty ? null : _aiId),
      ),
    );
  }

  void _openUsage() {
    final api = widget.usageApi;
    if (api == null) return;
    String? label;
    for (final profile in widget.profiles) {
      if (profile.id == _aiId) label = profile.label;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AgentUsageScreen(
          api: api,
          aiId: _aiId.isEmpty ? null : _aiId,
          aiLabel: label,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Agent 历史与用量')),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        const AgentRetirementBanner(),
        const SizedBox(height: JySpace.lg),
        if (widget.profiles.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.lg),
            child: DropdownButtonFormField<String>(
              key: const Key('agent-profile-selector'),
              initialValue: _aiId,
              decoration: const InputDecoration(labelText: '选择 AI'),
              items: [
                for (final profile in widget.profiles)
                  DropdownMenuItem(
                    value: profile.id,
                    child: Text(profile.label),
                  ),
              ],
              onChanged: _selectAi,
            ),
          ),
        if (widget.profiles.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: JySpace.lg),
            child: Text('未选择 AI 时显示全部可读取的历史与用量。'),
          ),
        ListTile(
          key: const Key('agent-run-history-entry'),
          contentPadding: EdgeInsets.zero,
          leading: const JyIconTile(icon: Icons.history),
          title: const Text('Agent 运行历史'),
          subtitle: const Text('宿主 Agent 退役前的状态、时间与工具调用'),
          trailing: const Icon(Icons.chevron_right),
          onTap: widget.historyApi == null ? null : _openRunHistory,
        ),
        ListTile(
          key: const Key('agent-usage-entry'),
          contentPadding: EdgeInsets.zero,
          enabled: widget.usageApi != null,
          leading: const JyIconTile(icon: Icons.pie_chart_outline),
          title: const Text('Agent 用量与成本'),
          subtitle: const Text('已记录预算日的 token 与已结算成本'),
          trailing: const Icon(Icons.chevron_right),
          onTap: widget.usageApi == null ? null : _openUsage,
        ),
      ],
    ),
  );
}
