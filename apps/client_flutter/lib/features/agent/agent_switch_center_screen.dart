import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_api_client.dart';
import 'agent_policy.dart';
import 'agent_policy_controller.dart';
import 'agent_run_history_screen.dart';
import 'agent_usage.dart';
import 'agent_usage_screen.dart';

final class AgentAiOption {
  const AgentAiOption({required this.id, required this.label});

  final String id;
  final String label;
}

/// Per-AI L0–L4 controls. The server snapshot is authoritative; editing only
/// changes a draft until the explicit save action receives a valid PUT response.
final class AgentSwitchCenterScreen extends StatefulWidget {
  const AgentSwitchCenterScreen({
    super.key,
    required this.api,
    required this.profiles,
    this.historyApi,
    this.usageApi,
  });

  final AgentPolicyApi? api;
  final List<AgentAiOption> profiles;

  /// Read-only run history for the selected AI. Null (no host connection)
  /// leaves the history entry visible but disabled.
  final AgentRunHistoryApi? historyApi;

  /// Read-only usage and cost for the selected AI. Null (no host connection)
  /// leaves the usage entry visible but disabled.
  final AgentUsageApi? usageApi;

  @override
  State<AgentSwitchCenterScreen> createState() =>
      _AgentSwitchCenterScreenState();
}

