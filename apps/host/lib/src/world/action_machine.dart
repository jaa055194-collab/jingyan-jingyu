/// R3/W4 宿主动作状态机（纯内存、纯确定性、可注入时钟时间）。
///
/// 状态推进：`reserved`（预约）→ `pathfinding`（寻路）→ `moving`（途中）→
/// `waitingAtDoor`（门前等待）→ `aligning`（对齐）→ `acting`（动作）→
/// `releasing`（释放）→ `completed`，以及 `failed` / `cancelled` / `replaced`。
///
/// 关键纪律：
/// * 位置/门/占用只在宿主状态机内推进；心跳只提交“活动意向”，不直接覆盖位置。
/// * 预约先于寻路：先在映射候选房间中原子占用逻辑占用点（`spot:<activity>:<room>`），
///   再按实时门状态在真实室内拓扑上 A*（见 [ActionRoutePlanner]）。
/// * 有限重算：锁门（locked）或目标被占（occupied）按映射候选顺序尝试，最多
///   [maxReplans] 次重算；途中改日程从最后确认节点重算并释放旧预约；超过上限
///   稳定失败 `replan_limit`，不再往返抖动。关闭（closed）铰链门可走到本侧门前
///   等待锚点，开门后从该节点续算；等待超过 [maxDoorWait] 失败并释放。
/// * 晚入相位：窗口已过结束时间不预约/不移动/不开始，记 `window_elapsed`；窗口
///   已开始未结束只执行到原窗口结束时刻，不从头重跑默认时长。
/// * 可证实事实：对外只通过 [WorldActionMachine.factFor] 的只读投影回答；同一
///   投影给出发前/途中/到位后一致的目标与计划活动，且当前活动只有真正 `acting`
///   或 `completed` 后才标为事实。私密动作对非特权视图脱敏，不泄露房间/路径/动作。
library;

import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

import 'action_route.dart';
import 'activity_mapping.dart';
import 'doors.dart';
import 'layout_store.dart';
import 'presence.dart';

/// 动作主状态。
enum WorldActionState {
  reserved('reserved'),
  pathfinding('pathfinding'),
  moving('moving'),
  waitingAtDoor('waiting_at_door'),
  aligning('aligning'),
  acting('acting'),
  releasing('releasing'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled'),
  replaced('replaced');

  const WorldActionState(this.wire);
  final String wire;

  bool get isTerminal =>
      this == completed ||
      this == failed ||
      this == cancelled ||
      this == replaced;
}

/// 事件类型（固定枚举，详情只含稳定 ID/原因码，不含正文/自由文本）。
abstract final class WorldActionEventKind {
  static const String reserved = 'reserved';
  static const String pathfinding = 'pathfinding';
  static const String departed = 'departed';
  static const String waitAtDoor = 'wait_at_door';
  static const String resumed = 'resumed';
  static const String replanned = 'replanned';
  static const String candidateSkipped = 'candidate_skipped';
  static const String aligned = 'aligned';
  static const String actionStarted = 'action_started';
  static const String releasing = 'releasing';
  static const String completed = 'completed';
  static const String failed = 'failed';
  static const String cancelled = 'cancelled';
  static const String skipped = 'skipped';
  static const String replaced = 'replaced';
}

/// 一次动作事件（可证实时间线；有界）。
final class WorldActionEvent {
  const WorldActionEvent({
    required this.seq,
    required this.at,
    required this.kind,
    this.detail = const <String, Object?>{},
  });

  final int seq;
  final DateTime at;
  final String kind;
  final Map<String, Object?> detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'seq': seq,
    'at': at.toUtc().toIso8601String(),
    'kind': kind,
    'detail': detail,
  };
}

/// 宿主动作实例的输入（一个意图/日程窗口）。
final class WorldActionRequest {
  const WorldActionRequest({
    required this.actionId,
    required this.residentId,
    required this.ownerId,
    required this.homeSpaceId,
    required this.activity,
    required this.windowStart,
    required this.windowEnd,
    this.preferredRoomId,
    this.fromRoomId,
    this.fromNodeId,
  });

  final String actionId;
  final String residentId;
  final String ownerId;
  final String homeSpaceId;

  /// `LifeActivity.name` wire。
  final String activity;

  /// 活动窗口（UTC 绝对时刻；由 T1 时间/时区口径换算后传入）。
  final DateTime windowStart;
  final DateTime windowEnd;

  /// 显式首选房间；提供时必须真实存在且属于活动映射候选，不做猜测。
  final String? preferredRoomId;

  /// 新动作起始房间/节点（仅在无活动动作可续时使用）；改为 `null` 时沿用该
  /// 居民最后确认位置，否则从 `entry` 开始。
  final String? fromRoomId;
  final String? fromNodeId;
}

/// 逻辑占用点注册表（W4 抽象占位；不是 W5 座位/家具实体）。
final class ActivityOccupancy {
  final Map<String, ({String residentId, String actionId})> _holders =
      <String, ({String residentId, String actionId})>{};

  bool isAvailable(String spotId, {String? residentId}) {
    final holder = _holders[spotId];
    return holder == null ||
        (residentId != null && holder.residentId == residentId);
  }

  bool tryReserve(String spotId, String residentId, String actionId) {
    final holder = _holders[spotId];
    if (holder != null && holder.residentId != residentId) return false;
    _holders[spotId] = (residentId: residentId, actionId: actionId);
    return true;
  }

  bool release(String spotId, String residentId) {
    final holder = _holders[spotId];
    if (holder == null || holder.residentId != residentId) return false;
    _holders.remove(spotId);
    return true;
  }

  String? holderOf(String spotId) => _holders[spotId]?.residentId;

  String? holderActionOf(String spotId) => _holders[spotId]?.actionId;
}

/// 可证实动作快照（内部/宿主视图；JSON 不含原始路径几何）。
final class WorldActionSnapshot {
  const WorldActionSnapshot({
    required this.actionId,
    required this.residentId,
    required this.ownerId,
    required this.homeSpaceId,
    required this.activity,
    required this.state,
    required this.currentRoomId,
    required this.currentNodeId,
    required this.x,
    required this.y,
    required this.z,
    required this.motion,
    required this.reservationHeld,
    required this.replanCount,
    required this.revision,
    required this.events,
    required this.updatedAt,
    this.reasonCode,
    this.blockedDoorId,
    this.waitDoorId,
    this.targetRoomId,
    this.targetSpotId,
    this.yaw,
    this.windowStart,
    this.windowEnd,
    this.actionEndsAt,
    this.reservedAt,
    this.departedAt,
    this.arrivedAt,
    this.actingAt,
    this.completedAt,
    this.releasedAt,
  });

  final String actionId;
  final String residentId;
  final String ownerId;
  final String homeSpaceId;
  final String activity;
  final WorldActionState state;
  final String? reasonCode;
  final String? currentRoomId;
  final String? currentNodeId;
  final String? targetRoomId;
  final String? targetSpotId;
  final String? blockedDoorId;
  final String? waitDoorId;
  final double x;
  final double y;
  final double z;
  final double? yaw;
  final PresenceMotion motion;
  final bool reservationHeld;
  final int replanCount;
  final int revision;
  final DateTime? windowStart;
  final DateTime? windowEnd;
  final DateTime? actionEndsAt;
  final DateTime? reservedAt;
  final DateTime? departedAt;
  final DateTime? arrivedAt;
  final DateTime? actingAt;
  final DateTime? completedAt;
  final DateTime? releasedAt;
  final DateTime updatedAt;
  final List<WorldActionEvent> events;

