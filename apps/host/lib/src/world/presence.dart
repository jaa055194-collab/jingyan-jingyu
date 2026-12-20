/// FR-36/FR-37 世界 presence：位置 2–5Hz 同步、拜访会话、门锁权威在宿主。
///
/// 位置权威在宿主：客户端只上报/插值，服务端是唯一状态源。拜访规则：
/// 好友可进小院；室内需邀请；单户同时访客上限 4；被拉黑方无法拜访（C-5）；
/// 主人不在时其 AI 可接待（默认开、可关）。门锁/被拒/超时回自家都记日志，
/// 不静默。宿主离线时位置冻结，恢复后续算，不补造"路上发生过什么"。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 三维位置。
class Position {
  const Position(this.x, this.y, this.z);

  final double x;
  final double y;
  final double z;

  Map<String, Object?> toJson() => {'x': x, 'y': y, 'z': z};
}

/// 形象动画状态（FR-40：idle / walk / wave / sit）。
enum PresenceMotion {
  idle('idle'),
  walk('walk'),
  sit('sit'),
  wave('wave');

  const PresenceMotion(this.wire);
  final String wire;
  static PresenceMotion? tryParse(String raw) {
    for (final motion in values) {
      if (motion.wire == raw) return motion;
    }
    return null;
  }
}

/// 拜访所在区域。
enum VisitLocation {
  yard('yard'),
  indoor('indoor');

  const VisitLocation(this.wire);
  final String wire;
}

/// 拜访会话状态。
enum VisitStatus {
  active('active'),
  ended('ended'),
  timedOut('timed_out'),
  denied('denied');

  const VisitStatus(this.wire);
  final String wire;
}

/// presence 上的一位置快照。
///
/// [label]/[status] are optional life-expression fields used by the street view
/// for the owner's own AI residents. They are absent for ordinary human/visitor
/// records so existing JSON stays byte-identical; the street client parses them
/// only when present.
class PresenceRecord {
  const PresenceRecord({
    required this.residentId,
    required this.spaceId,
    required this.position,
    required this.motion,
    required this.updatedAt,
    this.label,
    this.status,
    this.location,
    this.cellId,
    this.yaw,
  });

  final String residentId;
  final String spaceId;
  final Position position;
  final PresenceMotion motion;
  final DateTime updatedAt;

  /// Short status label (at most 32 characters), e.g. "在家看书".
  final String? label;

  /// One of `online|busy|away|offline`; null for records that predate life.
  final String? status;

  /// 室内/小院标记（v2.1 §5.6 隐私门禁）；null = 旧记录或宅外/公共记录。
  final VisitLocation? location;

  /// 室内房间/单元格 id（可选，≤64）；null = 未细分。
  final String? cellId;

  /// 朝向，弧度，three.js `rotation.y` 语义（0 朝 +z）；null = 未上报。
  final double? yaw;

  Map<String, Object?> toJson() => {
    'residentId': residentId,
    'spaceId': spaceId,
    'position': position.toJson(),
    'motion': motion.wire,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (label != null) 'label': label,
    if (status != null) 'status': status,
    if (location != null) 'location': location!.wire,
    if (cellId != null) 'cellId': cellId,
    if (yaw != null) 'yaw': yaw,
  };
}

/// 一次拜访会话。
class VisitSession {
  const VisitSession({
    required this.visitId,
    required this.visitorId,
    required this.hostOwnerId,
    required this.location,
    required this.status,
    required this.startedAt,
    required this.endedAt,
    this.expiresAt,
    this.endedReason,
    this.pausedAt,
    this.pausedUntil,
  });

  final String visitId;
  final String visitorId;
  final String hostOwnerId;
  final VisitLocation location;
  final VisitStatus status;
  final DateTime startedAt;
  final DateTime? endedAt;

  /// R3/W5：拜访有效期（到期由 tick 节流扫描结算为 timed_out）。
  final DateTime? expiresAt;

  /// R3/W5：结束原因码（`visit_expired` / `blocked` / `host_restart` 等）。
  final String? endedReason;

  /// R3/W5：断线暂停时刻 / 30s 重连窗截止（暂停期间不授予访问、保留容量名额）。
  final DateTime? pausedAt;
  final DateTime? pausedUntil;

  bool get isPaused => pausedAt != null;

  bool get isActive => status == VisitStatus.active;

  Map<String, Object?> toJson() => {
    'visitId': visitId,
    'visitorId': visitorId,
    'hostOwnerId': hostOwnerId,
    'location': location.wire,
    'status': status.wire,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'endedAt': endedAt?.toUtc().toIso8601String(),
    if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
    if (endedReason != null) 'endedReason': endedReason,
  };
}

/// presence 事件动作常量。门锁/被拒/超时回自家都需留痕（AC-22）。
abstract final class PresenceEventAction {
  static const String visitStarted = 'visit.started';
  static const String visitBlocked = 'visit.blocked';
  static const String visitNotFriend = 'visit.not_friend';
  static const String visitDoorLocked = 'visit.door_locked';
  static const String visitCapacityRejected = 'visit.capacity_rejected';
  static const String visitHostAbsent = 'visit.host_absent';
  static const String visitEnded = 'visit.ended';
  static const String visitTimeoutHome = 'visit.timeout_home';

  /// v2.1 行走意图被拒（越权/门锁/未拜访），固定原因码写进 details。
  static const String walkDenied = 'walk.denied';

  /// v1.6 门状态改变（open/closed，details 带 doorId/state/revision）。
  static const String doorChanged = 'door.changed';

  /// v1.6 门权限被拒（details 带 doorId/reason）。
  static const String doorDenied = 'door.denied';

  /// R3/W2 主人撤销室内邀请（details 带 count）：审计留痕，不静默。
  static const String invitationRevoked = 'visit.invitation_revoked';

  /// R3/W5 固定交互动作/占用释放审计（details 带 action/objectId/objectRevision）。
  static const String interactAction = 'interact.action';

  /// R3/W5 启动恢复审计：安全点落位、保留的拜访、恢复的行程。
  static const String recoverySafePoint = 'recovery.safe_point';
  static const String visitRecovered = 'visit.recovered';
  static const String journeyRecovered = 'journey.recovered';

  /// R3/W5 拜访断线暂停/重连恢复（30s 重连窗，保留 visitId 与容量名额）。
  static const String visitPaused = 'visit.paused';
  static const String visitResumed = 'visit.resumed';
}

