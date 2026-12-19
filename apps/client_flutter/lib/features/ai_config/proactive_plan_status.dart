import 'package:material_ui/material_ui.dart';

import '../../net/proactive_plan_projection.dart';
import '../../net/time_zone_fields.dart';
import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';

/// 一行计划状态文案：稳定 id（拼 key 用）、文案、是否算失败。
typedef ProactivePlanLine = ({String id, String text, bool problem});

String _two(int value) => value.toString().padLeft(2, '0');

/// `UTC+08:00` 形式的偏移。
String proactiveSignedOffset(int minutes) {
  final absolute = minutes.abs();
  return '${minutes < 0 ? '-' : '+'}${_two(absolute ~/ 60)}:${_two(absolute % 60)}';
}

String _utc(DateTime value) => value.toIso8601String();

String _pendingStateText(ProactivePendingState state) => switch (state) {
  ProactivePendingState.disabled => '计划已停用',
  ProactivePendingState.blocked => '已阻断（条件不满足）',
  ProactivePendingState.scheduled => '已排程',
  ProactivePendingState.deferred => '静默顺延中',
  ProactivePendingState.claimed => '已领取，正在生成',
  ProactivePendingState.due => '已到期，等待投递检查',
};

String _skipReasonText(ProactiveSkipReason reason) => switch (reason) {
  ProactiveSkipReason.quiet => '落在静默窗内',
  ProactiveSkipReason.expired => '15 分钟补发窗已过，不追发',
  ProactiveSkipReason.quota => '配额或冷却未满足',
  ProactiveSkipReason.budget => 'B3 预算不可用',
  ProactiveSkipReason.grantRevoked => '私聊授权已撤回',
  ProactiveSkipReason.planDisabled => '计划已停用',
  ProactiveSkipReason.level => '社交等级不足',
  ProactiveSkipReason.globalStop => '账户级停止',
  ProactiveSkipReason.zoneUnknown => '时区未知',
  ProactiveSkipReason.zoneChanged => '切换时区后原计划被废止，不重发',
  ProactiveSkipReason.modelUnavailable => '模型不可用',
  ProactiveSkipReason.failed => '执行失败',
  ProactiveSkipReason.cancelled => '已取消',
  ProactiveSkipReason.superseded => '同一逻辑槽已被另一通道发送',
};

/// 宿主给的待处理原因码 → 可读中文；未知码原样展示，不猜测。
String _pendingReasonText(String raw) => switch (raw) {
  'quiet' => '落在静默窗内，顺延至静默结束',
  'quota_ai_cooldown' =>
    'AI 级 24 小时冷却未到：现有 AI 级 24 小时冷却在夏令时切换日只隔 23 小时'
    '（相邻两日的同一本地时刻），第二条会被冷却挡住，属预期行为，不是故障',
  'quota' => '配额已用尽',
  'cooldown' => '冷却未到',
  'global_stop' => '账户级停止已开启',
  'grant_revoked' => '私聊授权已撤回',
  'level' => '社交等级不足 L3/L4',
  'budget' => 'B3 预算不可用',
  'zone_unknown' => '时区未知，无法判定计划',
  'zone_changed' => '切换时区后原计划被废止，不重发',
  _ => raw,
};

/// 宿主是否返回了任何 T3 计划投影字段（用于区分旧宿主与新宿主）。
bool proactivePlanProjected(ProactivePlanProjection plan) =>
    plan.asOf != null ||
    plan.timeZoneId != null ||
    plan.timeZoneSource != null ||
    plan.zoneDataVersion != null ||
    plan.nextNominalLocal != null ||
    plan.nextDueLocal != null ||
    plan.nextDueUtc != null ||
    plan.pendingState != null ||
    plan.lastAttemptAt != null ||
    plan.lastSkipReason != null ||
    plan.lastSkipDetail != null;