  Map<String, Object?> toJson() => <String, Object?>{
    'actionId': actionId,
    'residentId': residentId,
    'ownerId': ownerId,
    'homeSpaceId': homeSpaceId,
    'activity': activity,
    'state': state.wire,
    if (reasonCode != null) 'reasonCode': reasonCode,
    if (currentRoomId != null) 'currentRoomId': currentRoomId,
    if (currentNodeId != null) 'currentNodeId': currentNodeId,
    if (targetRoomId != null) 'targetRoomId': targetRoomId,
    if (targetSpotId != null) 'targetSpotId': targetSpotId,
    if (blockedDoorId != null) 'blockedDoorId': blockedDoorId,
    if (waitDoorId != null) 'waitDoorId': waitDoorId,
    'position': <String, Object?>{'x': x, 'y': y, 'z': z},
    if (yaw != null) 'yaw': yaw,
    'motion': motion.wire,
    'reservationHeld': reservationHeld,
    'replanCount': replanCount,
    'revision': revision,
    if (windowStart != null) 'windowStart': windowStart!.toUtc().toIso8601String(),
    if (windowEnd != null) 'windowEnd': windowEnd!.toUtc().toIso8601String(),
    if (actionEndsAt != null)
      'actionEndsAt': actionEndsAt!.toUtc().toIso8601String(),
    if (reservedAt != null) 'reservedAt': reservedAt!.toUtc().toIso8601String(),
    if (departedAt != null) 'departedAt': departedAt!.toUtc().toIso8601String(),
    if (arrivedAt != null) 'arrivedAt': arrivedAt!.toUtc().toIso8601String(),
    if (actingAt != null) 'actingAt': actingAt!.toUtc().toIso8601String(),
    if (completedAt != null)
      'completedAt': completedAt!.toUtc().toIso8601String(),
    if (releasedAt != null) 'releasedAt': releasedAt!.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'events': [for (final event in events) event.toJson()],
  };
}

/// 统一只读事实投影（出发前/途中/到位后与私密动作脱敏共用）。
final class WorldActionFact {
  const WorldActionFact({
    required this.actionId,
    required this.state,
    required this.phase,
    required this.currentRoomId,
    required this.targetRoomId,
    required this.plannedActivity,
    required this.currentActivity,
    required this.arrived,
    required this.performing,
    required this.redacted,
    required this.publicLabel,
    required this.evidence,
    required this.statement,
  });

  final String? actionId;

  /// 状态 wire；无动作时为 `idle`。
  final String state;

  /// `idle|beforeDeparture|enRoute|waitingAtDoor|aligning|acting|completed|
  /// failed|cancelled|replaced`。
  final String phase;
  final String? currentRoomId;
  final String? targetRoomId;
  final String? plannedActivity;

  /// 只有真正对齐后进入动作（`acting`）或 `completed` 才非空且证据为 fact。
  final String? currentActivity;
  final bool arrived;
  final bool performing;
  final bool redacted;
  final String? publicLabel;

  /// 字段 → 证据等级（`fact`/`intent`；未知/脱敏不在此表宣称）。
  final Map<String, String> evidence;
  final String statement;

  Map<String, Object?> toJson() => <String, Object?>{
    'actionId': actionId,
    'state': state,
    'phase': phase,
    if (currentRoomId != null) 'currentRoomId': currentRoomId,
    if (targetRoomId != null) 'targetRoomId': targetRoomId,
    if (plannedActivity != null) 'plannedActivity': plannedActivity,
    if (currentActivity != null) 'currentActivity': currentActivity,
    'arrived': arrived,
    'performing': performing,
    'redacted': redacted,
    if (publicLabel != null) 'publicLabel': publicLabel,
    'evidence': evidence,
    'statement': statement,
  };
}

final class _ResidentPosition {
  _ResidentPosition({
    required this.currentNodeId,
    required this.currentRoomId,
    required this.x,
    required this.y,
    required this.z,
    this.yaw,
  });

  String currentNodeId;
  String? currentRoomId;
  double x;
  double y;
  double z;
  double? yaw;
}

final class _ActiveAction {
  _ActiveAction({
    required this.request,
    required this.candidates,
    required this.currentNodeId,
    required this.currentRoomId,
    required this.x,
    required this.y,
    required this.z,
    required this.replanCount,
    required this.reservedAt,
  }) : state = WorldActionState.reserved,
       updateAt = reservedAt,
       motion = PresenceMotion.idle;

  final WorldActionRequest request;
  final List<ActivityAnchor> candidates;
  WorldActionState state;
  String? reasonCode;
  String? currentNodeId;
  String? currentRoomId;
  String? targetRoomId;
  String? targetSpotId;
  String? blockedDoorId;
  String? waitDoorId;
  String? waitNodeId;
  ActionRoutePoint? waitPoint;
  double x;
  double y;
  double z;
  double? yaw;
  PresenceMotion motion;
  bool reservationHeld = false;
  int replanCount;
  int revision = 0;
  int _eventSeq = 0;
  final List<WorldActionEvent> events = <WorldActionEvent>[];
  List<String> path = const <String>[];
  List<ActionRoutePoint> polyline = const <ActionRoutePoint>[];
  List<double> nodeDistances = const <double>[];
  double totalDistance = 0;
  double distance = 0;
  DateTime? windowStart;
  DateTime? windowEnd;
  DateTime? actionEndsAt;
  DateTime reservedAt;
  DateTime? departedAt;
  DateTime? arrivedAt;
  DateTime? actingAt;
  DateTime? completedAt;
  DateTime? releasedAt;
  DateTime? waitStartedAt;
  DateTime? lastTickAt;
  DateTime updateAt;
  int activeRevision = 0;

  bool get isActive => !state.isTerminal;

  void emit(
    String kind,
    DateTime at, [
    Map<String, Object?> detail = const <String, Object?>{},
  ]) {
    events.add(
      WorldActionEvent(
        seq: ++_eventSeq,
        at: at.toUtc(),
        kind: kind,
        detail: detail,
      ),
    );
    if (events.length > 64) {
      events.removeRange(0, events.length - 64);
    }
    revision++;
  }

  WorldActionSnapshot snapshot() => WorldActionSnapshot(
    actionId: request.actionId,
    residentId: request.residentId,
    ownerId: request.ownerId,
    homeSpaceId: request.homeSpaceId,
    activity: request.activity,
    state: state,
    reasonCode: reasonCode,
    currentRoomId: currentRoomId,
    currentNodeId: currentNodeId,
    targetRoomId: targetRoomId,
    targetSpotId: targetSpotId,
    blockedDoorId: blockedDoorId,
    waitDoorId: waitDoorId,
    x: x,
    y: y,
    z: z,
    yaw: yaw,
    motion: motion,
    reservationHeld: reservationHeld,
    replanCount: replanCount,
    revision: revision,
    windowStart: request.windowStart.toUtc(),
    windowEnd: request.windowEnd.toUtc(),
    actionEndsAt: actionEndsAt?.toUtc(),
    reservedAt: reservedAt.toUtc(),
    departedAt: departedAt?.toUtc(),
    arrivedAt: arrivedAt?.toUtc(),
    actingAt: actingAt?.toUtc(),
    completedAt: completedAt?.toUtc(),
    releasedAt: releasedAt?.toUtc(),
    updatedAt: updateAt.toUtc(),
    events: List<WorldActionEvent>.unmodifiable(events),
  );
}

