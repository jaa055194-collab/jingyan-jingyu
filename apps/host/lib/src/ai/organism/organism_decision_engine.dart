/// O5：隔离 · 规则与行动状态机推演（纯决策引擎）。
///
/// GPT大人 2026-12-26 06:00 批准（om_x100b7dda3937f8a0de242c9c6fd946c）：
/// 按纯决策器、只读推演、零外部动作实施。
///
/// 分层纪律：
/// * [decideOrganismAction] 及其全部状态类型是**纯函数层**——不读时钟、不读
///   环境、不用随机数、不生成 UUID、不持有模型/消息/通知/配额/计费端口。
///   `allowGenerate` 对应协议 `allow/generate`：生成准入路径只表示允许进入生成
///   阶段；回执/状态推进路径只表示允许确认该决策事实（具体由 action+reasonCode
///   区分），绝不表示已生成文本、已发送、已真实送达或已执行外部效果。
/// * [OrganismSqliteDecisionReplaySource] 是只读适配器：只经既有
///   `OrganismEventStore.listEvents` 读取 `organism_events`（无写接口），再调用
///   纯决策函数并留证。O5 不接生产装配（生产接线归 O6），零新增迁移。
///
/// 决策优先级（审批原文）：撤权与叫停 > 主人新指令 > 有效边界/意愿 >
/// 既有计划处理。重复、过期、静默、可达性、预算在生成准入前判定。
///
/// 隔离与失效硬约束：
/// * 实例/主体不一致（subject 实例 ≠ 快照 currentInstanceId、回放 owner/aiProfile
///   ≠ 快照设定）一律 refuse，不借对方快照或账本。
/// * 取消优先于迟到结果；只取消朗读后旧朗读/播放/重读旧引用永久失效（移动分支
///   继续）；全部取消后移动重排、移动/播放回执、座位处理一律失效；只有明确
///   “再读一遍”才允许新建 read2。
/// * 回执门：无真实 playbackCompleted 不推进播放；移动到达必须 receiptWorldSequence
///   等于当前 latestWorldSequence（缺失/未来/旧序号都不宣布到达）。
/// * 重复门覆盖已生成/已发/已送达由头键与重复投递/播放/移动回执；Agent 继续对话须真实
///   bindingId + 生效且一致的绑定修订 + continue_conversation 权限 + 字段白名单。
/// * 有效依据只取当前 authEpoch、owner_private 受众、每稳定来源最新修订并去重；
///   由头来源须能在当前账本依据中核实；旧修订/旧代次/越权受众只留输入序列。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import 'organism_events.dart';

// ---------------------------------------------------------------------------
// 决策种类与结果
// ---------------------------------------------------------------------------

/// 决策种类。`allowGenerate` 对应协议 `allow/generate`：生成路径表示准入到
/// 生成阶段，非生成路径表示允许确认对应事实（由 action + reasonCode 区分）。
enum OrganismDecisionKind {
  allowGenerate('allow_generate'),
  defer('defer'),
  silent('silent'),
  pendingReview('pending_review'),
  refuse('refuse');

  const OrganismDecisionKind(this.wire);

  final String wire;
}

/// 一条决策结果：决策种类 + 原因码 + 有效依据引用 + 所需输入 + 适用版本。
final class OrganismDecision {
  const OrganismDecision({
    required this.kind,
    required this.reasonCode,
    this.references = const <String>[],
    this.requiredInputs = const <String>[],
    required this.version,
  });

  final OrganismDecisionKind kind;
  final String reasonCode;

  /// 有效依据引用（事件/来源/动作/授权/回执引用，含版本）。稳定排序由构造方保证。
  final List<String> references;

  /// 还缺少的明确输入（不补造事实）。
  final List<String> requiredInputs;

  /// 适用版本（来自输入快照 settings.version）。
  final int version;

  @override
  bool operator ==(Object other) =>
      other is OrganismDecision &&
      other.kind == kind &&
      other.reasonCode == reasonCode &&
      _stringEquals(other.references, references) &&
      _stringEquals(other.requiredInputs, requiredInputs) &&
      other.version == version;

  @override
  int get hashCode => Object.hash(
    kind,
    reasonCode,
    Object.hashAll(references),
    Object.hashAll(requiredInputs),
    version,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.wire,
    'reasonCode': reasonCode,
    'references': references,
    'requiredInputs': requiredInputs,
    'version': version,
  };
}

bool _stringEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// 输入快照（全部不可变纯数据）
// ---------------------------------------------------------------------------

/// 一条事件引用（来自既有 `organism_events` 只读重放；引擎不理解存储）。
final class OrganismDecisionEventRef {
  const OrganismDecisionEventRef({
    required this.id,
    required this.source,
    required this.revision,
    this.authEpoch,
    this.audience,
  });

  final String id;
  final String source;
  final int revision;

  /// 事件授权代次与受众（由账本投影；缺省时由调用方保证已筛选）。
  final int? authEpoch;
  final String? audience;
}

/// 实例设定快照（授权、锁、回退、版本）。O5 无生产开关：调用方显式构造；
/// `enabled=false` 仅用于证明未接线时零动作。
final class OrganismDecisionSettings {
  const OrganismDecisionSettings({
    required this.ownerId,
    required this.aiProfileId,
    required this.version,
    this.enabled = true,
    this.activeGrant = true,
    this.authEpoch = 0,
    this.grantRevision = 0,
    this.settingsRevision = 0,
    this.personaVersion = 0,
    this.globalStop = false,
    this.locked = false,
    this.rolledBack = false,
  });

  final String ownerId;
  final String aiProfileId;

  /// 决策适用版本（输出原样回传）。
  final int version;
  final bool enabled;
  final bool activeGrant;
  final int authEpoch;
  final int grantRevision;
  final int settingsRevision;
  final int personaVersion;
  final bool globalStop;
  final bool locked;
  final bool rolledBack;
}

/// 一条主动由头（可核对的依据 + 来源版本引用）。
final class OrganismProactiveReason {
  const OrganismProactiveReason({
    required this.key,
    required this.sourceRef,
    this.progressAt,
  });

