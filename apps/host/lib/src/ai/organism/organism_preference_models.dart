/// PR-3C：可被反例推翻的日程安排偏好实验（宿主侧确定性选择器）。
///
/// 偏好只作为 3A 长期记忆（`kind='preference'`、`sceneKey='scene:schedule'`）存在，
/// **不写 P0/P1 人格卡**（正式 P1 偏好增量归 PR-4）。本文件只做纯函数：值解析、
/// 有效偏好筛选（有效期/来源/掉档）、冲突判定与选择结果。无 IO、无模型调用。
library;

import 'organism_memory_models.dart';

/// 场景键（安排日程场景；跨场景不注入）。
const String preferenceScheduleScene = 'scene:schedule';

/// 偏好值。
enum SchedulePreference {
  twoOptions('two_options'),
  single('single_recommendation');

  const SchedulePreference(this.wire);
  final String wire;

  static SchedulePreference? parse(Object? value) {
    for (final item in SchedulePreference.values) {
      if (item.wire == value) return item;
    }
    return null;
  }
}

/// 一条参与决策的有效偏好（已从 3A 长期记忆视图过滤）。
final class EffectivePreference {
  const EffectivePreference({
    required this.id,
    required this.preference,
    required this.accessibility,
    required this.tier,
    required this.updatedAt,
    required this.sourceRefs,
  });

  final String id;
  final SchedulePreference preference;
  final int accessibility;
  final OrganismMemoryTier tier;
  final DateTime updatedAt;
  final List<String> sourceRefs;

  /// 掉档只降低可访问性；cold 或 accessibility=0 不参与决策（事实未变）。
  bool get participates => tier != OrganismMemoryTier.cold && accessibility > 0;
}

/// 选择结果类型。
enum ScheduleOutcome {
  twoOptions('two_options'),
  single('single_recommendation'),
  pendingReview('pending_review');

  const ScheduleOutcome(this.wire);
  final String wire;

  static ScheduleOutcome? parse(Object? value) {
    for (final item in ScheduleOutcome.values) {
      if (item.wire == value) return item;
    }
    return null;
  }
}

/// 一次日程安排选择的结果（options 只来自给定候选，绝不补造时间）。
final class ScheduleDecision {
  const ScheduleDecision({
    required this.outcome,
    required this.reasonCode,
    this.options = const <String>[],
    this.preferenceId,
    this.evidenceRefs = const <String>[],
  });

  final ScheduleOutcome outcome;
  final String reasonCode;
  final List<String> options;
  final String? preferenceId;
  final List<String> evidenceRefs;

  int get optionCount => options.length;
}

final RegExp _twoOptionMarkers = RegExp(
  r'两个可选|两个时间|两个选项|给两个|列两个|两个方案|以后还是两个|以后给两个',
);
final RegExp _singleMarkers = RegExp(r'一个推荐|直接给一个|直接选一个|替我选一个|只给一个|给一个就行');
final RegExp _longTermMarkers = RegExp(r'以后|今后|往后|从今以后|从现在起|每次|长期|总是|一律|都按');
final RegExp _temporaryMarkers = RegExp(r'今天赶时间|这次赶时间|现在赶时间|今天没空|这次没空|时间紧');

/// 从自由文本解析偏好值；无法判定时返回 null。
SchedulePreference? parseSchedulePreference(String text) {
  final source = text.trim();
  if (source.isEmpty) return null;
  final two = _twoOptionMarkers.hasMatch(source);
  final single = _singleMarkers.hasMatch(source);
  if (two && !single) return SchedulePreference.twoOptions;
  if (single && !two) return SchedulePreference.single;
  return null;
}

/// 是否为“明确的长期要求”（可以修正对应偏好，须保留版本与引用）。
bool isLongTermPreferenceRequirement(String text) {
  final source = text.trim();
  if (!_longTermMarkers.hasMatch(source)) return false;
  return parseSchedulePreference(source) != null;
}

/// 是否为“仅本次”的临时要求（只影响本次选择，不改长期偏好）。
bool isTemporarySingleRequest(String text) {
  final source = text.trim();
  if (isLongTermPreferenceRequirement(source)) return false;
  if (_singleMarkers.hasMatch(source)) return true;
  return _temporaryMarkers.hasMatch(source);
}