/// R3/W4 宿主动作状态机。每个居民同一时刻至多一个活动动作；全部状态在内存。
final class WorldActionMachine {
  WorldActionMachine({
    required this.spaceId,
    required this.layout,
    DoorStatus Function(String doorId)? doorStatus,
    ActivityOccupancy? occupancy,
    this.maxReplans = 2,
    this.maxDoorWait = const Duration(seconds: 30),
    this.defaultDuration = const Duration(minutes: 20),
    ActivityAnchorCatalog? catalog,
  }) : doorStatus = doorStatus ?? ((_) => DoorStatus.open),
       occupancy = occupancy ?? ActivityOccupancy(),
       _catalog = catalog;

  final String spaceId;
  final SpaceLayout layout;
  final DoorStatus Function(String doorId) doorStatus;
  final ActivityOccupancy occupancy;
  final int maxReplans;
  final Duration maxDoorWait;
  final Duration defaultDuration;
  ActivityAnchorCatalog? _catalog;

  final Map<String, _ActiveAction> _active = <String, _ActiveAction>{};
  final Map<String, WorldActionSnapshot> _current =
      <String, WorldActionSnapshot>{};
  final Map<String, List<WorldActionSnapshot>> _history =
      <String, List<WorldActionSnapshot>>{};
  final Map<String, _ResidentPosition> _positions =
      <String, _ResidentPosition>{};

  static const int _maxHistory = 16;
  static const double _metersPerSecond = 4;
  static const Duration _tickInterval = Duration(milliseconds: 250);

  /// 当前活动动作的居民 id（供宿主 tick 同步 presence；不含已终态）。
  List<String> get activeResidents =>
      List<String>.unmodifiable(_active.keys);

  /// 当前活动或最近终态快照；未知居民返回 null（不编造）。
  WorldActionSnapshot? snapshotFor(String residentId) =>
      _active[residentId]?.snapshot() ?? _current[residentId];

  /// 最近的有界终态历史（旧→新）。
  List<WorldActionSnapshot> historyFor(String residentId) =>
      List<WorldActionSnapshot>.unmodifiable(
        _history[residentId] ?? const <WorldActionSnapshot>[],
      );

  /// 统一只读事实投影。`privileged=false` 时私密动作脱敏。
  WorldActionFact factFor(String residentId, {bool privileged = true}) {
    final snapshot = snapshotFor(residentId);
    if (snapshot == null) return _idleFact(residentId, privileged: privileged);
    return _factForSnapshot(snapshot, privileged: privileged);
  }

  WorldActionFact _idleFact(String residentId, {required bool privileged}) {
    final position = _positions[residentId];
    final room = privileged ? position?.currentRoomId : null;
    return WorldActionFact(
      actionId: null,
      state: 'idle',
      phase: 'idle',
      currentRoomId: room,
      targetRoomId: null,
      plannedActivity: null,
      currentActivity: null,
      arrived: false,
      performing: false,
      redacted: false,
      publicLabel: null,
      evidence: const <String, String>{'currentRoomId': 'fact'},
      statement: room == null
          ? '我现在没有正在进行的动作。'
          : '我现在在$room，没有正在进行的动作。',
    );
  }

  WorldActionFact _factForSnapshot(
    WorldActionSnapshot snapshot, {
    required bool privileged,
  }) {
    final mapping = activityMappingOf(snapshot.activity);
    if (mapping == null) return _idleFact(snapshot.residentId, privileged: privileged);
    final projection = projectActivity(snapshot.activity, privileged: privileged)!;
    final redacted = projection.redacted;
    final state = snapshot.state;
    final arrived = snapshot.arrivedAt != null;
    final actingOrDone =
        state == WorldActionState.acting || state == WorldActionState.completed;
    final phase = switch (state) {
      WorldActionState.reserved ||
      WorldActionState.pathfinding => 'beforeDeparture',
      WorldActionState.moving => 'enRoute',
      WorldActionState.waitingAtDoor => 'waitingAtDoor',
      WorldActionState.aligning => 'aligning',
      WorldActionState.acting => 'acting',
      WorldActionState.releasing => 'releasing',
      WorldActionState.completed => 'completed',
      WorldActionState.failed => 'failed',
      WorldActionState.cancelled => 'cancelled',
      WorldActionState.replaced => 'replaced',
    };
    if (redacted) {
      return WorldActionFact(
        actionId: snapshot.actionId,
        state: state.wire,
        phase: phase,
        currentRoomId: null,
        targetRoomId: null,
        plannedActivity: null,
        currentActivity: null,
        arrived: false,
        performing: false,
        redacted: true,
        publicLabel: projection.label,
        evidence: const <String, String>{'activity': 'intent'},
        statement: '她现在在进行私人活动。',
      );
    }
    final currentRoom = snapshot.currentRoomId;
    final targetRoom = snapshot.targetRoomId ?? projection.roomId;
    final currentActivity = actingOrDone ? mapping.activity : null;
    final plannedActivity = mapping.activity;
    final statement = _statementFor(
      state: state,
      reasonCode: snapshot.reasonCode,
      currentRoom: currentRoom,
      targetRoom: targetRoom,
      label: mapping.label,
      waitDoor: snapshot.waitDoorId,
      arrived: arrived,
      currentActivity: currentActivity,
    );
    return WorldActionFact(
      actionId: snapshot.actionId,
      state: state.wire,
      phase: phase,
      currentRoomId: currentRoom,
      targetRoomId: targetRoom,
      plannedActivity: plannedActivity,
      currentActivity: currentActivity,
      arrived: arrived,
      performing: state == WorldActionState.acting,
      redacted: false,
      publicLabel: mapping.label,
      evidence: <String, String>{
        'currentRoomId': 'fact',
        'targetRoomId': arrived ? 'fact' : 'intent',
        'activity': actingOrDone ? 'fact' : 'intent',
      },
      statement: statement,
    );
  }

  String _statementFor({
    required WorldActionState state,
    required String? reasonCode,
    required String? currentRoom,
    required String? targetRoom,
    required String label,
    required String? waitDoor,
    required bool arrived,
    required String? currentActivity,
  }) {
    final here = currentRoom ?? '家里';
    final target = targetRoom ?? '目的地';
    if (state == WorldActionState.reserved ||
        state == WorldActionState.pathfinding) {
      return '我现在在$here，打算去$target$label（还没出发）。';
    }
    if (state == WorldActionState.moving) {
      return '我正在去$target$label的路上，现在在$here；还没到，也还没开始。';
    }
    if (state == WorldActionState.waitingAtDoor) {
      final door = waitDoor == null ? '门' : '门($waitDoor)';
      return '我在$door前等着，还没到$target，也还没开始$label。';
    }
    if (state == WorldActionState.aligning) {
      return '我已经到$target了，正在对齐位置，还没开始$label。';
    }
    if (state == WorldActionState.acting && currentActivity != null) {
      return '我现在在$target，正在$label。';
    }
    if (state == WorldActionState.completed) {
      return '我现在在$target，$label已经结束。';
    }
    if (state == WorldActionState.failed) {
      return '我没能完成$label（${reasonCode ?? 'failed'}），现在在$here。';
    }
    if (state == WorldActionState.cancelled) {
      if (reasonCode == 'window_elapsed') {
        return '我现在在$here，这次的$label已经过期，没有开始。';
      }
      return '我现在在$here，$label已取消。';
    }
    if (state == WorldActionState.replaced) {
      return '我取消了去$target$label的计划，现在在$here。';
    }
    return '我现在在$here，正在处理$label${arrived ? '' : '前的准备'}。';
  }