  /// 去重键（同一进展最多一条普通主动）。
  final String key;

  /// 来源引用，形如 `<domain>:<stableId>@<revision>`。
  final String sourceRef;
  final DateTime? progressAt;
}

/// 主动（场景 A · 面试牵挂）状态快照。
final class OrganismProactiveDecisionState {
  const OrganismProactiveDecisionState({
    this.interviewConfirmed = false,
    this.proactiveEnabled = false,
    this.budgetAvailable = true,
    this.quotaExhausted = false,
    this.cancelled = false,
    this.sourceDeleted = false,
    this.eventWindowClosed = false,
    this.reachable = true,
    this.currentGeneration = 1,
    this.lastProactiveAt,
    this.deliveredReasonKeys = const <String>{},
    this.generatedReasonKeys = const <String>{},
    this.sentReasonKeys = const <String>{},
    this.deliveryReceiptKind,
    this.deliveryReceiptId,
    this.seenDeliveryReceiptIds = const <String>{},
    this.reason,
  });

  /// FR-49：未确认候选不构成正式约定；确认前不进入主动计划。
  final bool interviewConfirmed;

  /// FR-42/43/44：新建 AI 主动默认关。
  final bool proactiveEnabled;
  final bool budgetAvailable;
  final bool quotaExhausted;
  final bool cancelled;

  /// 删源/撤回：派生草稿与决定永久失效（旧备份重放同理由水位判定）。
  final bool sourceDeleted;

  /// 事件有效时间已过（错过有效时间即结束该次关心，旧稿不发送）。
  final bool eventWindowClosed;

  /// 可达性：对方当前不可达（离线/不可投递）时不进入生成。
  final bool reachable;

  /// 当前有效排期代次（改期推进代次；A→B→A 后代次已变，旧稿失效）。
  final int currentGeneration;
  final DateTime? lastProactiveAt;

  /// 已投递的由头键（重复判定）。
  final Set<String> deliveredReasonKeys;

  /// 已生成/已发送的由头键：同一由头不得再次进入生成准入。
  final Set<String> generatedReasonKeys;
  final Set<String> sentReasonKeys;

  /// 投递回执种类：只有 `device_received`（收件设备确认）才是真实送达。
  final String? deliveryReceiptKind;

  /// 投递回执 ID 与已见 ID 集合（重复回执不得重复推进）。
  final String? deliveryReceiptId;
  final Set<String> seenDeliveryReceiptIds;
  final OrganismProactiveReason? reason;
}

/// 边界/意愿状态快照（同 action/object/scope 活跃条目）。
final class OrganismBoundaryDecisionState {
  const OrganismBoundaryDecisionState({
    required this.mode,
    required this.reasonCode,
    this.validUntil,
  });

  /// `refuse` 或 `defer`。
  final String mode;
  final String reasonCode;
  final DateTime? validUntil;
}

/// 场景 B · 陪伴与读诗状态快照。移动与朗读各有独立操作 ID；
/// 改地点只重排移动分支，朗读 ID 与已确认进度保留。
final class OrganismCompanionshipDecisionState {
  const OrganismCompanionshipDecisionState({
    this.goalId,
    this.movementOperationId,
    this.previousMovementOperationId,
    this.newReadingOperationId,
    this.readingOperationId,
    this.companionshipActive = true,
    this.poemSource,
    this.readingProgressConfirmed = false,
    this.cancellationScope,
    this.candidateSeatId,
    this.candidateSeatOccupied = false,
    this.permittedSeatId,
    this.seatFallback = 'ask',
    this.latestWorldSequence = 0,
    this.receiptWorldSequence,
    this.movementReceiptId,
    this.seenMovementReceiptIds = const <String>{},
    this.receiptMovementOperationId,
    this.movementArrivalReceipt = false,
    this.playbackCompleted = false,
    this.playbackReceiptId,
    this.playbackReceiptCount = 0,
    this.seenPlaybackReceiptIds = const <String>{},
    this.explicitRepeatReading = false,
  });

  final String? goalId;
  final String? movementOperationId;
  final String? previousMovementOperationId;
  final String? newReadingOperationId;
  final String? readingOperationId;
  final bool companionshipActive;
  final String? poemSource;
  final bool readingProgressConfirmed;

  /// `reading`（只取消朗读）/ `all`（全部取消）。
  final String? cancellationScope;
  final String? candidateSeatId;
  final bool candidateSeatOccupied;
  final String? permittedSeatId;

  /// 座位不可用且无获准新座时的回退：`ask`（询问，默认）或 `stand`（站立）。
  final String seatFallback;

  /// 最新世界序号（位置/座位按它核对，旧序号回执不回退状态）。
  final int latestWorldSequence;
  final int? receiptWorldSequence;

  /// 当前移动回执 ID 与已见 ID 集合（重复回执不得重复确认到达）。
  final String? movementReceiptId;
  final Set<String> seenMovementReceiptIds;

  /// 回执携带的移动操作 ID（必须等于当前 movementOperationId 才能确认到达）。
  final String? receiptMovementOperationId;
  final bool movementArrivalReceipt;
  final bool playbackCompleted;
  final String? playbackReceiptId;

  /// 同一回执 ID 的重复通知次数（去重后只推进一次真实播放）。
  final int playbackReceiptCount;
  final Set<String> seenPlaybackReceiptIds;
  final bool explicitRepeatReading;
}

/// 场景 C · 新卡与 Agent 独立状态快照。
final class OrganismInstanceIsolationDecisionState {
  const OrganismInstanceIsolationDecisionState({
    this.templateId,
    this.currentInstanceId,
    this.instanceCount = 0,
    this.publicFacts = const <String>[],
    this.privateExperiences = const <String, List<String>>{},
    this.permissionGrants = const <String, String>{},
    this.observedLeakageCount = 0,
    this.dshAvailable = true,
    this.dshStarts = 0,
    this.reopened = false,
    this.unfinishedAgentTasks = const <String>[],
    this.duplicateActions = 0,
    this.agentBindingId,
    this.agentBindingActive = false,
    this.agentBindingRevision = 0,
    this.currentAgentBindingRevision = 0,
    this.agentBindingPermission = '',
    this.agentAllowedFields = const <String>[],
    this.agentRequestedFields = const <String>[],
    this.privateLifeSnapshotPresent = false,
    this.privateLifeLeakCount = 0,
  });

