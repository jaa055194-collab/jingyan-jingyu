import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'agent_approval_card.dart';
import 'agent_run_controller.dart';
import 'agent_run_models.dart';

/// Live, resumable run projection for the owner↔AI direct-chat surface.
final class AgentRunTimeline extends StatefulWidget {
  const AgentRunTimeline({super.key, required this.controller});

  final AgentRunController controller;

  @override
  State<AgentRunTimeline> createState() => _AgentRunTimelineState();
}

final class _AgentRunTimelineState extends State<AgentRunTimeline> {
  /// Below these heights the optional header / steering rows are dropped so the
  /// event list (which carries the approval card) always fits without
  /// overflowing the chat column.
  static const double _minHeaderHeight = 120;
  static const double _minSteeringHeight = 220;

  final _steering = TextEditingController();
  final _eventsScroll = ScrollController();
  final _busyApprovals = <String>{};
  Timer? _ttlTick;
  int _lastEventSeq = 0;
  bool _followLatest = true;

  @override
  void initState() {
    super.initState();
    _eventsScroll.addListener(() {
      if (!_eventsScroll.hasClients) return;
      _followLatest =
          _eventsScroll.position.maxScrollExtent -
              _eventsScroll.position.pixels <
          80;
    });
    // The host still owns timeout denial. This tick only keeps the visible TTL
    // honest when no approval_resolved event has arrived yet.
    _ttlTick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final now = widget.controller.now();
      if (widget.controller.approvals.any((request) => !request.isResolved)) {
        setState(() {});
      } else if (now.millisecondsSinceEpoch == 0) {
        // No-op branch keeps the clock injectable without a separate ticker.
      }
    });
  }

  @override
  void dispose() {
    _ttlTick?.cancel();
    _steering.dispose();
    _eventsScroll.dispose();
    super.dispose();
  }

  Future<void> _action(Future<void> Function() action) async {
    try {
      await action();
    } on Object {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('操作未被宿主确认，请检查连接后重试。')));
    }
  }

  Future<void> _decide(
    AgentApprovalRequest request,
    AgentApprovalDecision decision,
  ) async {
    if (_busyApprovals.contains(request.approvalId) ||
        request.isExpired(widget.controller.now())) {
      return;
    }
    setState(() => _busyApprovals.add(request.approvalId));
    await _action(() => widget.controller.decide(request.approvalId, decision));
    if (mounted) setState(() => _busyApprovals.remove(request.approvalId));
  }

  void _scheduleLatest(AgentRunController controller) {
    if (controller.entries.isEmpty) return;
    final latest = controller.entries.last.seq;
    if (latest == _lastEventSeq) return;
    _lastEventSeq = latest;
    if (!_followLatest) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _eventsScroll.hasClients) {
        _eventsScroll.jumpTo(_eventsScroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      _scheduleLatest(controller);
      final state = controller.state;
      final running = state == null || !state.isTerminal;
      final status = switch (state?.status) {
        null => '正在连接',
        AgentRunStatus.queued => '任务正在排队中（第 ${state?.queuePosition ?? 1} 位）',
        AgentRunStatus.running => controller.connected ? '运行中' : '正在恢复',
        AgentRunStatus.awaitingApproval => '等待审批',
        AgentRunStatus.completed => '运行已完成',
        AgentRunStatus.failed => '运行失败',
        AgentRunStatus.cancelled => '运行已取消',
      };
      final theme = Theme.of(context);
      // The chat surface gives this panel a share of the pane rather than a
      // fixed 66% of the window, so a short pane (keyboard open, small window)
      // never overflows the chat column. The event list is always kept: it is
      // where the approval card lives.
      return LayoutBuilder(
        builder: (context, constraints) {
          final wanted = (MediaQuery.sizeOf(context).height * 0.66).clamp(
            320.0,
            560.0,
          );
          final bounded = constraints.hasBoundedHeight;
          final timelineHeight = bounded
              ? math.min(wanted, constraints.maxHeight)
              : wanted;
          final showHeader = timelineHeight >= _minHeaderHeight;
          final showSteering = timelineHeight >= _minSteeringHeight;
          return Container(
            key: const Key('agent-run-timeline'),
            height: timelineHeight,
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLow,
              border: Border(
                top: BorderSide(color: theme.colorScheme.outlineVariant),
                bottom: BorderSide(color: theme.colorScheme.outlineVariant),
              ),
            ),
            child: Column(
              children: [
                if (showHeader)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    child: Row(
                      children: [
                        Icon(
                          running ? Icons.play_circle_outline : Icons.task_alt,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Agent 运行',
                                style: theme.textTheme.titleSmall,
                              ),
                              Text(status, style: theme.textTheme.bodySmall),
                            ],
                          ),
                        ),
                        if (state != null && !state.isTerminal)
                          OutlinedButton(
                            key: const Key('agent-run-cancel'),
                            onPressed: () => _action(controller.cancel),
                            child: const Text('取消运行'),
                          ),
                      ],
                    ),
                  ),
                if (showHeader && controller.notice != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      controller.notice!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                Expanded(
                  child: ListView(
                    controller: _eventsScroll,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    children: [
                      if (controller.entries.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(16),
                          child: Text('等待宿主发送运行事件…'),
                        ),
                      for (
                        var index = 0;
                        index < controller.entries.length;
                        index++
                      )
                        _entry(controller, index),
                    ],
                  ),
                ),
                if (showSteering)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('agent-run-steering-input'),
                            controller: _steering,
                            enabled: state != null && !state.isTerminal,
                            minLines: 1,
                            maxLines: 2,
                            decoration: const InputDecoration(
                              labelText: '引导本次运行',
                              hintText: '例如：先只读取，不要写入',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ValueListenableBuilder<TextEditingValue>(
                          valueListenable: _steering,
                          builder: (context, value, _) => IconButton(
                            key: const Key('agent-run-steering-send'),
                            tooltip: '发送引导',
                            onPressed:
                                state != null &&
                                    !state.isTerminal &&
                                    value.text.trim().isNotEmpty
                                ? () {
                                    final text = _steering.text;
                                    _steering.clear();
                                    _action(() => controller.steer(text));
                                  }
                                : null,
                            icon: const Icon(Icons.send_outlined),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      );
    },
  );

  Widget _entry(AgentRunController controller, int index) {
    final entry = controller.entries[index];
    if (entry.kind == AgentTimelineEntryKind.approval &&
        entry.approvalId != null) {
      final id = entry.approvalId!;
      final isLatest = !controller.entries
          .skip(index + 1)
          .any((later) => later.approvalId == id);
      final request = controller.approvals
          .where((approval) => approval.approvalId == id)
          .firstOrNull;
      if (isLatest && request != null) {
        if (_busyApprovals.contains(id)) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Text('正在提交审批决定…'),
          );
        }
        return AgentApprovalCard(
          request: request,
          now: controller.now(),
          onDecision: (decision) => _decide(request, decision),
          onDenyAndStop: () =>
              _action(() => controller.denyAndStop(request.approvalId)),
        );
      }
    }
    final icon = switch (entry.kind) {
      AgentTimelineEntryKind.runStarted => Icons.play_arrow_outlined,
      AgentTimelineEntryKind.modelText => Icons.smart_toy_outlined,
      AgentTimelineEntryKind.tool => Icons.build_outlined,
      AgentTimelineEntryKind.approval => Icons.shield_outlined,
      AgentTimelineEntryKind.terminal =>
        entry.failed ? Icons.error_outline : Icons.check_circle_outline,
    };
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(child: Icon(icon, size: 20)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.title,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: entry.failed ? theme.colorScheme.error : null,
                  ),
                ),
                if (entry.toolName != null) Text(entry.toolName!),
                if (entry.body.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(entry.body),
                  ),
                if (entry.running)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: LinearProgressIndicator(),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