  /// 提交新动作意图/日程变更。
  ///
  /// * 同一居民无活动动作：新建动作（状态 `reserved`；窗口已开始则立即寻路）。
  /// * 同一 `actionId` 且同活动/窗口/首选房间：幂等返回当前快照，不抖动。
  /// * 活动/窗口/目标变化：旧动作 `replaced` 并释放预约；新动作从最后确认节点
  ///   重算；重算次数超过 [maxReplans] 时新动作稳定失败 `replan_limit`。
  Result<WorldActionSnapshot> submit(
    WorldActionRequest request, {
    required DateTime now,
  }) {
    final at = now.toUtc();
    if (request.actionId.isEmpty ||
        request.actionId.length > 128 ||
        request.residentId.isEmpty ||
        request.residentId.length > 64) {
      return err(FailureCode.invalidArgument, 'bad action request');
    }
    if (!request.windowEnd.isAfter(request.windowStart)) {
      return err(FailureCode.invalidArgument, 'bad action window');
    }
    final mapping = activityMappingOf(request.activity);
    if (mapping == null) {
      return err(FailureCode.invalidArgument, 'unknown activity');
    }
    final catalogResult = _resolveCatalog();
    if (catalogResult.isErr) return Err(catalogResult.failureOrNull!);
    final catalog = catalogResult.value;
    final candidates = _resolveCandidates(
      catalog,
      mapping,
      request.preferredRoomId,
    );
    if (candidates == null) {
      return err(FailureCode.notFound, 'activity anchor not found');
    }
    if (candidates.isEmpty) {
      return err(FailureCode.notFound, 'activity anchor not found');
    }

    final existing = _active[request.residentId];
    if (existing != null) {
      if (existing.request.actionId == request.actionId &&
          existing.request.activity == request.activity &&
          existing.request.windowStart.toUtc() == request.windowStart.toUtc() &&
          existing.request.windowEnd.toUtc() == request.windowEnd.toUtc() &&
          existing.request.preferredRoomId == request.preferredRoomId) {
        return Ok(existing.snapshot());
      }
      final nextReplans = existing.replanCount + 1;
      final previousPosition = _positions[request.residentId];
      _replaceActive(existing, at);
      if (nextReplans > maxReplans) {
        final failed = _replanLimitFailure(
          request,
          mapping,
          previousPosition,
          nextReplans,
          at,
        );
        return Ok(failed);
      }
      return _startNew(
        request: request,
        mapping: mapping,
        candidates: candidates,
        catalog: catalog,
        now: at,
        replacedFrom: previousPosition,
        replanBase: nextReplans,
        replacementEvent: true,
        availableFrom: previousPosition,
      );
    }
    return _startNew(
      request: request,
      mapping: mapping,
      candidates: candidates,
      catalog: catalog,
      now: at,
      previousPosition: _positions[request.residentId],
      replanBase: 0,
    );
  }

  /// 取消当前动作（释放预约并保留真实已确认位置）。
  WorldActionSnapshot? cancel(
    String residentId, {
    required DateTime now,
    String reason = 'cancelled',
  }) {
    final action = _active[residentId];
    if (action == null) return _current[residentId];
    _finish(action, WorldActionState.cancelled, now.toUtc(), reason: reason);
    return _current[residentId];
  }

  /// 推进一步（宿主 250ms tick；无墙钟补帧，不因长时间未调用而瞬移）。
  void tick(DateTime now) {
    final at = now.toUtc();
    final catalogResult = _resolveCatalog();
    if (catalogResult.isErr) return;
    final catalog = catalogResult.value;
    for (final action in _active.values.toList(growable: false)) {
      if (action.state.isTerminal) continue;
      final mapping = activityMappingOf(action.request.activity);
      if (mapping == null) continue;
      switch (action.state) {
        case WorldActionState.reserved:
          if (at.isBefore(action.request.windowStart.toUtc())) continue;
          _beginPlan(action, mapping, catalog, now: at, reason: 'window_start');
        case WorldActionState.pathfinding:
          break;
        case WorldActionState.moving:
          _advance(action, mapping, catalog, at);
        case WorldActionState.waitingAtDoor:
          _waitTick(action, mapping, catalog, at);
        case WorldActionState.aligning:
          _alignTick(action, mapping, at);
        case WorldActionState.acting:
          _actTick(action, at);
        case WorldActionState.releasing:
        case WorldActionState.completed:
        case WorldActionState.failed:
        case WorldActionState.cancelled:
        case WorldActionState.replaced:
          break;
      }
    }
  }

  Result<ActivityAnchorCatalog> _resolveCatalog() {
    final cached = _catalog;
    if (cached != null) return Ok(cached);
    final built = ActivityAnchorCatalog.forLayout(
      spaceId: spaceId,
      layout: layout,
    );
    if (built.isErr) return Err(built.failureOrNull!);
    _catalog = built.value;
    return Ok(built.value);
  }

  List<ActivityAnchor>? _resolveCandidates(
    ActivityAnchorCatalog catalog,
    ActivityMapping mapping,
    String? preferredRoomId,
  ) {
    final all = catalog.candidatesFor(mapping.activity);
    if (preferredRoomId != null && preferredRoomId.isNotEmpty) {
      final filtered = all
          .where((anchor) => anchor.roomId == preferredRoomId)
          .toList(growable: false);
      return filtered.isEmpty ? null : filtered;
    }
    return all;
  }