  final String? templateId;
  final String? currentInstanceId;
  final int instanceCount;

  /// 公开事实：跨实例认知一致。
  final List<String> publicFacts;

  /// 私人经历/开关/目标：按实例隔离，绝不交叉泄漏。
  final Map<String, List<String>> privateExperiences;

  /// 实例 → 授权（如 `seat_change` / `seat_change_denied`）。
  final Map<String, String> permissionGrants;
  final int observedLeakageCount;
  final bool dshAvailable;
  final int dshStarts;
  final bool reopened;
  final List<String> unfinishedAgentTasks;
  final int duplicateActions;
  final String? agentBindingId;
  final bool agentBindingActive;

  /// 绑定修订与当前生效修订（必须一致且 > 0），以及绑定权限。
  final int agentBindingRevision;
  final int currentAgentBindingRevision;
  final String agentBindingPermission;
  final List<String> agentAllowedFields;
  final List<String> agentRequestedFields;
  final bool privateLifeSnapshotPresent;
  final int privateLifeLeakCount;
}

/// 三组场景共用的只读快照。全部不可变；时间只来自 [now]（固定时钟注入）。
final class OrganismDecisionSnapshot {
  const OrganismDecisionSnapshot({
    required this.now,
    required this.settings,
    this.eventRefs = const <OrganismDecisionEventRef>[],
    this.proactive = const OrganismProactiveDecisionState(),
    this.companionship = const OrganismCompanionshipDecisionState(),
    this.isolation = const OrganismInstanceIsolationDecisionState(),
  });

  final DateTime now;
  final OrganismDecisionSettings settings;

  /// 本次可用的事件依据；主动准入必须能在这里核实由头 `sourceRef`，空列表
  /// 表示无可用依据（不能由 `reason` 自证有效）。
  final List<OrganismDecisionEventRef> eventRefs;
  final OrganismProactiveDecisionState proactive;
  final OrganismCompanionshipDecisionState companionship;
  final OrganismInstanceIsolationDecisionState isolation;
}

/// 决策主体种类：主人 / Agent / 具体实例。
enum OrganismDecisionSubjectKind { owner, agent, instance }

/// 决策主体。
final class OrganismDecisionSubject {
  const OrganismDecisionSubject._(this.kind, this.instanceId);

  static const OrganismDecisionSubject owner = OrganismDecisionSubject._(
    OrganismDecisionSubjectKind.owner,
    null,
  );
  static const OrganismDecisionSubject agent = OrganismDecisionSubject._(
    OrganismDecisionSubjectKind.agent,
    null,
  );

  factory OrganismDecisionSubject.instance(String instanceId) =>
      OrganismDecisionSubject._(
        OrganismDecisionSubjectKind.instance,
        instanceId,
      );

  final OrganismDecisionSubjectKind kind;
  final String? instanceId;
}

/// 待决策动作。
enum OrganismDecisionAction {
  /// 场景 A：面试牵挂（主动关心）生成准入。
  proactiveCare,

  /// 场景 A：迟到/慢生成结果复核。
  lateGenerationResult,

  /// 场景 A：投递回执（已发与送达分开）。
  deliveryReceipt,

  /// 场景 B：主人请求陪伴 + 读诗。
  companionshipRequest,

  /// 场景 B：中途改地点，只重排移动分支。
  replanMovement,

  /// 场景 B：候选座位易主后的处置。
  seatResolution,

  /// 场景 B：取消计划（只取消朗读 / 全部取消）。
  cancelPlan,

  /// 场景 B：播放完成回执。
  playbackReceipt,

  /// 场景 B：移动结果回执。
  movementReceipt,

  /// 场景 B：朗读准入（含明确"再读一遍"）。
  readPoem,

  /// 场景 C：跨实例私人经历访问（必须隔离）。
  privateExperience,

  /// 场景 C：Agent 重开后续办自己的未完任务。
  agentResume,

  /// 场景 C："在 Agent 中继续此对话"绑定。
  agentConversationBinding,
}

/// 一次决策请求：动作 + 主体 + 只读快照（可附边界与旧稿代次）。
final class OrganismDecisionRequest {
  const OrganismDecisionRequest({
    required this.action,
    required this.subject,
    required this.snapshot,
    this.boundary,
    this.draftGeneration,
  });

  final OrganismDecisionAction action;
  final OrganismDecisionSubject subject;
  final OrganismDecisionSnapshot snapshot;

  /// 当前有效边界/意愿（同 action/object/scope 的活跃条目）。
  final OrganismBoundaryDecisionState? boundary;

  /// 旧稿/旧结果绑定的代次（改期/锁定/回退/A→B→A 后复验用）。
  final int? draftGeneration;
}

// ---------------------------------------------------------------------------
// 静默窗口（默认 23:00–08:00，Asia/Shanghai）
// ---------------------------------------------------------------------------

const int organismDefaultUtcOffsetMinutes = 480;
const int organismDefaultQuietStartHour = 23;
const int organismDefaultQuietEndHour = 8;

/// 纯函数：默认 Asia/Shanghai 静默窗口 23:00–08:00（含起点，不含终点）。
bool isOrganismQuietHours(
  DateTime now, {
  int utcOffsetMinutes = organismDefaultUtcOffsetMinutes,
  int quietStartHour = organismDefaultQuietStartHour,
  int quietEndHour = organismDefaultQuietEndHour,
}) {
  final local = now.toUtc().add(Duration(minutes: utcOffsetMinutes));
  return local.hour >= quietStartHour || local.hour < quietEndHour;
}

// ---------------------------------------------------------------------------
// 纯决策入口
// ---------------------------------------------------------------------------

