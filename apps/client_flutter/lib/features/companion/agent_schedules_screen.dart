import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/owner_visibility_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// Agent 定时任务最小客户端页。
///
/// 列表只读（GET）；暂停/恢复复用宿主既有的 `enabled` 写接口，宿主不可用时
/// 页面保持只读并说明。定时投递按各自计划执行，不挂钩未回复计数；通知文案保持中性。
class AgentSchedulesScreen extends StatefulWidget {
  const AgentSchedulesScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final AgentSchedulesApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<AgentSchedulesScreen> createState() => _AgentSchedulesScreenState();
}

class _AgentSchedulesScreenState extends State<AgentSchedulesScreen> {
  List<AgentScheduleItem>? _items;
  bool _loading = false;
  bool _failed = false;
  bool _busy = false;
  bool _writeUnavailable = false;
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

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) {
      setState(() {
        _sessionInvalid = true;
        _items = null;
        _loading = false;
        _failed = false;
      });
    }
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading || !_sessionMatches) {
      return;
    }
    setState(() {
      _items = null;
      _failed = false;
      _loading = true;
    });
    try {
      final items = await api.list(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = null;
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _toggle(AgentScheduleItem item) async {
    final api = widget.api;
    if (api == null || _busy || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      await api.setEnabled(item.scheduleId, !item.enabled);
      final items = await api.list(widget.aiAccountId!);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _items = items;
        _writeUnavailable = false;
      });
    } on HostRequestException {
      if (!mounted || !_sessionMatches) return;
      setState(() => _writeUnavailable = true);
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _writeUnavailable = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? 'Agent 定时任务'
              : 'Agent 定时任务 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('agent-schedules-refresh'),
            tooltip: '刷新',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: !_sessionMatches
              ? CompanionStatusPanel(
                  panelKey: const Key('agent-schedules-session-invalid'),
                  icon: Icons.lock_outline_rounded,
                  title: '内容已清除',
                  detail: '登录、锁定或账号已变化；请重新打开页面。',
                )
              : _body(context, bound),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return const Center(
        key: ValueKey('agent-schedules-loading'),
        child: Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取定时任务'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('agent-schedules-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '定时任务需要接入宿主连接；离线时不显示任何内容，也不做本机缓存。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('agent-schedules-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取定时任务',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('agent-schedules-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final items = _items;
    if (items == null) return const SizedBox.shrink();
    return ListView(
      key: const Key('agent-schedules-body'),
      padding: EdgeInsets.zero,
      children: [
        const CompanionHint(
          '定时投递按各自计划执行；跳过原因逐条列出。'
          '本页不做本机缓存，切换 AI、账号或锁屏即清空。',
        ),
        if (_writeUnavailable)
          const Text(
            '暂停/恢复未接入：宿主写接口暂不可用，本页保持只读。',
            key: Key('agent-schedules-write-unavailable'),
          ),
        JySlab(
          key: const Key('agent-schedules-list'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('定时任务', style: Theme.of(context).textTheme.titleSmall),
              if (items.isEmpty)
                const Text('暂无定时任务。')
              else
                for (final item in items)
                  ListTile(
                    key: Key('agent-schedules-item-${item.scheduleId}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(item.prompt),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '计划 ${item.recurrence} · 下次 ${item.dueAt} · '
                          '${item.enabled ? '已启用' : '已暂停'} · '
                          '最近结果 ${item.lastStatus ?? '无'}',
                        ),
                        // R3/T3：逐 scheduleId 展示各自的下次计划与跳过原因，
                        // 宿主没给时不显示推断值。
                        if (item.nextDueLocal != null || item.nextDueUtc != null)
                          Text(
                            '下次计划：${item.nextDueLocal ?? '宿主未给本地时刻'}'
                            '${item.nextDueUtc == null ? '' : '（UTC ${item.nextDueUtc!.toIso8601String()}）'}',
                            key: Key('agent-schedules-next-${item.scheduleId}'),
                          ),
                        if (item.pendingState != null)
                          Text(
                            '待处理状态：${_pendingLabel(item.pendingState!)}',
                            key: Key('agent-schedules-pending-${item.scheduleId}'),
                          ),
                        if (item.lastSkipReason != null)
                          Text(
                            '上次跳过：${_skipLabel(item.lastSkipReason!)}',
                            key: Key('agent-schedules-skip-${item.scheduleId}'),
                          ),
                      ],
                    ),
                    trailing: TextButton(
                      key: Key('agent-schedules-toggle-${item.scheduleId}'),
                      onPressed: _busy ? null : () => _toggle(item),
                      child: Text(item.enabled ? '暂停' : '恢复'),
                    ),
                  ),
            ],
          ),
        ),
        const SizedBox(height: JySpace.xxl),
      ],
    );
  }

  static String _pendingLabel(AgentSchedulePendingState state) =>
      switch (state) {
        AgentSchedulePendingState.scheduled => '已排程',
        AgentSchedulePendingState.disabled => '计划已停用',
      };

  static String _skipLabel(AgentScheduleSkipReason reason) => switch (reason) {
    AgentScheduleSkipReason.planDisabled => '计划已停用',
  };
}