/// 一条 presence 日志（不含正文；只记录动作与参与方）。
class PresenceEvent {
  const PresenceEvent({
    required this.action,
    required this.visitorId,
    required this.hostOwnerId,
    required this.visitId,
    required this.at,
    this.details = const <String, Object?>{},
  });

  final String action;
  final String? visitorId;
  final String? hostOwnerId;
  final String? visitId;
  final DateTime at;
  final Map<String, Object?> details;

  Map<String, Object?> toJson() => {
    'action': action,
    'visitorId': visitorId,
    'hostOwnerId': hostOwnerId,
    'visitId': visitId,
    'at': at.toUtc().toIso8601String(),
    'details': details,
  };
}

/// 好友/拉黑/主人在场判定。由 social 模块提供真实实现。
abstract interface class VisitAccessPolicy {
  Future<bool> areFriends(String visitorId, String hostOwnerId);
  Future<bool> isBlocked(String visitorId, String hostOwnerId);

  /// 主人当前是否在场（在线）。
  Future<bool> isHostPresent(String hostOwnerId);

  /// 主人不在时其 AI 是否接待来访（默认开、可关）。
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId);

  /// 公共/街区 presence 的可见性（v2.1 §5.6）：viewer 能否看到 resident。
  ///
  /// 至少在「本人、本人名下 AI、好友及其 AI」范围内为真；任何方向拉黑
  /// （沿 AI→operator 继承）一律为假。**fail-closed 口径**：实现无法判定时
  /// 返回 false，调用方据此隐藏记录，不泄露存在性。
  Future<bool> canSeeResident(String viewerId, String residentId);
}

/// 保守默认：没有任何好友关系。装配真实 social 策略前，不放开拜访。
class DefaultVisitAccessPolicy implements VisitAccessPolicy {
  const DefaultVisitAccessPolicy();

  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async => false;

  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async => false;

  @override
  Future<bool> isHostPresent(String hostOwnerId) async => true;

  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async => true;

  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async =>
      viewerId == residentId;
}

/// 门禁后的 presence 快照（v2.1 §5.6/§10.2）。
///
/// 规则（fail-closed，不可见一律不返回、不泄露存在性）：
/// * 自己永远可见；
/// * `street`（公共街区）：按好友/拉黑策略收敛（[VisitAccessPolicy.canSeeResident]）；
/// * 主人自己的空间：主人可见全部；有效访客可见其拜访层级内的记录；
/// * 其他空间：`indoor` 记录只对主人与该空间**有效室内拜访**访客可见；
///   `yard` 记录只对主人与该空间有效访客（小院或室内）可见；
///   未标记 `location` 的旧记录按宅外/公共记录处理（好友/拉黑策略）。
/// * 任何策略查询异常都按不可见处理（fail-closed）。
///
/// [viewerVisit] 是 viewer 在该空间当前有效的拜访会话，没有则为 null。
/// [isOwner] 由调用方按 `homeSpaceOf(viewerId) == spaceId || viewerId == spaceId`
/// 计算；不能简单用 spaceId == viewerId，因为 homeSpaceId 可以与账号 id 不同。
Future<List<PresenceRecord>> filterVisiblePresence({
  required VisitAccessPolicy policy,
  required String viewerId,
  required String spaceId,
  required List<PresenceRecord> records,
  required VisitSession? viewerVisit,
  required bool isOwner,
}) async {
  Future<bool> canSee(String residentId) async {
    try {
      return await policy.canSeeResident(viewerId, residentId);
    } catch (_) {
      return false;
    }
  }

  Future<bool> blocked(String residentId) async {
    try {
      return await policy.isBlocked(viewerId, residentId) ||
          await policy.isBlocked(residentId, viewerId);
    } catch (_) {
      return true;
    }
  }

  final visible = <PresenceRecord>[];
  for (final record in records) {
    if (record.residentId == viewerId) {
      visible.add(record);
      continue;
    }
    final bool allowed;
    if (spaceId == 'street') {
      allowed = await canSee(record.residentId);
    } else if (record.location == VisitLocation.indoor) {
      allowed =
          isOwner ||
          (viewerVisit != null &&
              viewerVisit.location == VisitLocation.indoor);
    } else if (record.location == VisitLocation.yard) {
      allowed = isOwner || viewerVisit != null;
    } else {
      allowed =
          isOwner ||
          viewerVisit != null ||
          await canSee(record.residentId);
    }
    if (allowed && !await blocked(record.residentId)) visible.add(record);
  }
  return List<PresenceRecord>.unmodifiable(visible);
}

/// 单户同时访客上限（FR-37）。
const int maxVisitorsPerHost = 4;

/// Optional world-presence capability used by the life engine to expose an AI
/// resident's status in the street view. Implementations write the AI account as
/// an ordinary resident (never a visit) so existing visit/door semantics are
/// untouched.
abstract interface class AiLifePresenceWriter {
  /// Upserts one AI resident's position + short life label.
  Future<Result<PresenceRecord>> upsertAiPresence({
    required String aiAccountId,
    required String homeSpaceId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    required String label,
    required String status,
  });
}

/// Life-facing stroll contract kept at the existing presence module boundary,
/// so the life engine does not depend on the journey implementation file.
abstract interface class AiLifeJourneyService {
  bool hasActive(String residentId);

  Future<Result<Object?>> startStroll({
    required String residentId,
    required String homeSpaceId,
  });

  /// v2.1 §9.5/E6：AI 自家房间内的自主移动（roomMove，entry 星型图）。
  /// [activity] 为 `LifeActivity.name` 字符串（ai 侧传枚举名，本接口不依赖 ai）；
  /// [preferredRoomId] 可显式指定目标房间（必须真实存在于布局）。无目标/不在自家
  /// 空间/已在目标房间返回 `Ok(null)`；禁用（配置开关）返回 forbidden。
  Future<Result<Object?>> startRoomMove({
    required String residentId,
    required String homeSpaceId,
    required String activity,
    String? preferredRoomId,
  });
}

/// R3/W4 生活心跳提交给宿主动作服务的“活动意向”。心跳只提交意图，不直接写
/// 位置；预约、寻路、动作与释放由 [AiLifeActionService] 背后的宿主状态机完成。
final class AiLifeActivityIntent {
  const AiLifeActivityIntent({
    required this.actionId,
    required this.residentId,
    required this.ownerId,
    required this.homeSpaceId,
    required this.activity,
    required this.windowStart,
    required this.windowEnd,
    this.fromRoomId,
  });