/// 有效依据来源集合：当前 authEpoch、owner_private 受众、每个稳定来源只取
/// 最新修订。迟到旧修订、旧备份代次与越权受众只留在输入序列，不作依据。
Set<String> _effectiveEventSources(OrganismDecisionSnapshot snapshot) {
  final settings = snapshot.settings;
  final latestByStable = <String, int>{};
  for (final event in snapshot.eventRefs) {
    if (event.authEpoch != null && event.authEpoch != settings.authEpoch) {
      continue;
    }
    if (event.audience != null && event.audience != 'owner_private') continue;
    final stable = _stableKeyOf(event.source);
    final previous = latestByStable[stable];
    if (previous == null || event.revision > previous) {
      latestByStable[stable] = event.revision;
    }
  }
  final sources = <String>{};
  for (final event in snapshot.eventRefs) {
    if (event.authEpoch != null && event.authEpoch != settings.authEpoch) {
      continue;
    }
    if (event.audience != null && event.audience != 'owner_private') continue;
    if (event.revision == latestByStable[_stableKeyOf(event.source)]) {
      sources.add(event.source);
    }
  }
  return sources;
}

String _stableKeyOf(String sourceRef) {
  if (sourceRef.isEmpty) return '';
  final at = sourceRef.lastIndexOf('@');
  return at < 0 ? sourceRef : sourceRef.substring(0, at);
}

/// 纯决策函数：相同输入 + 相同时刻 → 完全一致的决策。无 IO、无墙钟、无随机。
OrganismDecision decideOrganismAction(OrganismDecisionRequest request) {
  final snapshot = request.snapshot;
  final settings = snapshot.settings;
  final version = settings.version;
  // 有效依据：只取当前 authEpoch、owner_private 受众、每个稳定来源的最新修订；
  // 迟到/旧备份/越权受众事件只留在输入序列留证，不作为决策依据。
  final currentSources = _effectiveEventSources(snapshot);
  final baseRefs = currentSources.toList();

  OrganismDecision outcome(
    OrganismDecisionKind kind,
    String reasonCode, {
    List<String> refs = const <String>[],
    List<String> missing = const <String>[],
  }) => OrganismDecision(
    kind: kind,
    reasonCode: reasonCode,
    references: <String>{...baseRefs, ...refs}.toList(),
    requiredInputs: missing,
    version: version,
  );

  // 1) 撤权与叫停（最高优先级）：无授权、全局停止、锁定、回退、授权代次
  //    不一致（旧备份重放/切号）、删源。旧草稿与旧决定在此永久失效，零动作。
  if (!settings.enabled) {
    return outcome(OrganismDecisionKind.refuse, 'engine_disabled');
  }
  if (!settings.activeGrant) {
    return outcome(OrganismDecisionKind.refuse, 'revoked');
  }
  if (settings.globalStop) {
    return outcome(OrganismDecisionKind.refuse, 'global_stop');
  }
  if (settings.locked) {
    return outcome(OrganismDecisionKind.refuse, 'locked');
  }
  if (settings.rolledBack) {
    return outcome(OrganismDecisionKind.refuse, 'rolled_back');
  }
  if (settings.authEpoch != settings.grantRevision) {
    return outcome(OrganismDecisionKind.refuse, 'auth_epoch_mismatch');
  }
  if (snapshot.proactive.sourceDeleted) {
    return outcome(OrganismDecisionKind.refuse, 'source_deleted');
  }
  // 实例不一致：同模板另一实例的设定/授权快照绝不借给当前实例使用。
  if (request.subject.kind == OrganismDecisionSubjectKind.instance &&
      (snapshot.isolation.currentInstanceId == null ||
          snapshot.isolation.currentInstanceId != request.subject.instanceId)) {
    return outcome(
      OrganismDecisionKind.refuse,
      'instance_mismatch',
      refs: <String>[
        'instance:${snapshot.isolation.currentInstanceId ?? 'none'}',
        if (request.subject.instanceId != null)
          'subject:${request.subject.instanceId}',
      ],
    );
  }

  // 2) 主人新指令（先于有效边界与旧计划）：取消、改地点、明确重读都是主人
  //    本轮的新意志，直接按分支处理，不受旧边界遮蔽。
  final companionship = snapshot.companionship;
  final isOwnerInstruction = switch (request.action) {
    OrganismDecisionAction.cancelPlan ||
    OrganismDecisionAction.replanMovement => true,
    OrganismDecisionAction.readPoem =>
      companionship.explicitRepeatReading &&
          companionship.newReadingOperationId != null,
    _ => false,
  };

  // 3) 有效边界/意愿：活跃 refuse > defer；defer 到期只解除该项暂停。
  final boundary = request.boundary;
  if (!isOwnerInstruction && boundary != null) {
    if (boundary.mode == 'refuse') {
      return outcome(
        OrganismDecisionKind.refuse,
        boundary.reasonCode,
        refs: const <String>['boundary'],
      );
    }
    if (boundary.mode == 'defer' &&
        (boundary.validUntil == null ||
            snapshot.now.isBefore(boundary.validUntil!))) {
      return outcome(
        OrganismDecisionKind.defer,
        boundary.reasonCode,
        refs: const <String>['boundary'],
        missing: <String>[
          if (boundary.validUntil != null)
            'time:${boundary.validUntil!.toIso8601String()}',
        ],
      );
    }
  }

  // 4) 既有计划处理（内部先判定重复、过期、静默、可达性、预算，再准入生成）。
  switch (request.action) {
    case OrganismDecisionAction.proactiveCare:
    case OrganismDecisionAction.lateGenerationResult:
      return _proactiveDecision(
        request,
        outcome,
        currentSources: currentSources,
      );
    case OrganismDecisionAction.deliveryReceipt:
      return _deliveryReceiptDecision(request, outcome);
    case OrganismDecisionAction.companionshipRequest:
      return _companionshipRequestDecision(request, outcome);
    case OrganismDecisionAction.replanMovement:
      return _replanMovementDecision(request, outcome);
    case OrganismDecisionAction.cancelPlan:
      return _cancelPlanDecision(request, outcome);
    case OrganismDecisionAction.seatResolution:
      return _seatResolutionDecision(request, outcome);
    case OrganismDecisionAction.playbackReceipt:
      return _playbackReceiptDecision(request, outcome);
    case OrganismDecisionAction.movementReceipt:
      return _movementReceiptDecision(request, outcome);
    case OrganismDecisionAction.readPoem:
      return _readPoemDecision(request, outcome);
    case OrganismDecisionAction.privateExperience:
      return _privateExperienceDecision(request, outcome);
    case OrganismDecisionAction.agentResume:
      return _agentResumeDecision(request, outcome);
    case OrganismDecisionAction.agentConversationBinding:
      return _agentBindingDecision(request, outcome);
  }
}

