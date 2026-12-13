import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';
import 'agent_run_models.dart';

/// Visual weight of one run status in the history surfaces.
enum AgentRunStatusTone { quiet, active, attention, failure }

/// Owner-facing presentation of one [AgentRunStatus].
///
/// The labels match the live timeline's wording so a run reads the same in the
/// chat surface and in the history list.
final class AgentRunStatusView {
  const AgentRunStatusView({
    required this.label,
    required this.icon,
    required this.tone,
  });

  final String label;
  final IconData icon;
  final AgentRunStatusTone tone;

  static AgentRunStatusView of(AgentRunStatus status) => switch (status) {
    AgentRunStatus.queued => const AgentRunStatusView(
      label: '排队中',
      icon: Icons.schedule_outlined,
      tone: AgentRunStatusTone.quiet,
    ),
    AgentRunStatus.running => const AgentRunStatusView(
      label: '运行中',
      icon: Icons.play_circle_outline,
      tone: AgentRunStatusTone.active,
    ),
    AgentRunStatus.awaitingApproval => const AgentRunStatusView(
      label: '等待审批',
      icon: Icons.shield_outlined,
      tone: AgentRunStatusTone.attention,
    ),
    AgentRunStatus.completed => const AgentRunStatusView(
      label: '已完成',
      icon: Icons.task_alt,
      tone: AgentRunStatusTone.active,
    ),
    AgentRunStatus.failed => const AgentRunStatusView(
      label: '失败',
      icon: Icons.error_outline,
      tone: AgentRunStatusTone.failure,
    ),
    AgentRunStatus.cancelled => const AgentRunStatusView(
      label: '已取消',
      icon: Icons.cancel_outlined,
      tone: AgentRunStatusTone.quiet,
    ),
  };

  /// The accent colour for this status in the current palette.
  Color accent(JyPalette palette) => switch (tone) {
    AgentRunStatusTone.quiet => palette.text2,
    AgentRunStatusTone.active => palette.signal,
    AgentRunStatusTone.attention => palette.warning,
    AgentRunStatusTone.failure => palette.danger,
  };
}

/// `MM-dd HH:mm` in the device's local zone for a compact history row.
String formatRunListTime(DateTime at) {
  final local = at.toLocal();
  return '${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

/// `yyyy-MM-dd HH:mm` local for the detail metadata.
String formatRunDetailTime(DateTime at) {
  final local = at.toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

String _two(int value) => value.toString().padLeft(2, '0');
