/// PR-3A：记忆三载体、掉档、检索相关性与 L1 整理校验的纯函数与值对象。
///
/// 本文件不持有任何 IO 依赖：重放/投影/校验全部是确定性函数，零模型调用、
/// 零消息、零配额。存储与事件登记在 `organism_memory_store.dart`。
library;

import 'life_short_term_projection.dart';
import 'organism_events.dart';

// ---------------------------------------------------------------------------
// 枚举与常量
// ---------------------------------------------------------------------------

/// 长期记忆种类（共同稿 v2 §7.8：事实、经历、承诺、决定、立场）。
enum MemoryKind {
  experience('experience'),
  fact('fact'),
  commitment('commitment'),
  decision('decision'),
  stance('stance'),
  relationship('relationship'),
  preference('preference');

  const MemoryKind(this.wire);
  final String wire;

  static MemoryKind? parse(Object? value) {
    for (final kind in MemoryKind.values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// 长期记忆生命周期。只有 `active` 进入当前事实；其余均不进入当前事实/检索。
enum OrganismMemoryStatus {
  pending('pending'),
  active('active'),
  superseded('superseded'),
  retired('retired'),
  rejected('rejected'),
  deleted('deleted');

  const OrganismMemoryStatus(this.wire);
  final String wire;

  static OrganismMemoryStatus? parse(Object? value) {
    for (final status in OrganismMemoryStatus.values) {
      if (status.wire == value) return status;
    }
    return null;
  }
}

/// 证据等级。`owner_confirmed` / `owner_action` 最高；推断不得升级为事实。
enum MemoryEvidence {
  ownerConfirmed('owner_confirmed', 5),
  ownerAction('owner_action', 4),
  hostReceipt('host_receipt', 3),
  hostDecision('host_decision', 2),
  modelClaim('model_claim', 1);

  const MemoryEvidence(this.wire, this.rank);
  final String wire;
  final int rank;

  static MemoryEvidence? parse(Object? value) {
    for (final evidence in MemoryEvidence.values) {
      if (evidence.wire == value) return evidence;
    }
    return null;
  }
}

/// 可丢失性：volatile（只留最新/短期）、durable（长期）、pinned（不可淘汰）。
enum MemoryLossability {
  volatile('volatile'),
  durable('durable'),
  pinned('pinned');

  const MemoryLossability(this.wire);
  final String wire;

  static MemoryLossability? parse(Object? value) {
    for (final lossability in MemoryLossability.values) {
      if (lossability.wire == value) return lossability;
    }
    return null;
  }
}

/// 可访问档：掉档只降低可访问性，不改事实。
enum OrganismMemoryTier {
  hot('hot'),
  warm('warm'),
  cold('cold');

  const OrganismMemoryTier(this.wire);
  final String wire;
}

enum MemorySourceState {
  valid('valid'),
  withdrawn('withdrawn');

  const MemorySourceState(this.wire);
  final String wire;

  static MemorySourceState? parse(Object? value) {
    for (final state in MemorySourceState.values) {
      if (state.wire == value) return state;
    }
    return null;
  }
}

/// 长期记忆容量上限（active + pending）；已确认项永不被淘汰。
const int memoryMaxLongTerm = 50;

/// 在场/实时载体与最新经历的保留窗（只留最新）。
const Duration memoryPresenceTtl = Duration(minutes: 30);

/// 掉档窗口：≤7 天 hot，≤30 天 warm，>30 天 cold（初始口径，待真实节奏标定）。
const Duration memoryHotWindow = Duration(days: 7);
const Duration memoryWarmWindow = Duration(days: 30);

/// 显式直接使用的可访问性上限（有限提升，不无限叠加）。
const int memoryMaxDirectUseBoost = 5;

/// 检索预算默认值：条数 + UTF-8 字节，整项取舍。
const int memoryRetrievalMaxItems = 5;
const int memoryRetrievalMaxBytes = 1024;

/// 来源墓碑键：删除某个来源后，经历写入/重建不得再从它派生记忆。
String memorySourceTombstoneKey(String domain, String stableId) =>
    'source:$domain:$stableId';

/// 关系状态事件的来源键（用于删除/撤回判定）。
String memorySourceKey(String domain, String stableId) => '$domain:$stableId';

// ---------------------------------------------------------------------------
// 值对象
// ---------------------------------------------------------------------------

/// 一条长期记忆来源引用。
final class MemorySourceRef {
  const MemorySourceRef({
    required this.memoryId,
    required this.ownerId,
    required this.aiProfileId,
    required this.domain,
    required this.stableId,
    required this.revision,
    required this.evidence,
    required this.audience,
    required this.authEpoch,
    required this.occurredAt,
    required this.state,
  });

  final String memoryId;
  final String ownerId;
  final String aiProfileId;
  final String domain;
  final String stableId;
  final int revision;
  final MemoryEvidence evidence;
  final String audience;
  final int authEpoch;
  final DateTime occurredAt;
  final MemorySourceState state;

  String get sourceRef => '$domain:$stableId@$revision';
  String get tombstoneKey => memorySourceTombstoneKey(domain, stableId);

  Map<String, Object?> toJson() => <String, Object?>{
    'memoryId': memoryId,
    'domain': domain,
    'stableId': stableId,
    'revision': revision,
    'evidence': evidence.wire,
    'audience': audience,
    'authEpoch': authEpoch,
    'occurredAt': occurredAt.toUtc().toIso8601String(),
    'state': state.wire,
  };
}

/// 长期记忆实体（正文在存储层解密后传入）。
final class LongTermMemory {
  const LongTermMemory({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.kind,
    required this.status,
    required this.evidence,
    required this.lossability,
    required this.salience,
    required this.content,
    required this.subjectKey,
    required this.sceneKey,
    required this.origin,
    required this.revision,
    required this.authEpoch,
    required this.createdAt,
    required this.updatedAt,
    this.validFrom,
    this.validUntil,
    this.supersedesId,
    this.lastDirectUseAt,
    this.directUseCount = 0,
  });

  final String id;
  final String ownerId;
  final String aiProfileId;
  final MemoryKind kind;
  final OrganismMemoryStatus status;
  final MemoryEvidence evidence;
  final MemoryLossability lossability;
  final int salience;
  final String content;
  final String subjectKey;
  final String sceneKey;
  final String origin;
  final int revision;
  final int authEpoch;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? validFrom;
  final DateTime? validUntil;
  final String? supersedesId;
  final DateTime? lastDirectUseAt;
  final int directUseCount;

  bool isValidAt(DateTime now) {
    if (validFrom != null && now.isBefore(validFrom!)) return false;
    if (validUntil != null && !now.isBefore(validUntil!)) return false;
    return true;
  }

  /// 时间只决定多久后掉档；检索/预览/重试/日记复述不会改变这个时间。
  OrganismMemoryTier tierAt(DateTime now) {
    final anchor = lastDirectUseAt ?? createdAt;
    final age = now.difference(anchor);
    if (age.isNegative || age <= memoryHotWindow) return OrganismMemoryTier.hot;
    if (age <= memoryWarmWindow) return OrganismMemoryTier.warm;
    return OrganismMemoryTier.cold;
  }

  /// 当前可访问性：显著性减去掉档惩罚（只降可访问性，不改事实）。
  int accessibilityAt(DateTime now) {
    final penalty = switch (tierAt(now)) {
      OrganismMemoryTier.hot => 0,
      OrganismMemoryTier.warm => 1,
      OrganismMemoryTier.cold => 2,
    };
    final value = salience - penalty;
    return value < 0 ? 0 : value;
  }

  LongTermMemory copyWith({
    OrganismMemoryStatus? status,
    MemoryEvidence? evidence,
    int? salience,
    String? content,
    DateTime? updatedAt,
    DateTime? validFrom,
    DateTime? validUntil,
    String? supersedesId,
    DateTime? lastDirectUseAt,
    int? directUseCount,
    int? revision,
  }) => LongTermMemory(
    id: id,
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    kind: kind,
    status: status ?? this.status,
    evidence: evidence ?? this.evidence,
    lossability: lossability,
    salience: salience ?? this.salience,
    content: content ?? this.content,
    subjectKey: subjectKey,
    sceneKey: sceneKey,
    origin: origin,
    revision: revision ?? this.revision,
    authEpoch: authEpoch,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    validFrom: validFrom ?? this.validFrom,
    validUntil: validUntil ?? this.validUntil,
    supersedesId: supersedesId ?? this.supersedesId,
    lastDirectUseAt: lastDirectUseAt ?? this.lastDirectUseAt,
    directUseCount: directUseCount ?? this.directUseCount,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.wire,
    'status': status.wire,
    'evidence': evidence.wire,
    'lossability': lossability.wire,
    'salience': salience,
    'subjectKey': subjectKey,
    'sceneKey': sceneKey,
    'origin': origin,
    'revision': revision,
    'authEpoch': authEpoch,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'validFrom': validFrom?.toUtc().toIso8601String(),
    'validUntil': validUntil?.toUtc().toIso8601String(),
    'supersedesId': supersedesId,
    'lastDirectUseAt': lastDirectUseAt?.toUtc().toIso8601String(),
    'directUseCount': directUseCount,
  };
}

/// 投影后的长期记忆视图（含时间重算的档位/可访问性与有效来源）。
final class LongTermMemoryView {
  const LongTermMemoryView({
    required this.memory,
    required this.tier,
    required this.accessibility,
    required this.sources,
  });

  final LongTermMemory memory;
  final OrganismMemoryTier tier;
  final int accessibility;
  final List<MemorySourceRef> sources;

  MemoryKind get kind => memory.kind;
  String get id => memory.id;
  String get content => memory.content;
}

/// 在场/实时载体（只留最新）：生活短期状态 + 最新一条有效期内经历。
final class PresenceCarrier {
  const PresenceCarrier({
    this.shortTerm = const <String, String>{},
    this.latestExperienceId,
    this.latestExperienceText,
    this.latestExperienceAt,
  });

  final Map<String, String> shortTerm;
  final String? latestExperienceId;
  final String? latestExperienceText;
  final DateTime? latestExperienceAt;

  bool get isEmpty => shortTerm.isEmpty && latestExperienceId == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'shortTerm': shortTerm,
    'latestExperienceId': latestExperienceId,
    'latestExperienceText': latestExperienceText,
    'latestExperienceAt': latestExperienceAt?.toUtc().toIso8601String(),
  };
}

/// 关系状态载体（当前怎样，会被覆盖；只认最新，不回退复活旧称呼）。
final class RelationshipCarrier {
  const RelationshipCarrier({
    this.addressTerm,
    this.relationPosition,
    this.updatedAt,
    this.sourceDomain,
    this.sourceStableId,
  });

  static const RelationshipCarrier unknown = RelationshipCarrier();

  final String? addressTerm;
  final String? relationPosition;
  final DateTime? updatedAt;
  final String? sourceDomain;
  final String? sourceStableId;

  bool get isKnown => addressTerm != null || relationPosition != null;

  Map<String, Object?> toJson() => <String, Object?>{
    'addressTerm': addressTerm,
    'relationPosition': relationPosition,
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
    'sourceDomain': sourceDomain,
    'sourceStableId': sourceStableId,
  };
}

/// 三载体快照。
final class MemoryCarriers {
  const MemoryCarriers({
    required this.presence,
    required this.longTerm,
    required this.relationship,
  });

  static const MemoryCarriers empty = MemoryCarriers(
    presence: PresenceCarrier(),
    longTerm: <LongTermMemoryView>[],
    relationship: RelationshipCarrier.unknown,
  );

  final PresenceCarrier presence;
  final List<LongTermMemoryView> longTerm;
  final RelationshipCarrier relationship;

  Map<String, Object?> toJson() => <String, Object?>{
    'presence': presence.toJson(),
    'longTerm': [for (final view in longTerm) view.memory.toJson()],
    'relationship': relationship.toJson(),
  };
}

// ---------------------------------------------------------------------------
// 纯函数投影：三载体
// ---------------------------------------------------------------------------

/// 只保留当前实例、当前授权代次、owner 私聊、未删除/未撤回来源、未过期且
/// 仍有至少一条有效来源的 active 记忆。
List<LongTermMemoryView> projectLongTermMemories({
  required String ownerId,
  required String aiProfileId,
  required List<LongTermMemory> memories,
  required Map<String, List<MemorySourceRef>> sourcesByMemory,
  required DateTime now,
  required int currentAuthEpoch,
  Set<String> tombstonedMemoryIds = const <String>{},
  Set<String> tombstonedSourceKeys = const <String>{},
}) {
  final views = <LongTermMemoryView>[];
  for (final memory in memories) {
    if (memory.ownerId != ownerId || memory.aiProfileId != aiProfileId) {
      continue;
    }
    if (memory.status != OrganismMemoryStatus.active) continue;
    if (memory.authEpoch != currentAuthEpoch) continue;
    if (tombstonedMemoryIds.contains(memory.id)) continue;
    if (!memory.isValidAt(now)) continue;
    final valid = validSourcesFor(
      memory: memory,
      sources: sourcesByMemory[memory.id] ?? const <MemorySourceRef>[],
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      currentAuthEpoch: currentAuthEpoch,
      tombstonedSourceKeys: tombstonedSourceKeys,
    );
    if (valid.isEmpty) continue;
    views.add(
      LongTermMemoryView(
        memory: memory,
        tier: memory.tierAt(now),
        accessibility: memory.accessibilityAt(now),
        sources: valid,
      ),
    );
  }
  views.sort((a, b) {
    final byAccess = b.accessibility.compareTo(a.accessibility);
    if (byAccess != 0) return byAccess;
    final byUpdated = b.memory.updatedAt.compareTo(a.memory.updatedAt);
    if (byUpdated != 0) return byUpdated;
    return a.id.compareTo(b.id);
  });
  return List<LongTermMemoryView>.unmodifiable(views);
}

/// 一条记忆的有效来源：同实例、owner_private、当前授权代次、state=valid、
/// 来源未墓碑、记忆未墓碑。
List<MemorySourceRef> validSourcesFor({
  required LongTermMemory memory,
  required List<MemorySourceRef> sources,
  required String ownerId,
  required String aiProfileId,
  required int currentAuthEpoch,
  Set<String> tombstonedSourceKeys = const <String>{},
}) {
  final valid = <MemorySourceRef>[];
  for (final source in sources) {
    if (source.memoryId != memory.id) continue;
    if (source.ownerId != ownerId || source.aiProfileId != aiProfileId) {
      continue;
    }
    if (source.state != MemorySourceState.valid) continue;
    if (source.audience != 'owner_private') continue;
    if (source.authEpoch != currentAuthEpoch) continue;
    if (tombstonedSourceKeys.contains(source.tombstoneKey)) continue;
    valid.add(source);
  }
  return valid;
}

/// 三载体纯函数投影。
///
/// * presence：只留最新——生活短期状态（30 分钟窗）+ 最新一条有效期内经历；
/// * longTerm：见 [projectLongTermMemories]；
/// * relationship：`memory` 域最新一条 `memory.relationship_updated`；只认最新，
///   最新事件来源被撤回/删除或授权失效 → 未知，不回退复活旧称呼。
MemoryCarriers projectMemoryCarriers({
  required String ownerId,
  required String aiProfileId,
  required List<LongTermMemory> memories,
  required Map<String, List<MemorySourceRef>> sourcesByMemory,
  required List<OrganismEvent> events,
  required DateTime now,
  required int currentAuthEpoch,
  Set<String> tombstonedMemoryIds = const <String>{},
  Set<String> tombstonedSourceKeys = const <String>{},
}) {
  final longTerm = projectLongTermMemories(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    memories: memories,
    sourcesByMemory: sourcesByMemory,
    now: now,
    currentAuthEpoch: currentAuthEpoch,
    tombstonedMemoryIds: tombstonedMemoryIds,
    tombstonedSourceKeys: tombstonedSourceKeys,
  );

  // 在场/实时：生活短期状态（只取当前授权代次的事件）。
  final lifeEvents = <OrganismEvent>[
    for (final event in events)
      if (event.ownerId == ownerId &&
          event.aiProfileId == aiProfileId &&
          event.sourceDomain == 'life' &&
          event.audience == 'owner_private' &&
          event.authEpoch == currentAuthEpoch)
        event,
  ];
  final shortTerm = lifeEvents.isEmpty
      ? const <String, String>{}
      : projectLifeShortTerm(
          facts: replayLifeFacts(lifeEvents),
          observedAt: now,
        );

  // 最新一条有效期内经历（只留最新，不保留历史）。
  LongTermMemoryView? latestExperience;
  for (final view in longTerm) {
    if (view.kind != MemoryKind.experience) continue;
    final age = now.difference(view.memory.createdAt);
    if (age.isNegative || age > memoryPresenceTtl) continue;
    if (latestExperience == null ||
        view.memory.createdAt.isAfter(latestExperience.memory.createdAt)) {
      latestExperience = view;
    }
  }
  final presence = PresenceCarrier(
    shortTerm: shortTerm,
    latestExperienceId: latestExperience?.id,
    latestExperienceText: latestExperience?.content,
    latestExperienceAt: latestExperience?.memory.createdAt,
  );

  // 关系状态：只认最新一条；最新无效即未知。
  OrganismEvent? latestRelationship;
  for (final event in events) {
    if (event.ownerId != ownerId || event.aiProfileId != aiProfileId) continue;
    if (event.sourceDomain != 'memory') continue;
    if (event.kind != 'memory.relationship_updated') continue;
    if (latestRelationship == null ||
        event.instanceSeq > latestRelationship.instanceSeq ||
        (event.instanceSeq == latestRelationship.instanceSeq &&
            event.id > latestRelationship.id)) {
      latestRelationship = event;
    }
  }
  var relationship = RelationshipCarrier.unknown;
  if (latestRelationship != null &&
      latestRelationship.audience == 'owner_private' &&
      latestRelationship.authEpoch == currentAuthEpoch) {
    final p = latestRelationship.payload;
    final domain = p['sourceDomain'];
    final stableId = p['sourceStableId'];
    final sourceAllowed =
        domain is String &&
        stableId is String &&
        domain.isNotEmpty &&
        stableId.isNotEmpty &&
        !tombstonedSourceKeys.contains(
          memorySourceTombstoneKey(domain, stableId),
        );
    if (sourceAllowed) {
      relationship = RelationshipCarrier(
        addressTerm: p['addressTerm'] as String?,
        relationPosition: p['relationPosition'] as String?,
        updatedAt: DateTime.tryParse(latestRelationship.occurredAt)?.toUtc(),
        sourceDomain: domain,
        sourceStableId: stableId,
      );
    }
  }

  return MemoryCarriers(
    presence: presence,
    longTerm: longTerm,
    relationship: relationship,
  );
}

// ---------------------------------------------------------------------------
// 检索相关性
// ---------------------------------------------------------------------------

const Set<String> _stopTokens = <String>{
  '今天',
  '明天',
  '什么',
  '怎么',
  '可以',
  '一个',
  '我们',
  '你的',
  '我的',
  '这个',
  '那个',
  '现在',
  '已经',
  '还是',
  '就是',
  '然后',
  '因为',
  '所以',
};

final RegExp _cjkRun = RegExp(r'[\u4e00-\u9fff]+');
final RegExp _asciiWord = RegExp(r'[a-z0-9_]{2,}');

/// 相关性词元：中文按连续片段取二元组（单字片段取单字），英文/数字按词；
/// 过滤高频停用词。仅用于确定性词面相关闸门，不做语义模型调用。
List<String> memoryRelevanceTokens(String text) {
  final lower = text.toLowerCase();
  final tokens = <String>{};
  for (final match in _asciiWord.allMatches(lower)) {
    tokens.add(match.group(0)!);
  }
  for (final run in _cjkRun.allMatches(lower)) {
    final chars = run.group(0)!.runes.map(String.fromCharCode).toList();
    if (chars.length == 1) {
      tokens.add(chars.first);
      continue;
    }
    for (var i = 0; i + 1 < chars.length; i++) {
      tokens.add('${chars[i]}${chars[i + 1]}');
    }
  }
  tokens.removeWhere(_stopTokens.contains);
  return tokens.toList()..sort();
}

/// 查询与内容的相关词元重叠数（绝对相关性闸门用）。
int memoryRelevanceOverlap(String query, String content) {
  final q = memoryRelevanceTokens(query).toSet();
  if (q.isEmpty) return 0;
  final c = memoryRelevanceTokens(content).toSet();
  return q.intersection(c).length;
}

// ---------------------------------------------------------------------------
// L1 整理：草稿与逐项校验
// ---------------------------------------------------------------------------

/// L1 整理的一条声明（模型输出或确定性替身输出；必须带来源引用）。
final class ConsolidationClaim {
  const ConsolidationClaim({
    required this.text,
    required this.sourceMemoryIds,
    this.subjectKeys = const <String>[],
    this.evidence = MemoryEvidence.hostDecision,
  });

  final String text;
  final List<String> sourceMemoryIds;
  final List<String> subjectKeys;
  final MemoryEvidence evidence;

  factory ConsolidationClaim.fromJson(Map<String, Object?> json) =>
      ConsolidationClaim(
        text: json['text'] as String? ?? '',
        sourceMemoryIds: _stringList(json['sourceMemoryIds']),
        subjectKeys: _stringList(json['subjectKeys']),
        evidence:
            MemoryEvidence.parse(json['evidence']) ??
            MemoryEvidence.hostDecision,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'sourceMemoryIds': sourceMemoryIds,
    'subjectKeys': subjectKeys,
    'evidence': evidence.wire,
  };
}

/// L1 整理草稿：摘要 + 逐条声明。可空（没有可保留内容时由服务返回 empty）。
final class ConsolidationDraft {
  const ConsolidationDraft({required this.summary, required this.claims});

  final String summary;
  final List<ConsolidationClaim> claims;

  factory ConsolidationDraft.fromJson(Map<String, Object?> json) =>
      ConsolidationDraft(
        summary: json['summary'] as String? ?? '',
        claims: <ConsolidationClaim>[
          for (final item in (json['claims'] as List? ?? const <Object?>[]))
            if (item is Map)
              ConsolidationClaim.fromJson(item.cast<String, Object?>()),
        ],
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'summary': summary,
    'claims': [for (final claim in claims) claim.toJson()],
  };
}

/// 校验结果：`ok=false` 时整版拒绝并保留上一版。
final class ConsolidationValidation {
  const ConsolidationValidation(this.reasons);

  final List<String> reasons;

  bool get ok => reasons.isEmpty;
}

const List<String> _negationMarkers = <String>[
  '不',
  '没',
  '未',
  '别',
  '无',
  '非',
  '否',
  '莫',
  '勿',
  '免',
  '拒绝',
  '取消',
  '停止',
];

const List<String> _conditionMarkers = <String>[
  '如果',
  '要是',
  '假如',
  '待定',
  '待确认',
  '还没',
  '尚未',
  '未定',
  '看情况',
  '再说',
];

final RegExp _conditionPattern = RegExp(r'等[^。！？]{0,8}再');
final RegExp _reasoningPattern = RegExp(
  r'我推断|我认为|可能因为|大概是因为|我猜|推理|内心|我想了想|我觉得',
);
final RegExp _dateToken = RegExp(
  r'今天|明天|后天|昨天|大后天|今晚|明晚|周[一二三四五六日天]|星期[一二三四五六日天]'
  r'|上午|下午|中午|晚上|早上|凌晨|\d{1,2}[:：]\d{2}|\d{1,2}月\d{1,2}[日号]'
  r'|\d{1,2}点(?:半|\d{1,2}分)?',
);

bool _hasAny(String text, List<String> markers) => markers.any(text.contains);

Set<String> _dateTokens(String text) => <String>{
  for (final match in _dateToken.allMatches(text)) match.group(0)!,
};

bool _hasCondition(String text) =>
    _hasAny(text, _conditionMarkers) || _conditionPattern.hasMatch(text);

/// 逐项校验 L1 草稿（人物、否定词、日期、未决条件、来源、证据等级、内部推理、
/// 来源支持）。任何一项失败 → 整版拒绝。
ConsolidationValidation validateConsolidationDraft({
  required ConsolidationDraft draft,
  required Map<String, LongTermMemory> sourcesById,
  required Map<String, List<MemorySourceRef>> sourceRefsByMemory,
  required String ownerId,
  required String aiProfileId,
  required int currentAuthEpoch,
  required DateTime now,
  Set<String> tombstonedMemoryIds = const <String>{},
  Set<String> tombstonedSourceKeys = const <String>{},
}) {
  final reasons = <String>[];
  final summary = draft.summary.trim();
  if (draft.claims.isEmpty) {
    return const ConsolidationValidation(<String>[]);
  }
  if (summary.isEmpty) reasons.add('summary_missing');
  if (summary.length > 512) reasons.add('summary_too_long');
  if (_reasoningPattern.hasMatch(summary)) reasons.add('internal_reasoning');

  for (final claim in draft.claims) {
    final text = claim.text.trim();
    if (text.isEmpty) {
      reasons.add('claim_empty');
      continue;
    }
    if (text.length > 200) {
      reasons.add('claim_too_long');
      continue;
    }
    if (claim.sourceMemoryIds.isEmpty) {
      reasons.add('source_missing');
      continue;
    }
    final sourceMemories = <LongTermMemory>[];
    var sourceValid = true;
    for (final id in claim.sourceMemoryIds) {
      final memory = sourcesById[id];
      if (memory == null ||
          memory.ownerId != ownerId ||
          memory.aiProfileId != aiProfileId ||
          memory.status != OrganismMemoryStatus.active ||
          memory.authEpoch != currentAuthEpoch ||
          tombstonedMemoryIds.contains(id) ||
          !memory.isValidAt(now)) {
        sourceValid = false;
        reasons.add('source_missing_or_invalid');
        continue;
      }
      final validSources = validSourcesFor(
        memory: memory,
        sources: sourceRefsByMemory[id] ?? const <MemorySourceRef>[],
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        currentAuthEpoch: currentAuthEpoch,
        tombstonedSourceKeys: tombstonedSourceKeys,
      );
      if (validSources.isEmpty) {
        sourceValid = false;
        reasons.add('source_missing_or_invalid');
        continue;
      }
      sourceMemories.add(memory);
    }
    if (!sourceValid || sourceMemories.isEmpty) continue;

    final srcText = sourceMemories.map((m) => m.content).join('\n');
    final maxRank = sourceMemories
        .map((m) => m.evidence.rank)
        .reduce((a, b) => a > b ? a : b);
    if (claim.evidence.rank > maxRank) {
      reasons.add('inference_upgrade');
    }

    // 人物：声明的 subjectKeys 必须非空且全部来自来源记忆的主体；不混人。
    final allowedSubjects = sourceMemories.map((m) => m.subjectKey).toSet();
    if (claim.subjectKeys.isEmpty ||
        claim.subjectKeys.any((key) => !allowedSubjects.contains(key))) {
      reasons.add('person_mismatch');
    }

    // 否定词：来源有否定而声明无 → 丢失；声明新增否定 → 篡改。
    final srcNeg = _hasAny(srcText, _negationMarkers);
    final claimNeg = _hasAny(text, _negationMarkers);
    if (srcNeg && !claimNeg) reasons.add('negation_lost');
    if (!srcNeg && claimNeg) reasons.add('negation_added');

    // 日期：声明里的日期必须出现在来源；来源有日期则声明必须保留至少一个。
    final srcDates = _dateTokens(srcText);
    final claimDates = _dateTokens(text);
    if (srcDates.isNotEmpty && claimDates.isEmpty) reasons.add('date_lost');
    if (claimDates.any((token) => !srcDates.contains(token))) {
      reasons.add('date_added');
    }

    // 未决条件：来源有条件而声明无 → 丢失；声明新增条件 → 篡改。
    final srcCondition = _hasCondition(srcText);
    final claimCondition = _hasCondition(text);
    if (srcCondition && !claimCondition) reasons.add('condition_lost');
    if (!srcCondition && claimCondition) reasons.add('condition_added');

    if (_reasoningPattern.hasMatch(text)) reasons.add('internal_reasoning');

    // 来源支持：声明必须与来源文本有至少一个实词重叠（不得凭空新增结论）。
    if (memoryRelevanceOverlap(text, srcText) < 1) {
      reasons.add('unsupported_claim');
    }
  }
  return ConsolidationValidation(List<String>.unmodifiable(reasons));
}

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

List<String> _stringList(Object? value) => value is List
    ? <String>[
        for (final item in value)
          if (item is String && item.isNotEmpty) item,
      ]
    : const <String>[];

/// 稳定内容摘要（检索日志只存摘要，不存原 query）。
String memoryContentDigest(String value) {
  var hash = 2166136261;
  for (final byte in value.codeUnits) {
    hash ^= byte & 0xff;
    hash = (hash * 16777619) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