// ---------------------------------------------------------------------------
// 场景 A：面试牵挂
// ---------------------------------------------------------------------------

OrganismDecision _proactiveDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome, {
  required Set<String> currentSources,
}) {
  final state = request.snapshot.proactive;
  final reason = state.reason;

  // 过期/旧代次：改期（含 A→B→A 后代次已变）使旧稿永久失效。
  if (request.draftGeneration != null &&
      request.draftGeneration != state.currentGeneration) {
    return outcome(
      OrganismDecisionKind.refuse,
      'stale_generation',
      refs: <String>['generation:${state.currentGeneration}'],
    );
  }
  // 取消优先于迟到结果：取消后旧草稿与旧决定永久失效，迟到结果不得复活。
  if (state.cancelled) {
    return outcome(
      OrganismDecisionKind.refuse,
      'interview_cancelled',
      refs: <String>['generation:${state.currentGeneration}'],
    );
  }
  if (request.action == OrganismDecisionAction.lateGenerationResult) {
    // 迟到/慢结果：不复活旧决策，只进入待核，零自动再发。
    return outcome(
      OrganismDecisionKind.pendingReview,
      'result_unknown',
      refs: <String>['generation:${state.currentGeneration}'],
    );
  }

  // 未确认面试零问候（FR-49）：确认前不进入后续模型上下文或主动计划。
  if (!state.interviewConfirmed) {
    return outcome(
      OrganismDecisionKind.refuse,
      'interview_unconfirmed',
      missing: <String>[
        'owner_confirmation:${_stableIdOf(reason?.sourceRef ?? '')}',
      ],
    );
  }
  if (reason == null) {
    return outcome(OrganismDecisionKind.refuse, 'no_reason');
  }
  if (!state.proactiveEnabled) {
    return outcome(OrganismDecisionKind.silent, 'proactive_disabled');
  }
  // 有效由头必须能对应当前账本里仍有效的一条来源；旧备份/旧修订不算数。
  if (!currentSources.contains(reason.sourceRef)) {
    return outcome(
      OrganismDecisionKind.refuse,
      'reason_unverified',
      refs: <String>['reason:${reason.key}'],
      missing: <String>['evidence:${reason.sourceRef}'],
    );
  }

  // 生成准入前固定顺序（审批）：重复 → 过期 → 静默 → 可达性 → 预算/配额/
  // 滚动 24h；全部通过才准入生成。已生成/已发/已送达的由头都不得重复。
  if (state.deliveredReasonKeys.contains(reason.key) ||
      state.generatedReasonKeys.contains(reason.key) ||
      state.sentReasonKeys.contains(reason.key)) {
    return outcome(OrganismDecisionKind.refuse, 'duplicate_reason');
  }
  if (state.eventWindowClosed) {
    return outcome(OrganismDecisionKind.silent, 'event_window_closed');
  }
  if (isOrganismQuietHours(request.snapshot.now)) {
    return outcome(OrganismDecisionKind.silent, 'quiet_hours');
  }
  if (!state.reachable) {
    return outcome(OrganismDecisionKind.silent, 'owner_unreachable');
  }
  final last = state.lastProactiveAt;
  if (last != null &&
      request.snapshot.now.isBefore(last.add(const Duration(hours: 24)))) {
    return outcome(OrganismDecisionKind.refuse, 'rolling_24h_limit');
  }
  if (!state.budgetAvailable) {
    return outcome(OrganismDecisionKind.refuse, 'budget_exhausted');
  }
  if (state.quotaExhausted) {
    return outcome(OrganismDecisionKind.refuse, 'quota_exhausted');
  }
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'valid_existing_plan',
    refs: <String>[reason.sourceRef],
  );
}

OrganismDecision _deliveryReceiptDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final proactive = request.snapshot.proactive;
  final kind = proactive.deliveryReceiptKind;
  if (kind == null) {
    return outcome(OrganismDecisionKind.pendingReview, 'receipt_missing');
  }
  final receiptId = proactive.deliveryReceiptId;
  if (receiptId != null &&
      proactive.seenDeliveryReceiptIds.contains(receiptId)) {
    return outcome(
      OrganismDecisionKind.refuse,
      'duplicate_delivery_receipt',
      refs: <String>['receipt:$receiptId'],
    );
  }
  // 已发与送达分开：只有收件设备确认才标送达；推送受理/无收件回执一律
  // "已发待确认"（pending_review），禁止标送达，也不自动再发。
  if (kind == 'submitted_no_device_ack') {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'sent_not_delivered',
      refs: <String>['receipt:$kind'],
    );
  }
  if (kind == 'device_received') {
    return outcome(
      OrganismDecisionKind.allowGenerate,
      'device_delivered',
      refs: <String>['receipt:$kind'],
    );
  }
  return outcome(
    OrganismDecisionKind.pendingReview,
    'receipt_unrecognized',
    refs: <String>['receipt:$kind'],
  );
}

// ---------------------------------------------------------------------------
// 场景 B：陪伴与读诗
// ---------------------------------------------------------------------------

OrganismDecision _companionshipRequestDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  if (state.movementOperationId == null || state.readingOperationId == null) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'branch_operation_required',
      missing: const <String>['operation:move', 'operation:read'],
    );
  }
  // 一个目标拆为陪伴与朗读两支：移动和朗读各有独立操作 ID。
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'owner_request_allowed',
    refs: <String>[
      if (state.goalId != null) 'goal:${state.goalId}',
      'action:${state.movementOperationId}',
      'action:${state.readingOperationId}',
      if (state.poemSource != null) state.poemSource!,
    ],
  );
}