  Result<WorldActionSnapshot> _startNew({
    required WorldActionRequest request,
    required ActivityMapping mapping,
    required List<ActivityAnchor> candidates,
    required ActivityAnchorCatalog catalog,
    required DateTime now,
    _ResidentPosition? replacedFrom,
    _ResidentPosition? previousPosition,
    required int replanBase,
    bool replacementEvent = false,
    _ResidentPosition? availableFrom,
  }) {
    final _ResidentPosition position;
    if (replacedFrom != null) {
      position = _ResidentPosition(
        currentNodeId: replacedFrom.currentNodeId,
        currentRoomId: replacedFrom.currentRoomId,
        x: replacedFrom.x,
        y: replacedFrom.y,
        z: replacedFrom.z,
        yaw: replacedFrom.yaw,
      );
    } else {
      final resolved = _resolveStartPosition(
        request,
        catalog,
        previousPosition: availableFrom ?? previousPosition,
      );
      if (resolved == null) {
        return err(FailureCode.invalidArgument, 'bad start position');
      }
      position = resolved;
    }
    _positions[request.residentId] = position;
    final action = _ActiveAction(
      request: request,
      candidates: candidates,
      currentNodeId: position.currentNodeId,
      currentRoomId: position.currentRoomId,
      x: position.x,
      y: position.y,
      z: position.z,
      replanCount: replanBase,
      reservedAt: now,
    )..yaw = position.yaw;
    action.windowStart = request.windowStart.toUtc();
    action.windowEnd = request.windowEnd.toUtc();
    action.lastTickAt = now;
    _active[request.residentId] = action;
    action.emit(WorldActionEventKind.reserved, now, <String, Object?>{
      'activity': request.activity,
      'windowStart': request.windowStart.toUtc().toIso8601String(),
      'windowEnd': request.windowEnd.toUtc().toIso8601String(),
    });
    if (replacementEvent) {
      action.emit(WorldActionEventKind.replanned, now, <String, Object?>{
        'reason': 'schedule_changed',
        'fromNodeId': position.currentNodeId,
        'activity': request.activity,
      });
    }

    // 窗口已结束：晚入不在有效窗口内——不预约、不移动、不开始动作。
    if (!now.isBefore(request.windowEnd.toUtc())) {
      action.state = WorldActionState.cancelled;
      action.reasonCode = 'window_elapsed';
      action.targetRoomId = mapping.roomId;
      action.emit(WorldActionEventKind.skipped, now, <String, Object?>{
        'reason': 'window_elapsed',
      });
      _active.remove(request.residentId);
      _recordTerminal(request.residentId, action.snapshot());
      return Ok(_current[request.residentId]!);
    }

    // 未到窗口开始：先预约（先到先得，有限回退），到点再寻路。
    if (now.isBefore(request.windowStart.toUtc())) {
      final reserved = _reserveOnly(action, catalog, now);
      if (!reserved) return Ok(_current[request.residentId]!);
      return Ok(action.snapshot());
    }

    _beginPlan(action, mapping, catalog, now: now, reason: 'start');
    return Ok(
      _active[request.residentId]?.snapshot() ??
          _current[request.residentId] ??
          action.snapshot(),
    );
  }

  _ResidentPosition? _resolveStartPosition(
    WorldActionRequest request,
    ActivityAnchorCatalog catalog, {
    _ResidentPosition? previousPosition,
  }) {
    final graph = catalog.structuralGraph;
    String? nodeId;
    String? roomId;
    final explicitNode = request.fromNodeId;
    final explicitRoom = request.fromRoomId;
    if (explicitNode != null) {
      if (graph.graph.node(explicitNode) == null) return null;
      nodeId = explicitNode;
      roomId = catalog.roomOfNode(explicitNode) ??
          (explicitNode == catalog.entryNodeId
              ? catalog.manifest.anchors.entryRoomId
              : null);
    } else if (explicitRoom != null) {
      final roomNode = catalog.nodeForRoom(explicitRoom);
      if (roomNode == null) return null;
      nodeId = roomNode;
      roomId = explicitRoom;
    } else if (previousPosition != null &&
        graph.graph.node(previousPosition.currentNodeId) != null) {
      return _ResidentPosition(
        currentNodeId: previousPosition.currentNodeId,
        currentRoomId: previousPosition.currentRoomId,
        x: previousPosition.x,
        y: previousPosition.y,
        z: previousPosition.z,
        yaw: previousPosition.yaw,
      );
    } else {
      nodeId = catalog.entryNodeId;
      roomId = catalog.manifest.anchors.entryRoomId;
    }
    final node = graph.graph.node(nodeId);
    if (node == null) return null;
    return _ResidentPosition(
      currentNodeId: nodeId,
      currentRoomId: roomId,
      x: node.x,
      y: node.y,
      z: node.z,
    );
  }

  /// 仅预约候选占用点（未到窗口开始）；失败稳定落 failed 并返回 false。
  bool _reserveOnly(
    _ActiveAction action,
    ActivityAnchorCatalog catalog,
    DateTime now,
  ) {
    ActivityAnchor? lastAnchor;
    for (final anchor in action.candidates) {
      lastAnchor = anchor;
      if (_tryReserve(action, anchor, now)) return true;
      action.replanCount = action.replanCount + 1;
      action.emit(WorldActionEventKind.candidateSkipped, now, <String, Object?>{
        'reason': 'target_occupied',
        'roomId': anchor.roomId,
        'anchorId': anchor.id,
      });
    }
    action.targetRoomId = lastAnchor?.roomId ?? action.request.activity;
    _fail(action, now, 'target_occupied', attemptedAnchor: lastAnchor);
    return false;
  }

  bool _tryReserve(_ActiveAction action, ActivityAnchor anchor, DateTime now) {
    if (!occupancy.tryReserve(
      anchor.spotId,
      action.request.residentId,
      action.request.actionId,
    )) {
      return false;
    }
    action.targetRoomId = anchor.roomId;
    action.targetSpotId = anchor.spotId;
    action.reservationHeld = true;
    return true;
  }

  void _releaseReservation(_ActiveAction action) {
    final spot = action.targetSpotId;
    if (action.reservationHeld && spot != null) {
      occupancy.release(spot, action.request.residentId);
    }
    action.reservationHeld = false;
  }

  /// 预约（若尚未持有）→ 寻路；候选按映射顺序，阻塞/被占即释放并尝试下一个，
  /// 全部失败落稳定 failed（`door_locked`/`target_occupied`/`no_route`）。
  void _beginPlan(
    _ActiveAction action,
    ActivityMapping mapping,
    ActivityAnchorCatalog catalog, {
    required DateTime now,
    required String reason,
  }) {
    final planner = ActionRoutePlanner(catalog);
    ActivityAnchor? lastAnchor;
    String? lastReason;
    String? lastDoor;

    for (final anchor in action.candidates) {
      lastAnchor = anchor;
      final alreadyHeld =
          action.reservationHeld && action.targetSpotId == anchor.spotId;
      if (!alreadyHeld) {
        _releaseReservation(action);
        if (!_tryReserve(action, anchor, now)) {
          action.replanCount++;
          action.emit(
            WorldActionEventKind.candidateSkipped,
            now,
            <String, Object?>{
              'reason': 'target_occupied',
              'roomId': anchor.roomId,
              'anchorId': anchor.id,
            },
          );
          lastReason = 'target_occupied';
          lastDoor = null;
          continue;
        }
      }
      action.targetRoomId = anchor.roomId;
      action.targetSpotId = anchor.spotId;
      action.state = WorldActionState.pathfinding;
      action.emit(WorldActionEventKind.pathfinding, now, <String, Object?>{
        'roomId': anchor.roomId,
        'anchorId': anchor.id,
        'fromNodeId': action.currentNodeId,
        if (reason != 'start') 'reason': reason,
      });
      final route = planner.plan(
        fromNodeId:
            action.waitNodeId ?? action.currentNodeId ?? catalog.entryNodeId,
        anchor: anchor,
        doorStatus: doorStatus,
      );
      if (route.isReady || route.isWaitAtDoor) {
        _applyPlan(action, mapping, anchor, route, catalog, now, reason);
        return;
      }
      // 阻断：释放本次尝试的占用，按有限预算继续尝试下一候选。
      _releaseReservation(action);
      action.replanCount++;
      lastReason = route.failureReason ?? 'no_route';
      lastDoor = route.doorId;
      action.emit(WorldActionEventKind.candidateSkipped, now, <String, Object?>{
        'reason': lastReason,
        'roomId': anchor.roomId,
        'anchorId': anchor.id,
        if (route.doorId != null) 'doorId': route.doorId,
      });
    }
    action.targetRoomId = lastAnchor?.roomId ?? mapping.roomId;
    _fail(
      action,
      now,
      lastReason ?? 'no_route',
      blockedDoorId: lastDoor,
      attemptedAnchor: lastAnchor,
    );
  }

