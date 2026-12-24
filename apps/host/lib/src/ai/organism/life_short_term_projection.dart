/// PR-2B：生活域短期投影（纯函数，无 IO）。
///
/// 从 organism 事件账本重放（按 instance_seq 排序的 `life` 域事件）提取生活事实，
/// 再把"有效期窗口内的最新活动"投影成短期 P2 状态（当前心情 / 能量 / 近期关注话题）。
///
/// 规则（共同稿裁决）：
/// * gap 事实什么都不改变——不产生状态，也不遮蔽窗口内更早的活动事实；
/// * 窗口外或缺失一律未知（键省略，绝不编造）；
/// * 重放零模型调用、零外发消息、零工具执行、零计费：本文件不持有任何 IO 依赖。
library;

import 'organism_events.dart';

/// 短期状态有效期：初始标定 30 分钟，后续按产品感受校准。
const Duration lifeShortTermValidity = Duration(minutes: 30);

/// 一条重放出来的生活事实：活动事实（带状态标签）或 gap 标记。
final class LifeShortTermFact {
  const LifeShortTermFact({
    required this.occurredAt,
    this.mood,
    this.energy,
    this.activity,
  });

  final DateTime occurredAt;

  /// 结构化标签（与载荷内一致）；gap 事实全部为 null。
  final String? mood;
  final int? energy;
  final String? activity;

  bool get isActivity => activity != null || mood != null || energy != null;
}

/// 从事件重放生活事实：只收 `life` 域事件，gap 事件成为空事实。
/// 调用方保证按 instance_seq 排序传入（`OrganismEventStore.listEvents` 即如此）。
List<LifeShortTermFact> replayLifeFacts(Iterable<OrganismEvent> events) {
  final facts = <LifeShortTermFact>[];
  for (final event in events) {
    final occurredAt = DateTime.tryParse(event.occurredAt);
    if (occurredAt == null) continue;
    switch (event.kind) {
      case 'life.activity':
        facts.add(
          LifeShortTermFact(
            occurredAt: occurredAt,
            mood: event.payload['mood'] as String?,
            energy: switch (event.payload['energy']) {
              final int value => value,
              final num value => value.toInt(),
              _ => null,
            },
            activity: event.payload['activity'] as String?,
          ),
        );
      case 'life.gap':
        facts.add(LifeShortTermFact(occurredAt: occurredAt));
    }
  }
  return facts;
}

/// 把事实投影成当前短期 P2（键 = 当前心情 / 能量 / 近期关注话题）。
///
/// 只取 [observedAt] 前推 [validity] 窗口内**最新一条活动事实**；窗口外、没有活动
/// 或载荷缺失字段一律省略该键（未知）。gap 事实对结果没有任何影响。
Map<String, String> projectLifeShortTerm({
  required List<LifeShortTermFact> facts,
  required DateTime observedAt,
  Duration validity = lifeShortTermValidity,
}) {
  LifeShortTermFact? latest;
  for (final fact in facts) {
    if (!fact.isActivity) continue;
    if (latest == null || fact.occurredAt.isAfter(latest.occurredAt)) {
      latest = fact;
    }
  }
  if (latest == null) return const <String, String>{};
  final age = observedAt.difference(latest.occurredAt);
  if (age.isNegative || age > validity) return const <String, String>{};
  return <String, String>{
    if (latest.mood != null) '当前心情': latest.mood!,
    if (latest.energy != null) '能量': '${latest.energy}',
    if (latest.activity != null) '近期关注话题': latest.activity!,
  };
}