/// 把宿主计划投影翻译成设置页的展示行。
///
/// 客户端不换算时区、不推断 DST、不伪造下次计划：宿主没给的字段一律不显示
/// 推断值，旧宿主整体缺失时只显示一条显式降级说明。
List<ProactivePlanLine> buildProactivePlanLines({
  required ProactivePlanProjection plan,
  required bool enabled,
  required bool globalBlocked,
  required int? legacyOffsetMinutes,
}) {
  final lines = <ProactivePlanLine>[];
  final zone = plan.timeZoneId;
  final offset = plan.effectiveOffsetMinutes ?? legacyOffsetMinutes;

  // 当前生效时区与偏移。
  if (plan.timeZoneSource == TimeZoneSource.unknown ||
      (zone == null && offset == null)) {
    lines.add((
      id: 'zone-effective',
      text: '当前生效时区：未知（未设置 IANA 时区，也没有显式偏移；宿主无法判定计划）',
      problem: true,
    ));
  } else if (zone != null) {
    final data = plan.zoneDataVersion == null ? '' : '，tzdb ${plan.zoneDataVersion}';
    final now = offset == null ? '' : ' · 当前偏移 UTC${proactiveSignedOffset(offset)}';
    lines.add((
      id: 'zone-effective',
      text: '当前生效时区：$zone（IANA$data）$now',
      problem: false,
    ));
  } else {
    lines.add((
      id: 'zone-effective',
      text:
          '当前生效时区：仅固定偏移 UTC${proactiveSignedOffset(offset!)}'
          '（未设置 IANA；不会随夏令时变化）',
      problem: false,
    ));
  }

  if (!proactivePlanProjected(plan)) {
    lines.add((
      id: 'projection-missing',
      text: '下次计划与跳过原因：宿主未提供（宿主版本较旧或未接入）；不显示推断值。',
      problem: false,
    ));
    return lines;
  }

  // 人工停止。
  if (globalBlocked) {
    lines.add((
      id: 'stopped',
      text: '人工停止：账户级停止已开启；解除后也不会自动恢复授权。',
      problem: false,
    ));
  } else if (!enabled) {
    lines.add((
      id: 'stopped',
      text: '人工停止：此 AI 的主动联系授权已关闭（时间与频率设置保留）。',
      problem: false,
    ));
  }

  // 下次计划：本地名义时刻 + 对应 UTC + 是否被静默顺延 + 补发截止。
  final zoneLabel = zone ?? (offset == null ? '' : 'UTC${proactiveSignedOffset(offset)}');
  if (plan.nextNominalLocal != null) {
    lines.add((
      id: 'next-nominal',
      text:
          '下次计划（本地名义时刻）：${plan.nextNominalLocal}'
          '${zoneLabel.isEmpty ? '' : '（$zoneLabel）'}',
      problem: false,
    ));
    if (plan.nextNominalAtUtc != null) {
      lines.add((
        id: 'next-nominal-utc',
        text: '名义时刻对应 UTC：${_utc(plan.nextNominalAtUtc!)}',
        problem: false,
      ));
    }
  }
  if (plan.nextDueLocal != null || plan.nextDueUtc != null) {
    final due = plan.nextDueLocal == null ? '' : plan.nextDueLocal!;
    final dueUtc = plan.nextDueUtc == null ? '' : '（UTC ${_utc(plan.nextDueUtc!)}）';
    final deferred = plan.nextDeferredByQuiet == true
        ? '静默顺延：名义时刻落在静默窗内，到期顺延至 '
        : '到期时刻：';
    lines.add((
      id: 'next-due',
      text: '$deferred$due$dueUtc'
          '${plan.nextDeferredByQuiet == false ? ' · 未被静默顺延' : ''}',
      problem: false,
    ));
  }
  if (plan.nextCatchUpUntilUtc != null) {
    lines.add((
      id: 'catch-up',
      text:
          '补发：到期后 ${plan.catchUpMinutes ?? 15} 分钟内可补发，'
          '截止 ${_utc(plan.nextCatchUpUntilUtc!)}（UTC）；超过补发窗不追发。',
      problem: false,
    ));
  }

  // 待处理状态与原因。
  if (plan.pendingState != null) {
    final reason = plan.pendingReason == null
        ? ''
        : '（原因：${_pendingReasonText(plan.pendingReason!)}）';
    lines.add((
      id: 'pending',
      text: '待处理状态：${_pendingStateText(plan.pendingState!)}$reason',
      problem: plan.pendingState == ProactivePendingState.blocked,
    ));
  }

  // 上次尝试与上次跳过。
  if (plan.lastAttemptAt != null) {
    lines.add((
      id: 'last-attempt',
      text: '上次尝试：${_utc(plan.lastAttemptAt!)}（UTC）',
      problem: false,
    ));
  }
  if (plan.lastSkipReason != null || plan.lastSkipDetail != null) {
    final reason = plan.lastSkipReason == null
        ? '宿主未给原因码'
        : _skipReasonText(plan.lastSkipReason!);
    final detail = plan.lastSkipDetail == null
        ? ''
        : '（宿主明细：${plan.lastSkipDetail}）';
    final at = plan.lastSkipAt == null ? '' : ' · ${_utc(plan.lastSkipAt!)}（UTC）';
    lines.add((
      id: 'last-skip',
      text: '上次跳过：$reason$detail$at',
      problem: false,
    ));
  }
  if (plan.asOf != null) {
    lines.add((
      id: 'as-of',
      text: '判定时刻：${_utc(plan.asOf!)}（UTC）',
      problem: false,
    ));
  }
  return lines;
}

/// 设置卡片里的「计划投影」区块：时区、下次计划、待处理状态与跳过原因。
class ProactivePlanStatus extends StatelessWidget {
  const ProactivePlanStatus({
    super.key,
    required this.keyPrefix,
    required this.plan,
    required this.enabled,
    required this.globalBlocked,
    required this.legacyOffsetMinutes,
  });

  final String keyPrefix;
  final ProactivePlanProjection plan;
  final bool enabled;
  final bool globalBlocked;
  final int? legacyOffsetMinutes;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final line in buildProactivePlanLines(
        plan: plan,
        enabled: enabled,
        globalBlocked: globalBlocked,
        legacyOffsetMinutes: legacyOffsetMinutes,
      ))
        Padding(
          padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
          child: AiConfigNoticeLine(
            line.text,
            textKey: Key('$keyPrefix-${line.id}'),
            problem: line.problem,
          ),
        ),
    ],
  );
}