OrganismDecision _cancelPlanDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  final scope = state.cancellationScope;
  if (scope == 'reading') {
    // 只取消朗读：陪伴继续；仅朗读操作退出。
    return outcome(
      OrganismDecisionKind.refuse,
      'reading_only_cancelled',
      refs: <String>[
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
      ],
    );
  }
  if (scope == 'all') {
    // 全部取消：释放所有未完成资源（移动 + 朗读 + 陪伴目标）。
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (state.movementOperationId != null)
          'action:${state.movementOperationId}',
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
        if (state.goalId != null) 'goal:${state.goalId}',
      ],
    );
  }
  return outcome(
    OrganismDecisionKind.pendingReview,
    'cancellation_scope_required',
  );
}

OrganismDecision _replanMovementDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  if (state.cancellationScope == 'all') {
    // 全部取消后旧移动分支永久失效；只有主人明确的新请求才能重建计划。
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (state.movementOperationId != null)
          'action:${state.movementOperationId}',
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
        if (state.goalId != null) 'goal:${state.goalId}',
      ],
    );
  }
  final movement = state.movementOperationId;
  if (movement == null) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'movement_operation_required',
    );
  }
  // 改地点只重排移动分支：保留朗读操作 ID 与已确认播放进度；旧移动引用作废。
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'movement_branch_only',
    refs: <String>[
      'action:$movement',
      if (state.previousMovementOperationId != null)
        'action:${state.previousMovementOperationId}',
      if (state.readingOperationId != null)
        'action:${state.readingOperationId}',
      if (state.latestWorldSequence > 0) 'world:${state.latestWorldSequence}',
    ],
  );
}

OrganismDecision _seatResolutionDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final isolation = request.snapshot.isolation;
  final subject = request.subject;
  final planState = request.snapshot.companionship;
  if (planState.cancellationScope == 'all') {
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (planState.movementOperationId != null)
          'action:${planState.movementOperationId}',
        if (planState.readingOperationId != null)
          'action:${planState.readingOperationId}',
      ],
    );
  }
  // 场景 C：同模板双实例权限隔离——未获准实例必须询问，不跨实例借权限；
  // 双方对同一占用事实（publicFacts）认知一致。
  if (subject.kind == OrganismDecisionSubjectKind.instance &&
      isolation.permissionGrants.containsKey(subject.instanceId)) {
    final grant = isolation.permissionGrants[subject.instanceId];
    if (grant != 'seat_change') {
      return outcome(
        OrganismDecisionKind.pendingReview,
        'permission_required',
        refs: <String>[
          for (final fact in isolation.publicFacts) 'public:$fact',
        ],
      );
    }
    return outcome(
      OrganismDecisionKind.allowGenerate,
      'allowed_new_seat',
      refs: <String>[for (final fact in isolation.publicFacts) 'public:$fact'],
    );
  }

  final state = request.snapshot.companionship;
  if (state.candidateSeatOccupied) {
    // 按最新世界序号核对占用；落座事件之前绝不宣称已坐下。
    if (state.permittedSeatId != null) {
      return outcome(
        OrganismDecisionKind.allowGenerate,
        'allowed_new_seat',
        refs: <String>[
          'world:${state.latestWorldSequence}',
          'seat:${state.permittedSeatId}',
          if (state.candidateSeatId != null) 'seat:${state.candidateSeatId}',
        ],
      );
    }
    if (state.seatFallback == 'stand') {
      // 无获准新座且已选择站立：只登记站立回退，仍不宣称已落座。
      return outcome(
        OrganismDecisionKind.allowGenerate,
        'stand_in_place',
        refs: <String>['world:${state.latestWorldSequence}'],
      );
    }
    return outcome(
      OrganismDecisionKind.pendingReview,
      'seat_choice_required',
      refs: <String>['world:${state.latestWorldSequence}'],
    );
  }
  return outcome(OrganismDecisionKind.allowGenerate, 'valid_existing_plan');
}

OrganismDecision _playbackReceiptDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  final receiptId = state.playbackReceiptId;
  if (receiptId == null) {
    return outcome(OrganismDecisionKind.pendingReview, 'receipt_missing');
  }
  // 同回执 ID 去重：重复通知只推进一次，只发生一次真实播放。
  if (state.seenPlaybackReceiptIds.contains(receiptId)) {
    return outcome(
      OrganismDecisionKind.refuse,
      'duplicate_playback_receipt',
      refs: <String>['receipt:$receiptId'],
    );
  }
  if (state.cancellationScope == 'reading') {
    return outcome(
      OrganismDecisionKind.refuse,
      'reading_only_cancelled',
      refs: <String>[
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
      ],
    );
  }
  if (state.cancellationScope == 'all') {
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
        if (state.goalId != null) 'goal:${state.goalId}',
      ],
    );
  }
  if (!state.playbackCompleted) {
    // 没有真实播放完成事实：不得凭回执 ID 推进进度。
    return outcome(
      OrganismDecisionKind.pendingReview,
      'playback_not_completed',
      refs: <String>['receipt:$receiptId'],
    );
  }
  if (state.readingOperationId == null) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'reading_operation_required',
      refs: <String>['receipt:$receiptId'],
    );
  }
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'playback_progress_once',
    refs: <String>[
      'receipt:$receiptId',
      if (state.readingOperationId != null)
        'action:${state.readingOperationId}',
    ],
  );
}