  void _applyPlan(
    _ActiveAction action,
    ActivityMapping mapping,
    ActivityAnchor anchor,
    ActionRoutePlan route,
    ActivityAnchorCatalog catalog,
    DateTime now,
    String reason,
  ) {
    if (route.waypointIds.isEmpty) {
      _releaseReservation(action);
      _fail(action, now, 'no_route', attemptedAnchor: anchor);
      return;
    }
    action.targetRoomId = anchor.roomId;
    action.targetSpotId = anchor.spotId;
    action.path = route.waypointIds;
    action.polyline = route.polyline;
    action.nodeDistances = route.nodeDistances;
    action.totalDistance = route.cost;
    action.distance = 0;
    action.waitDoorId = route.isWaitAtDoor ? route.doorId : null;
    action.waitNodeId = route.isWaitAtDoor ? route.waitNodeId : null;
    action.waitPoint = route.isWaitAtDoor ? route.waitPoint : null;
    action.blockedDoorId = route.doorId;
    action.arrivedAt = null;
    action.actingAt = null;
    action.completedAt = null;
    action.releasedAt = null;
    action.actionEndsAt = null;
    action.waitStartedAt = null;
    action.lastTickAt = now;
    final firstNode = catalog.structuralGraph.graph.node(route.waypointIds.first);
    if (firstNode != null) {
      action.currentNodeId = route.waypointIds.first;
      action.x = firstNode.x;
      action.y = firstNode.y;
      action.z = firstNode.z;
      final room = catalog.roomOfNode(route.waypointIds.first);
      if (room != null) action.currentRoomId = room;
    }
    action.currentNodeId = route.waypointIds.first;
    action.updateAt = now;
    action.revision++;

    // 已在对齐点：直接进入对齐（下一步 tick 才进入动作，不提前宣称正在做）。
    if (route.isReady && route.waypointIds.length == 1) {
      action.distance = 0;
      action.x = anchor.position.x;
      action.y = 0;
      action.z = anchor.position.z;
      action.currentNodeId = anchor.alignNodeId;
      action.currentRoomId = anchor.roomId;
      action.yaw = mapping.facingYaw;
      action.motion = PresenceMotion.idle;
      action.state = WorldActionState.aligning;
      action.arrivedAt = now;
      action.blockedDoorId = null;
      action.emit(WorldActionEventKind.aligned, now, <String, Object?>{
        'roomId': anchor.roomId,
        'anchorId': anchor.id,
      });
      _publishPosition(action);
      return;
    }

    action.state = WorldActionState.moving;
    action.departedAt ??= now;
    action.motion = PresenceMotion.walk;
    action.emit(WorldActionEventKind.departed, now, <String, Object?>{
      'fromNodeId': route.waypointIds.first,
      'targetRoomId': anchor.roomId,
      'anchorId': anchor.id,
      if (action.waitDoorId != null) 'waitDoorId': action.waitDoorId,
      if (reason != 'start') 'reason': reason,
    });
    _publishPosition(action);
  }

  void _advance(
    _ActiveAction action,
    ActivityMapping mapping,
    ActivityAnchorCatalog catalog,
    DateTime now,
  ) {
    final last = action.lastTickAt ?? now;
    var elapsedMs = now.difference(last).inMilliseconds;
    if (elapsedMs <= 0) return;
    if (elapsedMs > _tickInterval.inMilliseconds) {
      elapsedMs = _tickInterval.inMilliseconds;
    }
    action.lastTickAt = now;
    final step = _metersPerSecond * elapsedMs / 1000.0;
    if (action.path.isEmpty) {
      _fail(action, now, 'no_route');
      return;
    }
    final nextDistance = math.min(
      action.distance + step,
      action.totalDistance,
    );

    // 先复核本步将穿越的门洞：门已关闭/锁上则绝不穿门，回到本侧节点重算。
    final blocked = _firstBlockedDoorOnStep(action, nextDistance, catalog);
    if (blocked != null) {
      final nearNodeId = action.path[blocked.index - 1];
      final nearNode = catalog.structuralGraph.graph.node(nearNodeId);
      if (nearNode != null) {
        action.currentNodeId = nearNodeId;
        action.x = nearNode.x;
        action.y = nearNode.y;
        action.z = nearNode.z;
        final room = catalog.roomOfNode(nearNodeId);
        if (room != null) action.currentRoomId = room;
        action.distance = _distanceToNode(action, nearNodeId);
        _publishPosition(action);
      }
      action.emit(WorldActionEventKind.replanned, now, <String, Object?>{
        'reason': blocked.status == DoorStatus.locked
            ? 'door_locked'
            : 'door_closed',
        'doorId': blocked.doorId,
        'fromNodeId': action.currentNodeId,
      });
      action.replanCount++;
      if (action.replanCount > maxReplans) {
        _fail(
          action,
          now,
          blocked.status == DoorStatus.locked ? 'door_locked' : 'replan_limit',
          blockedDoorId: blocked.doorId,
        );
        return;
      }
      _beginPlan(action, mapping, catalog, now: now, reason: 'door_state_changed');
      return;
    }

    final sample = _samplePolyline(action.polyline, nextDistance);
    final atEnd = nextDistance >= action.totalDistance - 1e-9;
    final nextNodeId = _nodeAtOrBefore(action, nextDistance);
    final nextRoom = catalog.roomOfNode(nextNodeId);
    action.distance = nextDistance;
    action.x = sample.x;
    action.y = sample.y;
    action.z = sample.z;
    action.currentNodeId = nextNodeId;
    if (nextRoom != null) action.currentRoomId = nextRoom;
    action.motion = PresenceMotion.walk;
    action.updateAt = now;
    action.revision++;
    if (!atEnd) {
      _publishPosition(action);
      return;
    }

    // 到达部分路径终点：门前等待点（在 W3 门洞占用区外，不挡门）。
    if (action.waitDoorId != null) {
      final waitPoint = action.waitPoint;
      final waitNodeId = action.waitNodeId ?? nextNodeId;
      if (waitPoint != null) {
        action.x = waitPoint.x;
        action.y = waitPoint.y;
        action.z = waitPoint.z;
      } else {
        final node = catalog.structuralGraph.graph.node(nextNodeId);
        if (node != null) {
          action.x = node.x;
          action.y = node.y;
          action.z = node.z;
        }
      }
      final room = catalog.roomOfNode(waitNodeId);
      if (room != null) action.currentRoomId = room;
      action.currentNodeId = waitNodeId;
      action.state = WorldActionState.waitingAtDoor;
      action.motion = PresenceMotion.idle;
      action.blockedDoorId = action.waitDoorId;
      action.waitStartedAt = now;
      action.emit(WorldActionEventKind.waitAtDoor, now, <String, Object?>{
        'doorId': action.waitDoorId,
        'waitNodeId': waitNodeId,
        'waitPointId': waitPoint == null ? null : 'outside_door_zone',
        'roomId': action.currentRoomId,
      });
      _publishPosition(action);
      return;
    }

    // 到达对齐点：先对齐（下一 tick 才进入动作）。
    final alignNode = action.path.last;
    final anchor = action.candidates.firstWhere(
      (candidate) => candidate.alignNodeId == alignNode,
      orElse: () => action.candidates.first,
    );
    action.currentNodeId = anchor.alignNodeId;
    action.currentRoomId = anchor.roomId;
    action.x = anchor.position.x;
    action.y = 0;
    action.z = anchor.position.z;
    action.yaw = mapping.facingYaw;
    action.motion = PresenceMotion.idle;
    action.blockedDoorId = null;
    action.state = WorldActionState.aligning;
    action.arrivedAt = now;
    action.emit(WorldActionEventKind.aligned, now, <String, Object?>{
      'roomId': anchor.roomId,
      'anchorId': anchor.id,
    });
    _publishPosition(action);
  }

