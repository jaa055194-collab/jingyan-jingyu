/// 约定追问投影（纯函数，无 IO / 无时钟读取 / 无外部动作）。
///
/// 输入"当前合法的约定事实（或由事件重放折叠出的事实）+ 已追问根集合 + 被屏蔽
/// 根集合 + 观察时刻"，输出可追问候选。规则来自共同稿 v2 §11 GPT 裁决 2：
///
/// * 只有 `confirmed` 约定才可能成为候选；`candidate` / `cancelled` /
///   `completed` 一律退出。
/// * **锚点 = 事情具备结果的时间**：有 `ends_at` 时必须 `ends_at` 已过（<= 观察
///   时刻）才进入候选；只有 `starts_at` 时 `starts_at` 已过即可进入候选（措辞
///   允许事情尚未完成）。未来事项绝不进候选。
/// * 每个 `rootCommitmentId` 最多成功追问一次：`askedRootIds` 命中即退出，
///   **改期不重新发放次数**（已追问集合按根记录，与排期代次无关）。
/// * 撤销 / 删除水位命中的根由 `blockedRootIds` 传入，立即退出候选。
/// * 候选绑定"当前有效排期代次"：`ref = commitment:<root>:g<代次>`；改期后旧
///   代次的候选/在途正文即失效（由调用方按当前代次复验）。
library;

import 'organism_events.dart';

/// 事件来源域与种类（约定状态变更由 companion 域写入事件账本）。
abstract final class OrganismCommitmentEvents {
  /// 约定状态变更事件：`stable_source_id` = 约定根 id，`source_revision` =
  /// 约定 `revision`，`kind` = `commitment.<transition>`。
  static const String companionDomain = 'companion';

  /// 追问成功事件：每条根最多一条（`source_revision` 恒为 1）。
  static const String followupDomain = 'organism_commitment_followup';
  static const String followupAskedKind = 'commitment.followup_asked';
  static const int followupAskedSourceRevision = 1;

  static const Set<String> transitions = <String>{
    'candidate',
    'confirmed',
    'rescheduled',
    'cancelled',
    'completed',
  };

  static String kindFor(String transition) => 'commitment.$transition';

  /// 事件里 `kind` 前缀 → 状态机迁移名；未知返回 null。
  static String? transitionOf(String kind) {
    if (!kind.startsWith('commitment.')) return null;
    final transition = kind.substring('commitment.'.length);
    return transitions.contains(transition) ? transition : null;
  }
}

/// 追问引用前缀：`commitment:<rootCommitmentId>:g<scheduleGeneration>`。
const String commitmentFollowupRefPrefix = 'commitment:';

/// 由根 id 与当前有效排期代次生成追问引用。
String commitmentFollowupRef({
  required String rootCommitmentId,
  required int scheduleGeneration,
}) => '$commitmentFollowupRefPrefix$rootCommitmentId:g$scheduleGeneration';

/// 解析追问引用；不是约定追问引用（例如旧 `life_followups` 的 `lf_...`）返回
/// null。
({String rootCommitmentId, int scheduleGeneration})? parseCommitmentFollowupRef(
  String? ref,
) {
  if (ref == null || !ref.startsWith(commitmentFollowupRefPrefix)) return null;
  final rest = ref.substring(commitmentFollowupRefPrefix.length);
  final parts = rest.split(':');
  if (parts.length != 2) return null;
  final root = parts[0];
  final generation = parts[1];
  if (!_rootPattern.hasMatch(root)) return null;
  if (!generation.startsWith('g')) return null;
  final parsed = int.tryParse(generation.substring(1));
  if (parsed == null || parsed < 1) return null;
  return (rootCommitmentId: root, scheduleGeneration: parsed);
}

bool isCommitmentFollowupRef(String? ref) =>
    parseCommitmentFollowupRef(ref) != null;

final RegExp _rootPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

/// 一条约定在当前有效排期上的事实快照。
///
/// [title] 由调用方从加密列解密后传入；事件重放得到的事实用空标题（事件账本
/// 不存正文）。投影本身不理解密、不读库。
final class CommitmentFollowupFact {
  const CommitmentFollowupFact({
    required this.rootCommitmentId,
    required this.status,
    required this.scheduleGeneration,
    required this.scheduleId,
    required this.revision,
    required this.startsAt,
    required this.updatedAt,
    this.endsAt,
    this.title = '',
    this.sourceMessageIds = const <String>[],
  });

  final String rootCommitmentId;
  final String status;
  final int scheduleGeneration;
  final String scheduleId;
  final int revision;
  final DateTime startsAt;
  final DateTime? endsAt;

  /// 约定标题（事件重放的事实为空串）。
  final String title;
  final List<String> sourceMessageIds;

  /// 约定行最后更新时间（删除水位比对用）。
  final DateTime updatedAt;

  /// 追问锚点：有结束时间用结束时间，否则用开始时间。
  DateTime get anchorAt => endsAt ?? startsAt;
}

/// 一条可追问候选。
final class CommitmentFollowupCandidate {
  const CommitmentFollowupCandidate({
    required this.rootCommitmentId,
    required this.scheduleId,
    required this.scheduleGeneration,
    required this.title,
    required this.startsAt,
    required this.anchorAt,
    required this.ref,
    this.endsAt,
  });

  final String rootCommitmentId;
  final String scheduleId;
  final int scheduleGeneration;
  final String title;
  final DateTime startsAt;
  final DateTime? endsAt;
  final DateTime anchorAt;