  final String actionId;
  final String residentId;
  final String ownerId;
  final String homeSpaceId;
  final String activity;
  final DateTime windowStart;
  final DateTime windowEnd;
  final String? fromRoomId;
}

/// 动作事实的公开投影视图（用于生活标签：不提前宣称动作已开始/完成）。
final class AiLifeActionView {
  const AiLifeActionView({
    required this.phase,
    required this.publicLabel,
    required this.redacted,
    required this.performing,
    required this.arrived,
  });

  final String phase;
  final String publicLabel;
  final bool redacted;
  final bool performing;
  final bool arrived;
}

/// R3/W4 宿主动作端口：ai 侧只通过本接口提交意向/取消/读公开投影，不触碰
/// world 动作状态机实现文件（保持模块边不新增）。
abstract interface class AiLifeActionService {
  Future<Result<void>> submitIntent(AiLifeActivityIntent intent);

  Future<void> cancelAction(String residentId, {required String reason});

  Future<AiLifeActionView?> actionView(String residentId);
}

/// Presence 服务契约：位置权威 + 拜访/门锁权威都在宿主。
abstract interface class PresenceService {
  /// 位置快照下发间隔，必须落在 2–5Hz（200–500ms，NFR-04）。
  Duration get syncInterval;

  /// 宿主在线/离线开关。离线时位置冻结，恢复后续算。
  Future<void> setOnline(bool online);

  /// R3/W2：宿主当前是否在线；离线时位置冻结，帧携带 `frozen`/`frozenSince`。
  bool get isOnline;

  /// R3/W2：本次离线冻结的起始时刻（UTC）；在线时为 null。
  DateTime? get frozenSince;

  /// 登记居民与其自家空间（用于超时/结束拜访后回家）。
  Future<Result<void>> registerResident({
    required String residentId,
    required String homeSpaceId,
  });

  /// 当前登记的自家空间；未登记返回 null。
  Future<String?> homeSpaceOf(String residentId);

  /// 宿主权威地更新某居民位置。
  ///
  /// [location]/[cellId]/[yaw] 为 v2.1 可选字段：不传时保留该居民原值，
  /// 旧调用方（journey/生活引擎）行为不变。
  Future<Result<PresenceRecord>> move({
    required String residentId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    VisitLocation? location,
    String? cellId,
    double? yaw,
  });

  /// 某空间内的位置快照（按 residentId 稳定排序）。
  ///
  /// **原始数据，不做隐私过滤**：只在内部（如 AI 快照）使用；HTTP 路由必须
  /// 走 [visiblePositions]。
  Future<Result<List<PresenceRecord>>> positions(String spaceId);

  /// 门禁后的位置快照（v2.1 §5.6 室内 presence 隐私门禁）。
  ///
  /// 只返回 [viewerId] 有权看到的记录：indoor 仅主人与有效室内访客；yard 仅
  /// 主人与有效访客；街区按好友/拉黑收敛；不可见一律不返回，不泄露存在性。
  Future<Result<List<PresenceRecord>>> visiblePositions({
    required String viewerId,
    required String spaceId,
  });

  /// 单个居民当前快照。
  Future<Result<PresenceRecord>> record(String residentId);

  /// 按 visitId 取拜访会话（路由层据此做参与方鉴权）。
  Future<Result<VisitSession>> getVisit(String visitId);

  /// 主人给某访客发室内邀请，返回邀请 token。
  Future<Result<String>> grantInvitation({
    required String hostOwnerId,
    required String visitorId,
  });

  /// 发起拜访。小院需好友；室内需有效邀请；超出容量/被拉黑/主人不在且 AI 不接待则被拒。
  Future<Result<VisitSession>> requestVisit({
    required String visitorId,
    required String hostOwnerId,
    required VisitLocation location,
    String? invitationToken,
  });

  /// 主人侧的进行中拜访列表。
  Future<List<VisitSession>> activeVisits(String hostOwnerId);

  /// viewer 在该空间的**当前有效**拜访（用于 v2.1 门禁/行走权限）。
  ///
  /// 注意 `spaceId` 是房主的空间 id，可能与 `VisitSession.hostOwnerId`
  /// 不同：拜访写入时访客被放进 `homeSpaceId`；本方法按该实际空间匹配。
  /// 返回 null 表示没有有效拜访，不泄露存在性。
  Future<VisitSession?> activeVisitInSpace({
    required String visitorId,
    required String spaceId,
  });

  /// 正常结束拜访，访客回家。[endedReason] 可选稳定原因码（如 `blocked`）。
  Future<Result<VisitSession>> endVisit(String visitId, {String? endedReason});

  /// 寻路卡住/超时回自家，并记日志（FR-36，不静默）。
  Future<Result<VisitSession>> timeoutVisit(
    String visitId, {
    String? endedReason,
  });

  /// R3/W5 拜访超时扫描：`expires_at <= now` 或暂停重连窗 `paused_until <= now`
  /// 的 active 拜访（有界）。
  Future<List<VisitSession>> expiredActiveVisits({
    required DateTime now,
    int limit = 16,
  });

  /// R3/W5 拉黑撤权扫描：访客与主人之间存在拉黑（含 AI→operator 继承）的
  /// active 拜访（含暂停会话；有界；策略异常按未拉黑跳过，下一 tick 重试）。
  Future<List<VisitSession>> blockedActiveVisits({int limit = 16});

  /// R3/W5 断线暂停：最后一条有效访客连接断开时，把该访客全部 active 拜访置为
  /// 暂停（保留 visitId 与容量名额 `pauseWindow`，立即隐藏离线人：presence 回
  /// 自家、清 indoor；暂停期间 `activeVisitInSpace` 不授予访问）。
  Future<List<VisitSession>> pauseVisitsForDisconnect({
    required String visitorId,
    required DateTime now,
    required Duration pauseWindow,
  });

  /// R3/W5：访客在某空间的暂停拜访（重连窗内；无则 null）。
  Future<VisitSession?> pausedVisitInSpace({
    required String visitorId,
    required String spaceId,
  });

  /// R3/W5 重连恢复原会话：校验 `paused_until > now` 后清暂停、恢复 presence 到
  /// 主人空间的原暂停位置；可选 `location`/`invitationToken` 用于小院原位升级。
  Future<Result<VisitSession>> resumePausedVisit({
    required String visitId,
    required DateTime now,
    VisitLocation? location,
    String? invitationToken,
  });