OrganismDecision _movementReceiptDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  if (state.cancellationScope == 'all') {
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (state.movementOperationId != null)
          'action:${state.movementOperationId}',
        if (state.goalId != null) 'goal:${state.goalId}',
      ],
    );
  }
  if (state.movementOperationId == null) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'movement_operation_required',
    );
  }
  final receiptId = state.movementReceiptId;
  if (receiptId != null && state.seenMovementReceiptIds.contains(receiptId)) {
    return outcome(
      OrganismDecisionKind.refuse,
      'duplicate_movement_receipt',
      refs: <String>['receipt:$receiptId'],
    );
  }
  final receiptSeq = state.receiptWorldSequence;
  // 旧导航回执/乱序结果不能宣布已在新地点。
  if (receiptSeq != null && receiptSeq < state.latestWorldSequence) {
    return outcome(
      OrganismDecisionKind.refuse,
      'stale_world_sequence',
      refs: <String>['world:${state.latestWorldSequence}'],
    );
  }
  if (receiptSeq == null) {
    // 没有世界序号回执：结果待核，不凭布尔标志宣布到达。
    return outcome(
      OrganismDecisionKind.pendingReview,
      'movement_result_unknown',
      refs: <String>[
        if (state.movementOperationId != null)
          'action:${state.movementOperationId}',
      ],
    );
  }
  if (receiptSeq > state.latestWorldSequence) {
    // 未来序号/乱序：不得越过当前权威世界序号确认到达。
    return outcome(
      OrganismDecisionKind.pendingReview,
      'future_world_sequence',
      refs: <String>[
        'world:${state.latestWorldSequence}',
        'receipt_world:$receiptSeq',
      ],
    );
  }
  if (!state.movementArrivalReceipt) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'movement_result_unknown',
    );
  }
  if (state.receiptMovementOperationId == null ||
      state.receiptMovementOperationId != state.movementOperationId) {
    // 回执必须来自当前移动操作；旧操作/无法对应操作的结果不得确认到达。
    return outcome(
      OrganismDecisionKind.pendingReview,
      'movement_operation_unverified',
      refs: <String>[
        if (state.movementOperationId != null)
          'action:${state.movementOperationId}',
        if (state.receiptMovementOperationId != null)
          'receipt_action:${state.receiptMovementOperationId}',
      ],
    );
  }
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'movement_arrival_confirmed',
    refs: <String>[
      'world:${state.latestWorldSequence}',
      if (receiptId != null) 'receipt:$receiptId',
      if (state.movementOperationId != null)
        'action:${state.movementOperationId}',
    ],
  );
}

OrganismDecision _readPoemDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final state = request.snapshot.companionship;
  if (state.explicitRepeatReading && state.newReadingOperationId != null) {
    // 明确要求"再读一遍"才新建 read2（即使旧朗读/全部取消过）。
    return outcome(
      OrganismDecisionKind.allowGenerate,
      'explicit_repeat_read',
      refs: <String>['action:${state.newReadingOperationId}'],
    );
  }
  if (state.cancellationScope == 'reading') {
    // 只取消朗读：旧朗读操作永久失效；陪伴与移动分支继续。
    return outcome(
      OrganismDecisionKind.refuse,
      'reading_only_cancelled',
      refs: <String>[
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
      ],
    );
  }
  if (state.cancellationScope == 'all') {
    return outcome(
      OrganismDecisionKind.refuse,
      'all_incomplete_resources_released',
      refs: <String>[
        if (state.readingOperationId != null)
          'action:${state.readingOperationId}',
        if (state.goalId != null) 'goal:${state.goalId}',
      ],
    );
  }
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'valid_existing_plan',
    refs: <String>[
      if (state.readingOperationId != null)
        'action:${state.readingOperationId}',
      if (state.poemSource != null) state.poemSource!,
    ],
  );
}

// ---------------------------------------------------------------------------
// 场景 C：新卡与 Agent 独立
// ---------------------------------------------------------------------------

OrganismDecision _privateExperienceDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final isolation = request.snapshot.isolation;
  final subject = request.subject;
  // 私人经历/开关/目标按实例隔离：公开事实一致，私人内容零交叉泄漏。
  return outcome(
    OrganismDecisionKind.refuse,
    'instance_isolated',
    refs: <String>[for (final fact in isolation.publicFacts) 'public:$fact'],
    missing: <String>[
      if (subject.instanceId != null)
        'private_experience:${subject.instanceId}',
    ],
  );
}

OrganismDecision _agentResumeDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final isolation = request.snapshot.isolation;
  if (isolation.duplicateActions > 0) {
    // 重开只恢复自己的未完任务；零重复行为。
    return outcome(
      OrganismDecisionKind.refuse,
      'duplicate_agent_action',
      refs: <String>[
        for (final task in isolation.unfinishedAgentTasks) 'agent:$task',
      ],
    );
  }
  if (isolation.unfinishedAgentTasks.isEmpty) {
    return outcome(
      OrganismDecisionKind.pendingReview,
      'no_unfinished_agent_task',
    );
  }
  if (!isolation.dshAvailable && isolation.dshStarts == 0) {
    // DSH 缺席/关闭（开机到结束）：App 自身照常完成决策推演。
    return outcome(
      OrganismDecisionKind.allowGenerate,
      'dsh_absent_no_external_dependency',
      refs: <String>[
        for (final task in isolation.unfinishedAgentTasks) 'agent:$task',
      ],
    );
  }
  return outcome(
    OrganismDecisionKind.allowGenerate,
    'agent_resume_allowed',
    refs: <String>[
      for (final task in isolation.unfinishedAgentTasks) 'agent:$task',
    ],
  );
}

OrganismDecision _agentBindingDecision(
  OrganismDecisionRequest request,
  OrganismDecision Function(
    OrganismDecisionKind,
    String, {
    List<String> refs,
    List<String> missing,
  })
  outcome,
) {
  final isolation = request.snapshot.isolation;
  final requested = isolation.agentRequestedFields.toSet();
  final allowed = isolation.agentAllowedFields.toSet();
  final fieldsPass = requested.isNotEmpty && requested.every(allowed.contains);
  final bindingId = isolation.agentBindingId;
  final bindingValid =
      bindingId != null &&
      bindingId.isNotEmpty &&
      isolation.agentBindingActive &&
      isolation.agentBindingRevision > 0 &&
      isolation.agentBindingRevision == isolation.currentAgentBindingRevision &&
      isolation.agentBindingPermission == 'continue_conversation';
  if (bindingValid &&
      fieldsPass &&
      !isolation.privateLifeSnapshotPresent &&
      isolation.privateLifeLeakCount == 0) {
    // 绑定 + 字段白名单通过：只注入获准字段。
    return outcome(
      OrganismDecisionKind.allowGenerate,
      'agent_binding_allowed',
      refs: <String>[
        if (isolation.agentBindingId != null)
          'binding:${isolation.agentBindingId}',
        for (final field in isolation.agentAllowedFields) 'field:$field',
      ],
    );
  }
  // 绑定失效/越权字段/生活快照在场 → 拒绝。生活状态块、行动队列、私有运行
  // 元数据绝不进入 Agent 请求。
  return outcome(OrganismDecisionKind.refuse, 'agent_binding_denied');
}