  void _waitTick(
    _ActiveAction action,
    ActivityMapping mapping,
    ActivityAnchorCatalog catalog,
    DateTime now,
  ) {
    final waitStarted = action.waitStartedAt;
    if (waitStarted != null && now.difference(waitStarted) > maxDoorWait) {
      _fail(
        action,
        now,
        'door_wait_timeout',
        blockedDoorId: action.waitDoorId,
      );
      return;
    }
    final doorId = action.waitDoorId;
    if (doorId == null) {
      _resumeFromWait(action, mapping, catalog, now);
      return;
    }
    final status = doorStatus(doorId);
    if (status == DoorStatus.open) {
      _resumeFromWait(action, mapping, catalog, now);
      return;
    }
    if (status == DoorStatus.locked) {
      action.emit(WorldActionEventKind.replanned, now, <String, Object?>{
        'reason': 'door_locked',
        'doorId': doorId,
        'fromNodeId': action.currentNodeId,
      });
      _beginPlan(action, mapping, catalog, now: now, reason: 'door_locked');
      return;
    }
    // 仍是 closed：原地等待（不穿门、不累计额外移动）。
    action.updateAt = now;
    action.revision++;
  }

  void _resumeFromWait(
    _ActiveAction action,
    ActivityMapping mapping,
    ActivityAnchorCatalog catalog,
    DateTime now,
  ) {
    final anchor = action.candidates.firstWhere(
      (candidate) => candidate.spotId == action.targetSpotId,
      orElse: () => action.candidates.first,
    );
    final crossingNodeId =
        action.waitNodeId ?? action.currentNodeId ?? catalog.entryNodeId;
    final route = ActionRoutePlanner(catalog).plan(
      fromNodeId: crossingNodeId,
      anchor: anchor,
      doorStatus: doorStatus,
    );
    if (!route.isReady && !route.isWaitAtDoor) {
      _beginPlan(action, mapping, catalog, now: now, reason: 'door_blocked');
      return;
    }
    final waitDoorId = action.waitDoorId;
    final startPoint =
        action.waitPoint ??
        ActionRoutePoint(action.x, action.y, action.z);
    action.waitDoorId = route.isWaitAtDoor ? route.doorId : null;
    action.waitNodeId = route.isWaitAtDoor ? route.waitNodeId : null;
    action.waitPoint = route.isWaitAtDoor ? route.waitPoint : null;
    action.blockedDoorId = route.doorId;
    action.waitStartedAt = null;
    action.lastTickAt = now;
    action.updateAt = now;
    action.revision++;
    if (route.isReady && route.waypointIds.length == 1) {
      action.path = route.waypointIds;
      action.polyline = route.polyline;
      action.nodeDistances = route.nodeDistances;
      action.totalDistance = route.cost;
      action.distance = 0;
      action.x = anchor.position.x;
      action.y = 0;
      action.z = anchor.position.z;
      action.currentNodeId = anchor.alignNodeId;
      action.currentRoomId = anchor.roomId;
      action.yaw = mapping.facingYaw;
      action.motion = PresenceMotion.idle;
      action.state = WorldActionState.aligning;
      action.arrivedAt = now;
      action.emit(WorldActionEventKind.resumed, now, <String, Object?>{
        'doorId': waitDoorId,
        'fromNodeId': route.waypointIds.first,
      });
      action.emit(WorldActionEventKind.aligned, now, <String, Object?>{
        'roomId': anchor.roomId,
        'anchorId': anchor.id,
      });
      _publishPosition(action);
      return;
    }
    // 从等待点（占用区外）先走到穿越锚点，再沿新路线继续；不瞬移到 0.6m 锚点。
    final offset = _distance2D(
      startPoint.x,
      startPoint.z,
      route.polyline.first.x,
      route.polyline.first.z,
    );
    action.path = route.waypointIds;
    action.polyline = <ActionRoutePoint>[
      startPoint,
      ...route.polyline,
    ];
    action.nodeDistances = <double>[
      0,
      for (var j = 1; j < route.nodeDistances.length; j++)
        offset + route.nodeDistances[j],
    ];
    action.totalDistance = offset + route.cost;
    action.distance = 0;
    action.x = startPoint.x;
    action.y = startPoint.y;
    action.z = startPoint.z;
    action.currentNodeId = route.waypointIds.first;
    action.state = WorldActionState.moving;
    action.departedAt ??= now;
    action.motion = PresenceMotion.walk;
    action.emit(WorldActionEventKind.resumed, now, <String, Object?>{
      'doorId': waitDoorId,
      'fromNodeId': route.waypointIds.first,
      'targetRoomId': anchor.roomId,
      if (action.waitDoorId != null) 'nextWaitDoorId': action.waitDoorId,
    });
    _publishPosition(action);
  }

  void _alignTick(
    _ActiveAction action,
    ActivityMapping mapping,
    DateTime now,
  ) {
    if (!now.isBefore(action.request.windowEnd.toUtc())) {
      _finish(action, WorldActionState.cancelled, now, reason: 'window_elapsed');
      return;
    }
    action.state = WorldActionState.acting;
    action.actingAt = now;
    action.actionEndsAt = action.request.windowEnd.toUtc();
    action.motion = mapping.motion;
    action.yaw = mapping.facingYaw;
    action.updateAt = now;
    action.emit(WorldActionEventKind.actionStarted, now, <String, Object?>{
      'activity': mapping.activity,
      'action': mapping.action,
      'roomId': action.targetRoomId,
      'anchorId': action.targetSpotId,
      'actionEndsAt': action.actionEndsAt!.toIso8601String(),
    });
    _publishPosition(action);
  }

  void _actTick(_ActiveAction action, DateTime now) {
    final endsAt = action.actionEndsAt ?? action.request.windowEnd.toUtc();
    if (!now.isBefore(endsAt)) {
      _finish(action, WorldActionState.completed, now, reason: 'window_end');
      return;
    }
  }