/// 把 3A 长期记忆视图转为参与决策的有效偏好（只取安排日程场景的 preference）。
List<EffectivePreference> effectiveSchedulePreferences(
  Iterable<LongTermMemoryView> views,
) {
  final result = <EffectivePreference>[];
  for (final view in views) {
    final memory = view.memory;
    if (memory.kind != MemoryKind.preference) continue;
    if (memory.sceneKey != preferenceScheduleScene) continue;
    final value = SchedulePreference.parse(memory.content);
    if (value == null) continue;
    result.add(
      EffectivePreference(
        id: memory.id,
        preference: value,
        accessibility: view.accessibility,
        tier: view.tier,
        updatedAt: memory.updatedAt,
        sourceRefs: <String>[for (final s in view.sources) s.sourceRef],
      ),
    );
  }
  result.sort((a, b) {
    final byAccess = b.accessibility.compareTo(a.accessibility);
    if (byAccess != 0) return byAccess;
    final byUpdated = b.updatedAt.compareTo(a.updatedAt);
    if (byUpdated != 0) return byUpdated;
    return a.id.compareTo(b.id);
  });
  return List<EffectivePreference>.unmodifiable(result);
}

/// 确定性选择器。
///
/// * 无有效授权 / 边界拒绝或暂缓 / 可靠候选不足 → `pending_review` 且 options 为空
///   （不得补造时间）；
/// * 只改无关闲聊不影响选择（闲聊不会写成偏好，自然不生效）；
/// * 临时要求只影响本次；长期要求由服务显式改写偏好后才在这里生效；
/// * 掉档（cold/零可访问性）不参与 → 回退基线两个选项；
/// * 新旧证据冲突且无法判定 → `pending_review`。
ScheduleDecision decideSchedule({
  required List<String> candidateLabels,
  required List<EffectivePreference> preferences,
  required bool authorizationActive,
  bool boundaryAllowed = true,
  String boundaryReasonCode = 'no_boundary',
  bool temporarySingle = false,
}) {
  if (!authorizationActive) {
    return const ScheduleDecision(
      outcome: ScheduleOutcome.pendingReview,
      reasonCode: 'no_active_grant',
    );
  }
  if (!boundaryAllowed) {
    return ScheduleDecision(
      outcome: ScheduleOutcome.pendingReview,
      reasonCode: 'boundary_$boundaryReasonCode',
    );
  }
  final participating = preferences.where((p) => p.participates).toList();
  final distinct = <SchedulePreference>{
    for (final p in participating) p.preference,
  };

  if (temporarySingle) {
    if (candidateLabels.isEmpty) {
      return const ScheduleDecision(
        outcome: ScheduleOutcome.pendingReview,
        reasonCode: 'no_reliable_candidate',
      );
    }
    return ScheduleDecision(
      outcome: ScheduleOutcome.single,
      reasonCode: 'temporary_request',
      options: <String>[candidateLabels.first],
      preferenceId: participating.isEmpty ? null : participating.first.id,
      evidenceRefs: const <String>[],
    );
  }

  if (distinct.length > 1) {
    return const ScheduleDecision(
      outcome: ScheduleOutcome.pendingReview,
      reasonCode: 'conflicting_preferences',
    );
  }

  if (distinct.length == 1) {
    final winner = participating.first;
    final need = winner.preference == SchedulePreference.twoOptions ? 2 : 1;
    if (candidateLabels.length < need) {
      return const ScheduleDecision(
        outcome: ScheduleOutcome.pendingReview,
        reasonCode: 'no_reliable_candidate',
      );
    }
    return ScheduleDecision(
      outcome: winner.preference == SchedulePreference.twoOptions
          ? ScheduleOutcome.twoOptions
          : ScheduleOutcome.single,
      reasonCode: winner.preference == SchedulePreference.twoOptions
          ? 'preference_two_options'
          : 'preference_single',
      options: candidateLabels.sublist(0, need),
      preferenceId: winner.id,
      evidenceRefs: winner.sourceRefs,
    );
  }

  // 无生效偏好（或全部掉档）：基线给两个可选时间；候选不足不硬凑、不补造。
  if (candidateLabels.length < 2) {
    return const ScheduleDecision(
      outcome: ScheduleOutcome.pendingReview,
      reasonCode: 'no_reliable_candidate',
    );
  }
  return ScheduleDecision(
    outcome: ScheduleOutcome.twoOptions,
    reasonCode: preferences.isEmpty
        ? 'baseline_two_options'
        : 'preference_dropped',
    options: candidateLabels.sublist(0, 2),
    evidenceRefs: const <String>[],
  );
}