  /// 提交/占位时原样回传的引用：`commitment:<root>:g<代次>`。
  final String ref;

  Map<String, Object?> toJson() => <String, Object?>{
    'rootCommitmentId': rootCommitmentId,
    'scheduleId': scheduleId,
    'scheduleGeneration': scheduleGeneration,
    'title': title,
    'startsAt': startsAt.toIso8601String(),
    'endsAt': endsAt?.toIso8601String(),
    'anchorAt': anchorAt.toIso8601String(),
    'ref': ref,
  };
}

/// 纯函数投影：从事实/已问集合/屏蔽集合/观察时刻算出候选。
List<CommitmentFollowupCandidate> projectCommitmentFollowups({
  required List<CommitmentFollowupFact> facts,
  required Set<String> askedRootIds,
  required DateTime observedAt,
  Set<String> blockedRootIds = const <String>{},
}) {
  final now = observedAt.toUtc();
  final seenRoots = <String>{};
  final out = <CommitmentFollowupCandidate>[];
  for (final fact in facts) {
    if (fact.status != 'confirmed') continue;
    if (fact.scheduleGeneration < 1) continue;
    if (seenRoots.contains(fact.rootCommitmentId)) continue;
    if (askedRootIds.contains(fact.rootCommitmentId)) continue;
    if (blockedRootIds.contains(fact.rootCommitmentId)) continue;
    // 锚点未过（未来事项 / 未到结果时间）绝不进候选。
    if (fact.anchorAt.toUtc().isAfter(now)) continue;
    seenRoots.add(fact.rootCommitmentId);
    out.add(
      CommitmentFollowupCandidate(
        rootCommitmentId: fact.rootCommitmentId,
        scheduleId: fact.scheduleId,
        scheduleGeneration: fact.scheduleGeneration,
        title: fact.title,
        startsAt: fact.startsAt.toUtc(),
        endsAt: fact.endsAt?.toUtc(),
        anchorAt: fact.anchorAt.toUtc(),
        ref: commitmentFollowupRef(
          rootCommitmentId: fact.rootCommitmentId,
          scheduleGeneration: fact.scheduleGeneration,
        ),
      ),
    );
  }
  out.sort((a, b) {
    final byAnchor = a.anchorAt.compareTo(b.anchorAt);
    if (byAnchor != 0) return byAnchor;
    return a.rootCommitmentId.compareTo(b.rootCommitmentId);
  });
  return out;
}

/// 由事件重放折叠出约定事实：每个 `stable_source_id` 取 `source_revision`
/// 最大的那条事件（迟到旧版本永远不会覆盖新状态）。
///
/// 只读已记录的事件；不调用模型、不发消息、不写库、不消耗配额。
List<CommitmentFollowupFact> replayCommitmentFacts(
  Iterable<OrganismEvent> events,
) {
  final latest = <String, OrganismEvent>{};
  for (final event in events) {
    if (event.sourceDomain != OrganismCommitmentEvents.companionDomain) {
      continue;
    }
    if (OrganismCommitmentEvents.transitionOf(event.kind) == null) continue;
    final current = latest[event.stableSourceId];
    if (current == null || event.sourceRevision > current.sourceRevision) {
      latest[event.stableSourceId] = event;
    }
  }
  final facts = <CommitmentFollowupFact>[];
  for (final event in latest.values) {
    final payload = event.payload;
    final status = payload['status'];
    final startsRaw = payload['startsAt'];
    final generation = payload['scheduleGeneration'];
    final revision = payload['revision'];
    final scheduleId = payload['scheduleId'];
    if (status is! String || startsRaw is! String) continue;
    final startsAt = DateTime.tryParse(startsRaw);
    if (startsAt == null) continue;
    final endsRaw = payload['endsAt'];
    final endsAt = endsRaw is String ? DateTime.tryParse(endsRaw) : null;
    final occurred = DateTime.tryParse(event.occurredAt) ?? DateTime.utc(1970);
    facts.add(
      CommitmentFollowupFact(
        rootCommitmentId: event.stableSourceId,
        status: status,
        scheduleGeneration: generation is int ? generation : 1,
        scheduleId: scheduleId is String
            ? scheduleId
            : '${event.stableSourceId}-g${generation is int ? generation : 1}',
        revision: revision is int ? revision : event.sourceRevision,
        startsAt: startsAt.toUtc(),
        endsAt: endsAt?.toUtc(),
        updatedAt: occurred.toUtc(),
        sourceMessageIds: _idsOf(payload['sourceMessageIds']),
      ),
    );
  }
  facts.sort((a, b) => a.rootCommitmentId.compareTo(b.rootCommitmentId));
  return facts;
}

List<String> _idsOf(Object? raw) {
  if (raw is! List) return const <String>[];
  return [
    for (final item in raw)
      if (item is String) item,
  ];
}

/// 供调用方组装事件 payload 的纯函数（不含正文）。
Map<String, Object?> commitmentEventPayload({
  required String status,
  required int revision,
  required int scheduleGeneration,
  required String scheduleId,
  required String startsAt,
  required int utcOffsetMinutes,
  String? endsAt,
  List<String> sourceMessageIds = const <String>[],
}) => <String, Object?>{
  'status': status,
  'revision': revision,
  'scheduleGeneration': scheduleGeneration,
  'scheduleId': scheduleId,
  'startsAt': startsAt,
  'endsAt': endsAt,
  'utcOffsetMinutes': utcOffsetMinutes,
  'sourceMessageIds': sourceMessageIds,
};