  /// R3/W5 FR-37 接待问候持久去重：仅当该 visit 尚无 greeting_sent_at 时写入并
  /// 返回 true（同一 visitId 至多一条问候；跨重启生效）。
  Future<bool> markGreetingSent(String visitId, DateTime now);

  /// 投递失败时释放去重占位，允许后续重试。
  Future<bool> clearGreetingSent(String visitId);

  /// R3/W5 恢复路由鉴权：该访客是否曾在该空间有拜访记录（本人信息，不泄露他人）。
  Future<bool> hasVisitedSpace({
    required String visitorId,
    required String spaceId,
  });

  /// R3/W5 交互动作/占用释放审计（`world_presence_events`，固定字段）。
  Future<void> recordInteract({
    required String spaceId,
    required String actorId,
    required String action,
    required String objectId,
    required int objectRevision,
    String? state,
    String? claimId,
    String? reason,
  });

  /// 日志，可按主人过滤。
  Future<List<PresenceEvent>> events({String? hostOwnerId});

  /// Records a pre-arrival navigation timeout; no VisitSession is required.
  Future<void> recordJourneyTimeout({
    required String residentId,
    required String hostOwnerId,
  });

  /// 记录一次被拒的行走意图（越权/门锁/未拜访），固定原因码，不静默。
  Future<void> recordWalkDenied({
    required String residentId,
    required String spaceId,
    required String reason,
  });

  /// v1.6 门状态改变与权限拒绝；事件只含固定字段，不含正文或路径。
  Future<void> recordDoorChanged({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String state,
    required int revision,
  });

  Future<void> recordDoorDenied({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String reason,
  });

  /// R3/W2 撤销主人发给某访客的全部待用室内邀请，返回删除数量（幂等）。
  ///
  /// 只删除邀请 token，不结束既有拜访；已建立的室内拜访由路由层立即结束并
  /// 经 `WorldSyncService.onVisitEnded` 撤权（停帧清内景）。有删除时记审计
  /// `visit.invitation_revoked`（details.count）。
  Future<Result<int>> revokeInvitations({
    required String hostOwnerId,
    required String visitorId,
  });

  /// 清除室内标记（`location`/`cellId`），保留位置/动作/朝向/生活标签。
  ///
  /// v2.1 §9.5：居民离开家（如 AI 从房间出发散步）时显式清除室内维度，避免
  /// 过期房间随记录泄露或误导快照；`move` 的 null 参数语义是“保留原值”，故
  /// 清除必须走本方法。未登记的居民返回 notFound。
  Future<Result<void>> clearIndoor({required String residentId});
}

/// 内存实现。
class InMemoryPresenceService implements PresenceService, AiLifePresenceWriter {
  InMemoryPresenceService({
    this.clock = const SystemClock(),
    VisitAccessPolicy? policy,
    String Function()? newId,
    this.invitationTtl = const Duration(hours: 24),
    this.visitTtl = const Duration(hours: 2),
  }) : _policy = policy ?? const DefaultVisitAccessPolicy(),
       _newId = newId ?? _counterIds();

  final Clock clock;
  final VisitAccessPolicy _policy;
  final String Function() _newId;

  /// R3/W5：室内邀请有效期（默认 24h，可配置；过期拒绝）。
  final Duration invitationTtl;

  /// R3/W5：拜访有效期（默认 2h；到期由 tick 扫描结算为 timed_out）。
  final Duration visitTtl;

  bool _online = true;
  DateTime? _frozenSince;
  final Map<String, String> _home = <String, String>{};
  final Map<String, PresenceRecord> _records = <String, PresenceRecord>{};
  final Map<String, VisitSession> _visits = <String, VisitSession>{};

  /// R3/W5：暂停拜访的落点/截止（重连恢复用；visitId → 暂停信息）。
  final Map<String, ({DateTime at, DateTime until, double x, double y, double z, String? cellId, double? yaw})>
  _visitPauses = <String, ({DateTime at, DateTime until, double x, double y, double z, String? cellId, double? yaw})>{};

  /// R3/W5：拜访绑定的邀请 token（一次性消费后仍用于重连绑定校验）。
  final Map<String, String> _visitInvitations = <String, String>{};

  /// R3/W5：FR-37 接待问候已发送的 visitId（每 visit 至多一条）。
  final Set<String> _greetingSent = <String>{};
  final Map<String, ({String visitorId, String hostOwnerId, DateTime? expiresAt, DateTime? consumedAt, DateTime? revokedAt})>
  _invitations =
      <String, ({String visitorId, String hostOwnerId, DateTime? expiresAt, DateTime? consumedAt, DateTime? revokedAt})>{};
  final List<PresenceEvent> _events = <PresenceEvent>[];
  final Map<String, ({String? label, String? status})> _lifeMeta =
      <String, ({String? label, String? status})>{};

  static String Function() _counterIds() {
    var n = 0;
    return () => 'r${++n}';
  }

  PresenceRecord _decorate(PresenceRecord record) {
    final meta = _lifeMeta[record.residentId];
    if (meta == null) return record;
    return PresenceRecord(
      residentId: record.residentId,
      spaceId: record.spaceId,
      position: record.position,
      motion: record.motion,
      updatedAt: record.updatedAt,
      label: meta.label,
      status: meta.status,
      location: record.location,
      cellId: record.cellId,
      yaw: record.yaw,
    );
  }