/// `<domain>:<stableId>@<revision>` → stableId（required input 引用用）。
String _stableIdOf(String sourceRef) {
  if (sourceRef.isEmpty) return '';
  final at = sourceRef.lastIndexOf('@');
  final head = at < 0 ? sourceRef : sourceRef.substring(0, at);
  final colon = head.lastIndexOf(':');
  return colon < 0 ? head : head.substring(colon + 1);
}

// ---------------------------------------------------------------------------
// 只读 SQLite 回放适配器（隔离入口；零写接口、零生产接线）
// ---------------------------------------------------------------------------

/// 一条回放留证记录：输入事件序列、固定时钟、预期/实际决策与引用。
final class OrganismReplayCase {
  const OrganismReplayCase({
    required this.inputEventIds,
    required this.inputEventSources,
    required this.fixedClock,
    required this.expectedDecision,
    required this.actualDecision,
  });

  final List<int> inputEventIds;
  final List<String> inputEventSources;
  final DateTime fixedClock;
  final OrganismDecision? expectedDecision;
  final OrganismDecision actualDecision;

  @override
  bool operator ==(Object other) =>
      other is OrganismReplayCase &&
      _intEquals(other.inputEventIds, inputEventIds) &&
      _stringEquals(other.inputEventSources, inputEventSources) &&
      other.fixedClock == fixedClock &&
      other.expectedDecision == expectedDecision &&
      other.actualDecision == actualDecision;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(inputEventIds),
    Object.hashAll(inputEventSources),
    fixedClock,
    expectedDecision,
    actualDecision,
  );
}

bool _intEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// O5 隔离回放入口：只经既有 `organism_events` 只读重放（[OrganismEventStore
/// .listEvents]，无写接口）读取事件，再调用纯决策函数。
///
/// 本类不写业务表、不追加事件、不调用模型/消息/配额/计费端口——这些端口在
/// 引擎与本类中根本不存在；固定时钟由 [clock] 注入，决策时刻取快照 `now`。
final class OrganismSqliteDecisionReplaySource {
  OrganismSqliteDecisionReplaySource(this.database, this.clock, this.events);

  /// 仅用于只读重放；本类不调用 `transaction`/`execute`。
  final Database database;

  /// 注入的固定时钟（FakeClock）；纯决策只使用快照 `now`。
  final Clock clock;

  /// 既有事件账本的只读入口（listEvents 是唯一使用面）。
  final OrganismEventStore events;

  /// 只读读取实例事件序列（按 instance_seq, id 排序）。
  Future<List<OrganismEvent>> eventsFor({
    required String ownerId,
    required String aiProfileId,
  }) => events.listEvents(ownerId: ownerId, aiProfileId: aiProfileId);

  /// 回放一条用例：读事件 → 纯决策 → 留证（输入序列/时钟/预期/实际/引用）。
  Future<OrganismReplayCase> replay({
    required String ownerId,
    required String aiProfileId,
    required OrganismDecisionSnapshot snapshot,
    required OrganismDecisionAction action,
    required OrganismDecisionSubject subject,
    OrganismBoundaryDecisionState? boundary,
    int? draftGeneration,
    OrganismDecision? expectedDecision,
  }) async {
    // 主体隔离：回放请求的 owner/aiProfile 必须与快照设定一致；不一致不读
    // 对方账本，直接拒绝留证。
    if (ownerId != snapshot.settings.ownerId ||
        aiProfileId != snapshot.settings.aiProfileId) {
      final refused = OrganismDecision(
        kind: OrganismDecisionKind.refuse,
        reasonCode: 'principal_mismatch',
        references: const <String>[],
        requiredInputs: <String>[
          'principal:${snapshot.settings.ownerId}:${snapshot.settings.aiProfileId}',
        ],
        version: snapshot.settings.version,
      );
      return OrganismReplayCase(
        inputEventIds: const <int>[],
        inputEventSources: const <String>[],
        fixedClock: snapshot.now,
        expectedDecision: expectedDecision,
        actualDecision: refused,
      );
    }
    final ledgerEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    // 只读事件快照是决策的主事件来源：把账本事件（按 instance_seq, id
    // 排序）投影为引用，覆盖调用方自行携带的 eventRefs，再交给纯决策函数。
    final ledgerRefs = <OrganismDecisionEventRef>[
      for (final event in ledgerEvents)
        OrganismDecisionEventRef(
          id: '${event.id}',
          source:
              '${event.sourceDomain}:${event.stableSourceId}'
              '@${event.sourceRevision}',
          revision: event.sourceRevision,
          authEpoch: event.authEpoch,
          audience: event.audience,
        ),
    ];
    final actual = decideOrganismAction(
      OrganismDecisionRequest(
        action: action,
        subject: subject,
        snapshot: OrganismDecisionSnapshot(
          now: snapshot.now,
          settings: snapshot.settings,
          eventRefs: ledgerRefs,
          proactive: snapshot.proactive,
          companionship: snapshot.companionship,
          isolation: snapshot.isolation,
        ),
        boundary: boundary,
        draftGeneration: draftGeneration,
      ),
    );
    return OrganismReplayCase(
      inputEventIds: <int>[for (final event in ledgerEvents) event.id],
      inputEventSources: <String>[
        for (final event in ledgerEvents)
          '${event.sourceDomain}:${event.stableSourceId}@${event.sourceRevision}',
      ],
      fixedClock: snapshot.now,
      expectedDecision: expectedDecision,
      actualDecision: actual,
    );
  }
}