final class _AgentSwitchCenterScreenState
    extends State<AgentSwitchCenterScreen> {
  late String _aiId;
  late AgentPolicyController _controller;
  final _budgetControllers = <String, TextEditingController>{};
  String? _validation;

  static const _budgetLabels = <String, String>{
    'maxSteps': '单次运行步数',
    'maxToolCalls': '单次工具调用数',
    'maxTokens': '单次 token 上限',
    'maxCostMicros': '单次费用上限（micros）',
    'maxDurationSeconds': '单次时长上限（秒）',
    'dailyTokens': '每日 token 上限',
    'dailyCostMicros': '每日费用上限（micros）',
    'toolCountCap': '工具数量上限',
  };

  @override
  void initState() {
    super.initState();
    for (final name in _budgetLabels.keys) {
      _budgetControllers[name] = TextEditingController();
    }
    _aiId = widget.profiles.isEmpty ? '' : widget.profiles.first.id;
    _createController();
  }

  void _createController() {
    _controller = AgentPolicyController(aiId: _aiId, api: widget.api)
      ..addListener(_policyChanged);
    unawaited(_controller.load());
  }

  void _policyChanged() {
    final budget = _controller.draft?.budgets;
    if (budget != null) {
      final values = <String, int>{
        'maxSteps': budget.maxSteps,
        'maxToolCalls': budget.maxToolCalls,
        'maxTokens': budget.maxTokens,
        'maxCostMicros': budget.maxCostMicros,
        'maxDurationSeconds': budget.maxDurationSeconds,
        'dailyTokens': budget.dailyTokens,
        'dailyCostMicros': budget.dailyCostMicros,
        'toolCountCap': budget.toolCountCap,
      };
      for (final entry in values.entries) {
        final controller = _budgetControllers[entry.key]!;
        final text = '${entry.value}';
        if (controller.text != text) controller.text = text;
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.dispose();
    for (final controller in _budgetControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _selectAi(String? id) {
    if (id == null || id == _aiId || _controller.busy) return;
    _controller
      ..removeListener(_policyChanged)
      ..dispose();
    setState(() {
      _aiId = id;
      _validation = null;
      _createController();
    });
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

  AgentBudget? _readBudget(AgentBudget current) {
    int? number(String name) {
      final value = int.tryParse(_budgetControllers[name]!.text.trim());
      return value == null || value < 1 ? null : value;
    }

    final values = <String, int>{};
    for (final name in _budgetLabels.keys) {
      final value = number(name);
      if (value == null) return null;
      values[name] = value;
    }
    return AgentBudget(
      maxSteps: values['maxSteps'] ?? current.maxSteps,
      maxToolCalls: values['maxToolCalls'] ?? current.maxToolCalls,
      maxTokens: values['maxTokens'] ?? current.maxTokens,
      maxCostMicros: values['maxCostMicros'] ?? current.maxCostMicros,
      maxDurationSeconds:
          values['maxDurationSeconds'] ?? current.maxDurationSeconds,
      dailyTokens: values['dailyTokens'] ?? current.dailyTokens,
      dailyCostMicros: values['dailyCostMicros'] ?? current.dailyCostMicros,
      toolCountCap: values['toolCountCap'] ?? current.toolCountCap,
    );
  }

  Future<void> _save() async {
    final draft = _controller.draft;
    if (draft == null || _controller.busy) return;
    var next = draft;
    if (draft.masterEnabled) {
      final budget = _readBudget(draft.budgets);
      if (budget == null) {
        setState(() => _validation = '预算必须是大于 0 的整数，请检查后重试。');
        return;
      }
      next = draft.copyWith(budgets: budget);
    }
    setState(() => _validation = null);
    _controller.updateDraft(next);
    await _controller.save();
  }

  @override
  Widget build(BuildContext context) {
    final draft = _controller.draft;
    final enabled = _controller.loaded && !_controller.busy;
    return Scaffold(
      appBar: AppBar(title: const Text('Agent 开关中心')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          ListTile(
            key: const Key('agent-run-history-entry'),
            contentPadding: EdgeInsets.zero,
            leading: const JyIconTile(icon: Icons.history),
            title: const Text('Agent 运行历史'),
            subtitle: const Text('最近运行的状态、时间与工具调用'),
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
          const Divider(height: JySpace.xl),
          if (widget.profiles.length > 1)
            DropdownButtonFormField<String>(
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
              onChanged: enabled ? _selectAi : null,
            ),
          if (widget.profiles.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text('没有已解析档案的本人 AI。请先在 AI 页面读取档案，再管理 Agent 策略。'),
            ),
          if (_controller.busy && !_controller.loaded)
            const LinearProgressIndicator(semanticsLabel: '正在读取 Agent 策略'),
          if (_controller.error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  TextButton(
                    key: const Key('agent-policy-retry'),
                    onPressed: _controller.busy ? null : _controller.load,
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          SwitchListTile(
            key: const Key('agent-master-switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Agent 总开关'),
            subtitle: const Text('按 AI 保存，默认关闭；关闭后不会启动完整 Agent'),
            value: draft?.masterEnabled ?? false,
            onChanged: enabled
                ? (value) => _controller.updateDraft(
                    draft!.copyWith(masterEnabled: value),
                  )
                : null,
          ),
          const Text('现有普通聊天与 4 步轻量 Agent 不受此页影响。'),
          if (_validation case final validation?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                validation,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton(
              key: const Key('agent-policy-save'),
              onPressed: enabled ? _save : null,
              child: Text(_controller.busy ? '正在保存…' : '保存 Agent 设置'),
            ),
          ),
          if (draft?.masterEnabled == true) ..._enabledSections(draft!),
        ],
      ),
    );
  }

  List<Widget> _enabledSections(AgentPolicy draft) => [
    const JySectionHeader(title: '场景'),
    JyGroup(
      children: [
        _switch(
          key: 'agent-private-chat',
          title: '私聊',
          subtitle: '仅本人 ↔ 本人 AI 的 canonical 私聊',
          value: draft.privateChatEnabled,
          onChanged: (value) =>
              _update(draft.copyWith(privateChatEnabled: value)),
        ),
        for (final item in const [
          ('agent-group-chat', '群聊'),
          ('agent-voice', '语音通话'),
          ('agent-proactive', '主动联系'),
          ('agent-schedule', '定时任务'),
        ])
          _switch(
            key: item.$1,
            title: item.$2,
            subtitle: '本阶段不可用',
            value: false,
            onChanged: null,
          ),
      ],
    ),
    const JySectionHeader(title: '能力'),
    JyGroup(
      children: [
        _capability('planning', '规划', draft.planningEnabled),
        _capability('skills', '技能', draft.skillsEnabled),
        _capability('memoryRead', '记忆读取', draft.memoryReadEnabled),
        _capability('memoryWrite', '记忆写入', draft.memoryWriteEnabled),
        _capability('fileRead', '文件读取', draft.fileReadEnabled),
        _capability('fileWrite', '文件写入', draft.fileWriteEnabled),
        _capability('web', '联网', draft.webEnabled),
        _capability('appRead', '应用内读工具', draft.appReadEnabled),
        _capability('appWrite', '应用内写工具', draft.appWriteEnabled),
        _capability('externalMcp', '外部 MCP', draft.externalMcpEnabled),
        // The nine additive P2 read-only families appear only when the host
        // projected them (extended caps=additive document). On an old host they
        // are hidden and saves keep the legacy closed body.
        if (draft.knowsAdditiveCapabilities)
          for (final family in AgentPolicy.additiveFamilies)
            _capability(
              family.capability,
              family.label,
              _familyEnabled(draft, family.capability),
              subtitle: family.toolId,
            ),
        // The three P3 owner-on-behalf write families appear only when the
        // host projected them (the caps=additive-write document). On a v1 or
        // additive snapshot they are hidden, and the save body keeps that
        // narrower closed shape instead of defaulting the write bits off.
        if (draft.knowsWriteCapabilities)
          for (final family in AgentPolicy.writeFamilies)
            _capability(
              family.capability,
              family.label,
              _familyEnabled(draft, family.capability),
              subtitle: family.toolId,
            ),
        _switch(
          key: 'agent-parallel-subagents',
          title: '并行子代理（永久关闭）',
          subtitle: '此能力不可在本客户端开启',
          value: false,
          onChanged: null,
        ),
      ],
    ),
    const JySectionHeader(title: '工具授权'),
    Text(
      '命令行已启用，但默认每次询问；写入、外部与命令行不能会话或始终允许。',
      style: Theme.of(context).textTheme.bodySmall,
    ),
    JyGroup(
      children: [
        for (final tool in draft.displayTools)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: DropdownButtonFormField<AgentGrant>(
              key: Key('agent-grant-${tool.id}'),
              initialValue: draft.grantFor(tool.id),
              decoration: InputDecoration(
                labelText: '${tool.label} · ${tool.id}',
              ),
              items: [
                for (final grant in _allowedGrants(tool))
                  DropdownMenuItem(
                    value: grant,
                    child: Text(_grantLabel(grant)),
                  ),
              ],
              onChanged: _controller.busy
                  ? null
                  : (value) {
                      if (value != null) {
                        _update(draft.withToolGrant(tool.id, value));
                      }
                    },
            ),
          ),
      ],
    ),
    const JySectionHeader(title: '预算'),
    JyGroup(
      children: [
        for (final entry in _budgetLabels.entries)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: TextField(
              key: Key('agent-budget-${entry.key}'),
              controller: _budgetControllers[entry.key],
              enabled: !_controller.busy,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: entry.value),
            ),
          ),
      ],
    ),
    const JySectionHeader(title: '审计详细度'),
    DropdownButtonFormField<AgentAuditDetail>(
      key: const Key('agent-audit-detail'),
      initialValue: draft.auditDetail,
      decoration: const InputDecoration(labelText: '审计详细度'),
      items: const [
        DropdownMenuItem(value: AgentAuditDetail.metadata, child: Text('仅元数据')),
        DropdownMenuItem(
          value: AgentAuditDetail.argsAndResults,
          child: Text('参数与结果摘要（限长并脱敏）'),
        ),
      ],
      onChanged: null,
    ),
    const Padding(
      padding: EdgeInsets.only(top: 8),
      child: Text('宿主策略 v1 尚未提供审计详细度保存字段；本页不会静默丢弃或伪造该设置。'),
    ),
  ];

  Iterable<AgentGrant> _allowedGrants(AgentToolDefinition tool) {
    if (tool.tier != AgentToolTier.read) {
      return const [AgentGrant.deny, AgentGrant.ask];
    }
    return [
      AgentGrant.deny,
      AgentGrant.ask,
      AgentGrant.sessionAllow,
      if (tool.id == 'read' || tool.id == 'ls') AgentGrant.always,
    ];
  }

  static String _grantLabel(AgentGrant grant) => switch (grant) {
    AgentGrant.deny => '禁止',
    AgentGrant.ask => '每次询问',
    AgentGrant.sessionAllow => '本会话允许',
    AgentGrant.always => '始终允许',
  };

  Widget _capability(
    String name,
    String title,
    bool value, {
    String subtitle = '默认关闭',
  }) => _switch(
    key: 'agent-capability-$name',
    title: title,
    subtitle: subtitle,
    value: value,
    onChanged: (enabled) => _update(_capabilityDraft(name, enabled)),
  );

  bool _familyEnabled(AgentPolicy draft, String name) => switch (name) {
    'appReadConversations' => draft.appReadConversationsEnabled,
    'appReadMessages' => draft.appReadMessagesEnabled,
    'appReadGroups' => draft.appReadGroupsEnabled,
    'appReadProfile' => draft.appReadProfileEnabled,
    'appReadSearch' => draft.appReadSearchEnabled,
    'appReadFavorites' => draft.appReadFavoritesEnabled,
    'appReadSchedule' => draft.appReadScheduleEnabled,
    'appReadMoments' => draft.appReadMomentsEnabled,
    'appReadPersona' => draft.appReadPersonaEnabled,
    'appWriteMessage' => draft.appWriteMessageEnabled,
    'appWriteSchedule' => draft.appWriteScheduleEnabled,
    'appWriteMoment' => draft.appWriteMomentEnabled,
    _ => throw ArgumentError.value(name),
  };

  AgentPolicy _capabilityDraft(String name, bool value) {
    final draft = _controller.draft!;
    return switch (name) {
      'planning' => draft.copyWith(planningEnabled: value),
      'skills' => draft.copyWith(skillsEnabled: value),
      'memoryRead' => draft.copyWith(memoryReadEnabled: value),
      'memoryWrite' => draft.copyWith(memoryWriteEnabled: value),
      'fileRead' => draft.copyWith(fileReadEnabled: value),
      'fileWrite' => draft.copyWith(fileWriteEnabled: value),
      'web' => draft.copyWith(webEnabled: value),
      'appRead' => draft.copyWith(appReadEnabled: value),
      'appWrite' => draft.copyWith(appWriteEnabled: value),
      'externalMcp' => draft.copyWith(externalMcpEnabled: value),
      'appReadConversations' => draft.copyWith(
        appReadConversationsEnabled: value,
      ),
      'appReadMessages' => draft.copyWith(appReadMessagesEnabled: value),
      'appReadGroups' => draft.copyWith(appReadGroupsEnabled: value),
      'appReadProfile' => draft.copyWith(appReadProfileEnabled: value),
      'appReadSearch' => draft.copyWith(appReadSearchEnabled: value),
      'appReadFavorites' => draft.copyWith(appReadFavoritesEnabled: value),
      'appReadSchedule' => draft.copyWith(appReadScheduleEnabled: value),
      'appReadMoments' => draft.copyWith(appReadMomentsEnabled: value),
      'appReadPersona' => draft.copyWith(appReadPersonaEnabled: value),
      'appWriteMessage' => draft.copyWith(appWriteMessageEnabled: value),
      'appWriteSchedule' => draft.copyWith(appWriteScheduleEnabled: value),
      'appWriteMoment' => draft.copyWith(appWriteMomentEnabled: value),
      _ => throw ArgumentError.value(name),
    };
  }

  Widget _switch({
    required String key,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) => SwitchListTile(
    key: Key(key),
    title: Text(title),
    subtitle: Text(subtitle),
    value: value,
    onChanged: _controller.busy ? null : onChanged,
  );

  void _update(AgentPolicy policy) => _controller.updateDraft(policy);
}