  @override
  Future<Result<PresenceRecord>> upsertAiPresence({
    required String aiAccountId,
    required String homeSpaceId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    required String label,
    required String status,
  }) async {
    try {
      validateId(aiAccountId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (!position.x.isFinite || !position.y.isFinite || !position.z.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite position');
    }
    if (label.isEmpty || label.runes.length > 32 || !_validStatus(status)) {
      return err(FailureCode.invalidArgument, 'bad life presence label');
    }
    _home[aiAccountId] = homeSpaceId;
    final previous = _records[aiAccountId];
    final record = PresenceRecord(
      residentId: aiAccountId,
      spaceId: spaceId,
      position: position,
      motion: motion,
      updatedAt: clock.now().toUtc(),
      label: label,
      status: status,
      location: previous?.location,
      cellId: previous?.cellId,
      yaw: previous?.yaw,
    );
    _records[aiAccountId] = record;
    _lifeMeta[aiAccountId] = (label: label, status: status);
    return Ok(record);
  }

  @override
  Duration get syncInterval => const Duration(milliseconds: 250);

  @override
  bool get isOnline => _online;

  @override
  DateTime? get frozenSince => _frozenSince;

  @override
  Future<void> setOnline(bool online) async {
    if (_online == online) return;
    _online = online;
    _frozenSince = online ? null : clock.now().toUtc();
  }

  @override
  Future<Result<void>> registerResident({
    required String residentId,
    required String homeSpaceId,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    _home[residentId] = homeSpaceId;
    _records.putIfAbsent(
      residentId,
      () => PresenceRecord(
        residentId: residentId,
        spaceId: homeSpaceId,
        position: const Position(0, 0, 0),
        motion: PresenceMotion.idle,
        updatedAt: clock.now().toUtc(),
      ),
    );
    return const Ok<void>(null);
  }

  @override
  Future<String?> homeSpaceOf(String residentId) async =>
      _home[residentId];

  @override
  Future<Result<PresenceRecord>> move({
    required String residentId,
    required String spaceId,
    required Position position,
    required PresenceMotion motion,
    VisitLocation? location,
    String? cellId,
    double? yaw,
  }) async {
    if (!_online) {
      return err(FailureCode.unavailable, 'host offline: position frozen');
    }
    try {
      validateId(residentId, kind: 'resident');
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (!position.x.isFinite || !position.y.isFinite || !position.z.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite position');
    }
    if (yaw != null && !yaw.isFinite) {
      return err(FailureCode.invalidArgument, 'non-finite yaw');
    }
    final previous = _records[residentId];
    if (previous == null) {
      return err(FailureCode.notFound, 'resident not registered');
    }
    final updated = PresenceRecord(
      residentId: residentId,
      spaceId: spaceId,
      position: position,
      motion: motion,
      updatedAt: clock.now().toUtc(),
      location: location ?? previous.location,
      cellId: cellId ?? previous.cellId,
      yaw: yaw ?? previous.yaw,
    );
    _records[residentId] = updated;
    return Ok(updated);
  }

  /// 门禁后的位置快照；见 [filterVisiblePresence] 的可见性规则。
  @override
  Future<Result<List<PresenceRecord>>> visiblePositions({
    required String viewerId,
    required String spaceId,
  }) async {
    final all = await positions(spaceId);
    if (all.isErr) return Err(all.failureOrNull!);
    final visible = await filterVisiblePresence(
      policy: _policy,
      viewerId: viewerId,
      spaceId: spaceId,
      records: all.value,
      viewerVisit: await activeVisitInSpace(
        visitorId: viewerId,
        spaceId: spaceId,
      ),
      isOwner:
          spaceId == viewerId ||
          await homeSpaceOf(viewerId) == spaceId,
    );
    return Ok(visible);
  }

  @override
  Future<VisitSession?> activeVisitInSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    for (final visit in _visits.values) {
      if (!visit.isActive || visit.visitorId != visitorId) continue;
      // 暂停（重连窗）期间不授予访问。
      if (_visitPauses.containsKey(visit.visitId)) continue;
      // 访客被放进的房主空间 = homeSpaceId(hostOwnerId)，没有就回退 hostOwnerId。
      final hostSpace = _home[visit.hostOwnerId] ?? visit.hostOwnerId;
      if (hostSpace == spaceId) return visit;
    }
    return null;
  }

  @override
  Future<Result<List<PresenceRecord>>> positions(String spaceId) async {
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    final list =
        _records.values
            .where((record) => record.spaceId == spaceId)
            .map(_decorate)
            .toList()
          ..sort((a, b) => a.residentId.compareTo(b.residentId));
    return Ok(List<PresenceRecord>.unmodifiable(list));
  }

  @override
  Future<Result<PresenceRecord>> record(String residentId) async {
    final record = _records[residentId];
    if (record == null) return err(FailureCode.notFound, 'resident not found');
    return Ok(_decorate(record));
  }

  @override
  Future<Result<VisitSession>> getVisit(String visitId) async {
    final visit = _visits[visitId];
    if (visit == null) return err(FailureCode.notFound, 'visit not found');
    return Ok(visit);
  }

  @override
  Future<Result<String>> grantInvitation({
    required String hostOwnerId,
    required String visitorId,
  }) async {
    try {
      validateId(hostOwnerId, kind: 'owner');
      validateId(visitorId, kind: 'visitor');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final token = 'inv_${_newId()}';
    _invitations[token] = (
      visitorId: visitorId,
      hostOwnerId: hostOwnerId,
      expiresAt: clock.now().toUtc().add(invitationTtl),
      consumedAt: null,
      revokedAt: null,
    );
    return Ok(token);
  }

  @override
  Future<Result<int>> revokeInvitations({
    required String hostOwnerId,
    required String visitorId,
  }) async {
    try {
      validateId(hostOwnerId, kind: 'owner');
      validateId(visitorId, kind: 'visitor');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    var removed = 0;
    final now = clock.now().toUtc();
    _invitations.updateAll((token, invitation) {
      if (invitation.hostOwnerId != hostOwnerId ||
          invitation.visitorId != visitorId ||
          invitation.revokedAt != null) {
        return invitation;
      }
      removed += 1;
      return (
        visitorId: invitation.visitorId,
        hostOwnerId: invitation.hostOwnerId,
        expiresAt: invitation.expiresAt,
        consumedAt: invitation.consumedAt,
        revokedAt: now,
      );
    });
    if (removed > 0) {
      _log(
        PresenceEventAction.invitationRevoked,
        visitorId,
        hostOwnerId,
        null,
        details: <String, Object?>{'count': removed},
      );
    }
    return Ok(removed);
  }

  /// 室内邀请校验：返回 null 表示有效（并返回 token 行）；否则返回失败原因码。
  String? _invitationFailure(String? token, String visitorId, String hostOwnerId, DateTime now) {
    final invitation = token == null ? null : _invitations[token];
    if (invitation == null ||
        invitation.visitorId != visitorId ||
        invitation.hostOwnerId != hostOwnerId) {
      return 'indoor requires invitation';
    }
    if (invitation.consumedAt != null) return 'invitation_used';
    if (invitation.revokedAt != null) return 'invitation_revoked';
    if (invitation.expiresAt != null && !invitation.expiresAt!.isAfter(now)) {
      return 'invitation_expired';
    }
    return null;
  }

  void _consumeInvitation(String token, DateTime now) {
    final invitation = _invitations[token]!;
    _invitations[token] = (
      visitorId: invitation.visitorId,
      hostOwnerId: invitation.hostOwnerId,
      expiresAt: invitation.expiresAt,
      consumedAt: now,
      revokedAt: invitation.revokedAt,
    );
  }

  VisitSession? _activeVisitOf(String visitorId, String hostOwnerId) {
    for (final visit in _visits.values) {
      if (visit.isActive &&
          visit.visitorId == visitorId &&
          visit.hostOwnerId == hostOwnerId) {
        return visit;
      }
    }
    return null;
  }

  @override
  Future<Result<VisitSession>> requestVisit({
    required String visitorId,
    required String hostOwnerId,
    required VisitLocation location,
    String? invitationToken,
  }) async {
    if (!_online) return err(FailureCode.unavailable, 'host offline');
    try {
      validateId(visitorId, kind: 'visitor');
      validateId(hostOwnerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final visitorRecord = _records[visitorId];
    if (visitorRecord == null || !_home.containsKey(visitorId)) {
      return err(FailureCode.notFound, 'visitor not registered');
    }
    if (await _policy.isBlocked(visitorId, hostOwnerId)) {
      _log(PresenceEventAction.visitBlocked, visitorId, hostOwnerId, null);
      return err(FailureCode.forbidden, 'blocked');
    }
    if (!await _policy.areFriends(visitorId, hostOwnerId)) {
      _log(PresenceEventAction.visitNotFriend, visitorId, hostOwnerId, null);
      return err(FailureCode.forbidden, 'not friends');
    }
    var now = clock.now().toUtc();
    final hostSpace = _home[hostOwnerId] ?? hostOwnerId;

    // R3/W5：同一访客已有 active 拜访（含暂停/重连窗）时不重复占名额。
    var existing = _activeVisitOf(visitorId, hostOwnerId);
    if (existing != null) {
      final pause = _visitPauses[existing.visitId];
      if (pause != null && !pause.until.isAfter(now)) {
        // 重连窗已过：结算为 timed_out，再走全新准入。
        await _finish(
          existing.visitId,
          VisitStatus.timedOut,
          PresenceEventAction.visitTimeoutHome,
          endedReason: 'disconnect_timeout',
        );
        existing = null;
      } else if (pause != null) {
        // 重连窗内：恢复原会话（可原位升级 yard→indoor），不额外占名额。
        if (location == VisitLocation.indoor) {
          if (existing.location == VisitLocation.indoor) {
            final bound = _visitInvitations[existing.visitId];
            final inv = bound == null ? null : _invitations[bound];
            if (inv == null ||
                inv.revokedAt != null ||
                (inv.expiresAt != null && !inv.expiresAt!.isAfter(now))) {
              _log(PresenceEventAction.visitDoorLocked, visitorId, hostOwnerId, null);
              return err(FailureCode.forbidden, 'invitation_revoked');
            }
          } else {
            final failure = _invitationFailure(
              invitationToken,
              visitorId,
              hostOwnerId,
              now,
            );
            if (failure != null) {
              _log(PresenceEventAction.visitDoorLocked, visitorId, hostOwnerId, null);
              return err(FailureCode.forbidden, failure);
            }
          }
          if (!await _policy.isHostPresent(hostOwnerId)) {
            if (!await _policy.aiReceivesWhileAbsent(hostOwnerId)) {
              _log(PresenceEventAction.visitHostAbsent, visitorId, hostOwnerId, null);
              return err(FailureCode.unavailable, 'host absent');
            }
          }
        }
        if (location == VisitLocation.indoor &&
            existing.location != VisitLocation.indoor) {
          _consumeInvitation(invitationToken!, now);
          _visitInvitations[existing.visitId] = invitationToken;
        }
        _visitPauses.remove(existing.visitId);
        final updated = VisitSession(
          visitId: existing.visitId,
          visitorId: existing.visitorId,
          hostOwnerId: existing.hostOwnerId,
          location: location,
          status: VisitStatus.active,
          startedAt: existing.startedAt,
          endedAt: null,
          expiresAt: existing.expiresAt,
        );
        _visits[existing.visitId] = updated;
        _records[visitorId] = PresenceRecord(
          residentId: visitorId,
          spaceId: hostSpace,
          position: Position(pause.x, pause.y, pause.z),
          motion: PresenceMotion.idle,
          updatedAt: now,
          location: location,
          cellId: pause.cellId,
          yaw: pause.yaw,
        );
        _log(
          PresenceEventAction.visitResumed,
          visitorId,
          hostOwnerId,
          existing.visitId,
        );
        return Ok(updated);
      } else {
        // 已有未暂停的 active 拜访：同层级幂等返回；小院原位升级为室内不占新名额。
        if (existing.location == location) return Ok(existing);
        if (existing.location == VisitLocation.yard &&
            location == VisitLocation.indoor) {
          final failure = _invitationFailure(
            invitationToken,
            visitorId,
            hostOwnerId,
            now,
          );
          if (failure != null) {
            _log(PresenceEventAction.visitDoorLocked, visitorId, hostOwnerId, null);
            return err(FailureCode.forbidden, failure);
          }
          if (!await _policy.isHostPresent(hostOwnerId)) {
            if (!await _policy.aiReceivesWhileAbsent(hostOwnerId)) {
              _log(PresenceEventAction.visitHostAbsent, visitorId, hostOwnerId, null);
              return err(FailureCode.unavailable, 'host absent');
            }
          }
          _consumeInvitation(invitationToken!, now);
          _visitInvitations[existing.visitId] = invitationToken;
          final updated = VisitSession(
            visitId: existing.visitId,
            visitorId: existing.visitorId,
            hostOwnerId: existing.hostOwnerId,
            location: VisitLocation.indoor,
            status: VisitStatus.active,
            startedAt: existing.startedAt,
            endedAt: null,
            expiresAt: existing.expiresAt,
          );
          _visits[existing.visitId] = updated;
          final current = _records[visitorId];
          if (current != null) {
            _records[visitorId] = PresenceRecord(
              residentId: visitorId,
              spaceId: hostSpace,
              position: current.position,
              motion: PresenceMotion.idle,
              updatedAt: now,
              location: VisitLocation.indoor,
            );
          }
          return Ok(updated);
        }
        return err(FailureCode.conflict, 'visit already active');
      }
    }

    if (location == VisitLocation.indoor) {
      final failure = _invitationFailure(
        invitationToken,
        visitorId,
        hostOwnerId,
        now,
      );
      if (failure != null) {
        _log(PresenceEventAction.visitDoorLocked, visitorId, hostOwnerId, null);
        return err(FailureCode.forbidden, failure);
      }
      if (!await _policy.isHostPresent(hostOwnerId)) {
        if (!await _policy.aiReceivesWhileAbsent(hostOwnerId)) {
          _log(PresenceEventAction.visitHostAbsent, visitorId, hostOwnerId, null);
          return err(FailureCode.unavailable, 'host absent');
        }
      }
    }
    // 容量：同户最多 4 个名额（含暂停重连保留）；在单线程准入临界区内计数+插入。
    final activeCount = _visits.values
        .where((v) => v.hostOwnerId == hostOwnerId && v.isActive)
        .length;
    if (activeCount >= maxVisitorsPerHost) {
      _log(PresenceEventAction.visitCapacityRejected, visitorId, hostOwnerId, null);
      return err(FailureCode.conflict, 'visit capacity reached');
    }
    now = clock.now().toUtc();
    if (location == VisitLocation.indoor && invitationToken != null) {
      _consumeInvitation(invitationToken, now);
    }
    final visit = VisitSession(
      visitId: 'visit_${_newId()}',
      visitorId: visitorId,
      hostOwnerId: hostOwnerId,
      location: location,
      status: VisitStatus.active,
      startedAt: now,
      endedAt: null,
      expiresAt: now.add(visitTtl),
    );
    _visits[visit.visitId] = visit;
    if (location == VisitLocation.indoor && invitationToken != null) {
      _visitInvitations[visit.visitId] = invitationToken;
    }
    _records[visitorId] = PresenceRecord(
      residentId: visitorId,
      spaceId: hostSpace,
      position: visitorRecord.position,
      motion: PresenceMotion.idle,
      updatedAt: now,
      location: location,
    );
    _log(PresenceEventAction.visitStarted, visitorId, hostOwnerId, visit.visitId);
    return Ok(visit);
  }

  @override
  Future<List<VisitSession>> activeVisits(String hostOwnerId) async {
    final list =
        _visits.values
            .where((v) => v.hostOwnerId == hostOwnerId && v.isActive)
            .toList()
          ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return List<VisitSession>.unmodifiable(list);
  }

  @override
  Future<Result<VisitSession>> endVisit(String visitId, {String? endedReason}) =>
      _finish(
        visitId,
        VisitStatus.ended,
        PresenceEventAction.visitEnded,
        endedReason: endedReason,
      );

  @override
  Future<Result<VisitSession>> timeoutVisit(
    String visitId, {
    String? endedReason,
  }) => _finish(
    visitId,
    VisitStatus.timedOut,
    PresenceEventAction.visitTimeoutHome,
    endedReason: endedReason,
  );

  @override
  Future<List<VisitSession>> expiredActiveVisits({
    required DateTime now,
    int limit = 16,
  }) async {
    final current = now.toUtc();
    final list =
        _visits.values
            .where(
              (v) =>
                  v.isActive &&
                  ((v.expiresAt != null &&
                          !v.expiresAt!.toUtc().isAfter(current)) ||
                      (_visitPauses[v.visitId] != null &&
                          !_visitPauses[v.visitId]!.until.isAfter(current))),
            )
            .toList()
          ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return List<VisitSession>.unmodifiable(list.take(limit));
  }

  @override
  Future<List<VisitSession>> pauseVisitsForDisconnect({
    required String visitorId,
    required DateTime now,
    required Duration pauseWindow,
  }) async {
    final current = now.toUtc();
    final paused = <VisitSession>[];
    final record = _records[visitorId];
    for (final visit in _visits.values.toList(growable: false)) {
      if (!visit.isActive || visit.visitorId != visitorId) continue;
      if (_visitPauses.containsKey(visit.visitId)) continue;
      final until = current.add(pauseWindow);
      final position = record?.position ?? const Position(0, 0, 0.5);
      _visitPauses[visit.visitId] = (
        at: current,
        until: until,
        x: position.x,
        y: position.y,
        z: position.z,
        cellId: record?.cellId,
        yaw: record?.yaw,
      );
      final updated = VisitSession(
        visitId: visit.visitId,
        visitorId: visit.visitorId,
        hostOwnerId: visit.hostOwnerId,
        location: visit.location,
        status: visit.status,
        startedAt: visit.startedAt,
        endedAt: null,
        expiresAt: visit.expiresAt,
        pausedAt: current,
        pausedUntil: until,
      );
      _visits[visit.visitId] = updated;
      paused.add(updated);
    }
    if (paused.isNotEmpty) {
      final home = _home[visitorId] ?? visitorId;
      _records[visitorId] = PresenceRecord(
        residentId: visitorId,
        spaceId: home,
        position: const Position(0, 0, 0.5),
        motion: PresenceMotion.idle,
        updatedAt: current,
      );
      for (final visit in paused) {
        _log(
          PresenceEventAction.visitPaused,
          visitorId,
          visit.hostOwnerId,
          visit.visitId,
          details: <String, Object?>{
            'until': visit.pausedUntil!.toUtc().toIso8601String(),
          },
        );
      }
    }
    return List<VisitSession>.unmodifiable(paused);
  }

  @override
  Future<VisitSession?> pausedVisitInSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    for (final visit in _visits.values) {
      if (!visit.isActive || visit.visitorId != visitorId) continue;
      if (!_visitPauses.containsKey(visit.visitId)) continue;
      final hostSpace = _home[visit.hostOwnerId] ?? visit.hostOwnerId;
      if (hostSpace == spaceId) return visit;
    }
    return null;
  }

  @override
  Future<Result<VisitSession>> resumePausedVisit({
    required String visitId,
    required DateTime now,
    VisitLocation? location,
    String? invitationToken,
  }) async {
    final visit = _visits[visitId];
    if (visit == null) return err(FailureCode.notFound, 'visit not found');
    if (!visit.isActive) return err(FailureCode.conflict, 'visit not active');
    final pause = _visitPauses[visitId];
    if (pause == null) return err(FailureCode.conflict, 'visit not paused');
    final current = now.toUtc();
    if (!pause.until.isAfter(current)) {
      return err(FailureCode.conflict, 'visit reconnect window expired');
    }
    final targetLocation = location ?? visit.location;
    if (targetLocation == VisitLocation.indoor &&
        visit.location != VisitLocation.indoor &&
        invitationToken != null) {
      _consumeInvitation(invitationToken, current);
      _visitInvitations[visitId] = invitationToken;
    }
    _visitPauses.remove(visitId);
    final updated = VisitSession(
      visitId: visit.visitId,
      visitorId: visit.visitorId,
      hostOwnerId: visit.hostOwnerId,
      location: targetLocation,
      status: VisitStatus.active,
      startedAt: visit.startedAt,
      endedAt: null,
      expiresAt: visit.expiresAt,
    );
    _visits[visitId] = updated;
    final hostSpace = _home[visit.hostOwnerId] ?? visit.hostOwnerId;
    _records[visit.visitorId] = PresenceRecord(
      residentId: visit.visitorId,
      spaceId: hostSpace,
      position: Position(pause.x, pause.y, pause.z),
      motion: PresenceMotion.idle,
      updatedAt: current,
      location: targetLocation,
      cellId: pause.cellId,
      yaw: pause.yaw,
    );
    _log(
      PresenceEventAction.visitResumed,
      visit.visitorId,
      visit.hostOwnerId,
      visitId,
    );
    return Ok(updated);
  }

  @override
  Future<List<VisitSession>> blockedActiveVisits({int limit = 16}) async {
    final active = _visits.values.where((v) => v.isActive).toList()
      ..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    final out = <VisitSession>[];
    for (final visit in active) {
      if (out.length >= limit) break;
      try {
        if (await _policy.isBlocked(visit.visitorId, visit.hostOwnerId)) {
          out.add(visit);
        }
      } catch (_) {
        // 策略读取失败：跳过本轮，下一 tick 重试。
      }
    }
    return List<VisitSession>.unmodifiable(out);
  }

  @override
  Future<bool> hasVisitedSpace({
    required String visitorId,
    required String spaceId,
  }) async {
    for (final visit in _visits.values) {
      if (visit.visitorId != visitorId) continue;
      final hostSpace = _home[visit.hostOwnerId] ?? visit.hostOwnerId;
      if (hostSpace == spaceId) return true;
    }
    return false;
  }

  @override
  Future<bool> markGreetingSent(String visitId, DateTime now) async {
    final visit = _visits[visitId];
    if (visit == null || !visit.isActive) return false;
    return _greetingSent.add(visitId);
  }

  @override
  Future<bool> clearGreetingSent(String visitId) async =>
      _greetingSent.remove(visitId);

  @override
  Future<void> recordInteract({
    required String spaceId,
    required String actorId,
    required String action,
    required String objectId,
    required int objectRevision,
    String? state,
    String? claimId,
    String? reason,
  }) async {
    final details = <String, Object?>{
      'action': action,
      'objectId': objectId,
      'objectRevision': objectRevision,
    };
    if (state != null) details['state'] = state;
    if (claimId != null) details['claimId'] = claimId;
    if (reason != null) details['reason'] = reason;
    _log(
      PresenceEventAction.interactAction,
      actorId,
      spaceId,
      null,
      details: details,
    );
  }

  Future<Result<VisitSession>> _finish(
    String visitId,
    VisitStatus status,
    String action, {
    String? endedReason,
  }) async {
    final visit = _visits[visitId];
    if (visit == null) return err(FailureCode.notFound, 'visit not found');
    if (!visit.isActive) return err(FailureCode.conflict, 'visit not active');
    _visitPauses.remove(visitId);
    final ended = VisitSession(
      visitId: visit.visitId,
      visitorId: visit.visitorId,
      hostOwnerId: visit.hostOwnerId,
      location: visit.location,
      status: status,
      startedAt: visit.startedAt,
      endedAt: clock.now().toUtc(),
      expiresAt: visit.expiresAt,
      endedReason:
          endedReason ??
          (status == VisitStatus.timedOut ? 'visit_timeout' : 'visit_ended'),
    );
    _visits[visitId] = ended;
    final home = _home[visit.visitorId];
    final current = _records[visit.visitorId];
    if (home != null && current != null) {
      _records[visit.visitorId] = PresenceRecord(
        residentId: visit.visitorId,
        spaceId: home,
        position: current.position,
        motion: PresenceMotion.idle,
        updatedAt: clock.now().toUtc(),
      );
    }
    _log(action, visit.visitorId, visit.hostOwnerId, visit.visitId);
    return Ok(ended);
  }

  @override
  Future<void> recordJourneyTimeout({
    required String residentId,
    required String hostOwnerId,
  }) async {
    _log(PresenceEventAction.visitTimeoutHome, residentId, hostOwnerId, null);
  }

  @override
  Future<void> recordWalkDenied({
    required String residentId,
    required String spaceId,
    required String reason,
  }) async {
    _log(
      PresenceEventAction.walkDenied,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{'reason': reason},
    );
  }

  @override
  Future<void> recordDoorChanged({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String state,
    required int revision,
  }) async {
    _log(
      PresenceEventAction.doorChanged,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{
        'doorId': doorId,
        'state': state,
        'revision': revision,
      },
    );
  }

  @override
  Future<void> recordDoorDenied({
    required String spaceId,
    required String residentId,
    required String doorId,
    required String reason,
  }) async {
    _log(
      PresenceEventAction.doorDenied,
      residentId,
      spaceId,
      null,
      details: <String, Object?>{'doorId': doorId, 'reason': reason},
    );
  }

  @override
  Future<Result<void>> clearIndoor({required String residentId}) async {
    final previous = _records[residentId];
    if (previous == null) {
      return err(FailureCode.notFound, 'resident not registered');
    }
    _records[residentId] = PresenceRecord(
      residentId: previous.residentId,
      spaceId: previous.spaceId,
      position: previous.position,
      motion: previous.motion,
      updatedAt: clock.now().toUtc(),
      label: previous.label,
      status: previous.status,
      // location/cellId 显式清空；yaw 朝向保留（不是室内维度）。
      yaw: previous.yaw,
    );
    return const Ok<void>(null);
  }

  @override
  Future<List<PresenceEvent>> events({String? hostOwnerId}) async {
    final list = hostOwnerId == null
        ? List<PresenceEvent>.of(_events)
        : _events.where((e) => e.hostOwnerId == hostOwnerId).toList();
    return List<PresenceEvent>.unmodifiable(list);
  }

  void _log(
    String action,
    String? visitorId,
    String? hostOwnerId,
    String? visitId, {
    Map<String, Object?> details = const <String, Object?>{},
  }) {
    _events.add(
      PresenceEvent(
        action: action,
        visitorId: visitorId,
        hostOwnerId: hostOwnerId,
        visitId: visitId,
        at: clock.now().toUtc(),
        details: details,
      ),
    );
  }
}

bool _validStatus(String status) =>
    status == 'online' ||
    status == 'busy' ||
    status == 'away' ||
    status == 'offline';