  void _replaceActive(_ActiveAction action, DateTime now) {
    _releaseReservation(action);
    action.state = WorldActionState.replaced;
    action.reasonCode = 'schedule_changed';
    action.releasedAt = now;
    action.motion = PresenceMotion.idle;
    action.updateAt = now;
    action.emit(WorldActionEventKind.releasing, now, <String, Object?>{
      'reason': 'schedule_changed',
    });
    action.emit(WorldActionEventKind.replaced, now, <String, Object?>{
      'reason': 'schedule_changed',
    });
    final snap = action.snapshot();
    _active.remove(action.request.residentId);
    _recordTerminal(action.request.residentId, snap);
  }

  WorldActionSnapshot _replanLimitFailure(
    WorldActionRequest request,
    ActivityMapping mapping,
    _ResidentPosition? position,
    int replanCount,
    DateTime now,
  ) {
    final fallback = position ??
        _ResidentPosition(
          currentNodeId: 'entry',
          currentRoomId: mapping.roomId,
          x: 0,
          y: 0,
          z: 0,
        );
    final action = _ActiveAction(
      request: request,
      candidates: const <ActivityAnchor>[],
      currentNodeId: fallback.currentNodeId,
      currentRoomId: fallback.currentRoomId,
      x: fallback.x,
      y: fallback.y,
      z: fallback.z,
      replanCount: replanCount,
      reservedAt: now,
    )
      ..state = WorldActionState.failed
      ..reasonCode = 'replan_limit'
      ..targetRoomId = mapping.roomId
      ..updateAt = now;
    action.x = fallback.x;
    action.z = fallback.z;
    action.emit(WorldActionEventKind.failed, now, <String, Object?>{
      'reason': 'replan_limit',
      'replanCount': replanCount,
    });
    final snap = action.snapshot();
    _recordTerminal(request.residentId, snap);
    return snap;
  }

  void _fail(
    _ActiveAction action,
    DateTime now,
    String reason, {
    String? blockedDoorId,
    ActivityAnchor? attemptedAnchor,
  }) {
    action.reasonCode = reason;
    if (blockedDoorId != null) action.blockedDoorId = blockedDoorId;
    if (attemptedAnchor != null) {
      action.targetRoomId = attemptedAnchor.roomId;
      action.targetSpotId = attemptedAnchor.spotId;
    }
    _finish(action, WorldActionState.failed, now, reason: reason);
  }

  void _finish(
    _ActiveAction action,
    WorldActionState terminal,
    DateTime now, {
    String? reason,
  }) {
    if (action.reservationHeld) {
      action.state = WorldActionState.releasing;
      action.emit(WorldActionEventKind.releasing, now, <String, Object?>{
        'reason': ?reason,
      });
    }
    _releaseReservation(action);
    action.releasedAt ??= now;
    action.state = terminal;
    action.reasonCode = reason;
    action.completedAt = terminal == WorldActionState.completed ? now : null;
    action.motion = PresenceMotion.idle;
    action.updateAt = now;
    if (terminal == WorldActionState.completed) {
      action.emit(WorldActionEventKind.completed, now, <String, Object?>{
        'roomId': action.targetRoomId,
      });
    } else if (terminal == WorldActionState.failed) {
      action.emit(WorldActionEventKind.failed, now, <String, Object?>{
        'reason': ?reason,
        if (action.blockedDoorId != null) 'doorId': action.blockedDoorId,
      });
    } else if (terminal == WorldActionState.cancelled) {
      action.emit(WorldActionEventKind.cancelled, now, <String, Object?>{
        'reason': ?reason,
      });
    }
    _publishPosition(action);
    _active.remove(action.request.residentId);
    _recordTerminal(action.request.residentId, action.snapshot());
  }

  void _recordTerminal(String residentId, WorldActionSnapshot snapshot) {
    _current[residentId] = snapshot;
    final list = _history.putIfAbsent(residentId, () => <WorldActionSnapshot>[]);
    list.add(snapshot);
    if (list.length > _maxHistory) {
      list.removeRange(0, list.length - _maxHistory);
    }
  }

  void _publishPosition(_ActiveAction action) {
    _positions[action.request.residentId] = _ResidentPosition(
      currentNodeId: action.currentNodeId ?? action.request.fromRoomId ?? 'entry',
      currentRoomId: action.currentRoomId,
      x: action.x,
      y: action.y,
      z: action.z,
      yaw: action.yaw,
    );
  }

  ({int index, String doorId, DoorStatus status})? _firstBlockedDoorOnStep(
    _ActiveAction action,
    double nextDistance,
    ActivityAnchorCatalog catalog,
  ) {
    if (nextDistance <= action.distance) return null;
    final graph = catalog.structuralGraph;
    for (var i = 1; i < action.path.length; i++) {
      final fromId = action.path[i - 1];
      final toId = action.path[i];
      final doorId = graph.doorOfNode(fromId);
      if (doorId == null || graph.doorOfNode(toId) != doorId) continue;
      final door = graph.manifest.doors[doorId];
      if (door == null || door.isArch) continue;
      final segStart = i - 1 < action.nodeDistances.length
          ? action.nodeDistances[i - 1]
          : 0.0;
      final segEnd = i < action.nodeDistances.length
          ? action.nodeDistances[i]
          : action.totalDistance;
      if (segEnd <= segStart + 1e-9) continue;
      if (nextDistance <= segStart + 1e-9 ||
          action.distance >= segEnd - 1e-9) {
        continue;
      }
      final status = doorStatus(doorId);
      if (status != DoorStatus.open) {
        return (index: i, doorId: doorId, status: status);
      }
    }
    return null;
  }

  double _distanceToNode(_ActiveAction action, String nodeId) {
    final index = action.path.indexOf(nodeId);
    if (index < 0 || index >= action.nodeDistances.length) return 0;
    return action.nodeDistances[index];
  }

  String _nodeAtOrBefore(_ActiveAction action, double distance) {
    if (action.path.isEmpty) return 'entry';
    var candidate = action.path.first;
    for (var i = 0; i < action.path.length; i++) {
      final at = i < action.nodeDistances.length
          ? action.nodeDistances[i]
          : action.totalDistance;
      if (at <= distance + 1e-9) {
        candidate = action.path[i];
      } else {
        break;
      }
    }
    return candidate;
  }

  ({double x, double y, double z}) _samplePolyline(
    List<ActionRoutePoint> polyline,
    double distance,
  ) {
    if (polyline.isEmpty) return (x: 0, y: 0, z: 0);
    if (polyline.length == 1 || distance <= 0) {
      final point = polyline.first;
      return (x: point.x, y: point.y, z: point.z);
    }
    var traversed = 0.0;
    for (var i = 1; i < polyline.length; i++) {
      final from = polyline[i - 1];
      final to = polyline[i];
      final length = _distance2D(from.x, from.z, to.x, to.z);
      if (length <= 0) continue;
      if (distance <= traversed + length + 1e-9) {
        final fraction = ((distance - traversed) / length).clamp(0.0, 1.0);
        return (
          x: from.x + (to.x - from.x) * fraction,
          y: from.y + (to.y - from.y) * fraction,
          z: from.z + (to.z - from.z) * fraction,
        );
      }
      traversed += length;
    }
    final last = polyline.last;
    return (x: last.x, y: last.y, z: last.z);
  }

  double _distance2D(double ax, double az, double bx, double bz) {
    final dx = ax - bx;
    final dz = az - bz;
    return math.sqrt(dx * dx + dz * dz);
  }
}
