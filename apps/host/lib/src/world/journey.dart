import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/world_action_events.dart';
import 'doors.dart';
import 'indoor_graph.dart';
import 'indoor_rules.dart';
import 'journey_store.dart';
import 'layout_store.dart';
import 'pathfinding.dart';
import 'presence.dart';
import 'room_move.dart';

/// Public journey states exposed by the world journey routes.
enum JourneyStatus {
  enRoute('en_route'),
  strolling('strolling'),
  returning('returning'),
  arrived('arrived'),
  denied('denied'),
  timedOut('timed_out'),
  completed('completed');

  const JourneyStatus(this.wire);
  final String wire;
}

/// Host-owned journey metadata. Coordinates and client-supplied timing are never
/// part of this snapshot; clients observe movement through PresenceService.
final class WorldJourney {
  const WorldJourney({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.location,
    required this.status,
    required this.updatedAt,
    this.visitId,
    this.destinationRoomId,
  });

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final VisitLocation location;
  final JourneyStatus status;
  final DateTime updatedAt;
  final String? visitId;

  /// roomMove 的目标房间（v2.1 §9.5）；其他 kind 为 null。
  final String? destinationRoomId;

  Map<String, Object?> toJson() => <String, Object?>{
    'journeyId': journeyId,
    'residentId': residentId,
    'hostOwnerId': hostOwnerId,
    'location': location.wire,
    'status': status.wire,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (visitId != null) 'visitId': visitId,
    if (destinationRoomId != null) 'destinationRoomId': destinationRoomId,
  };
}

enum _JourneyKind { visit, stroll, roomMove }

final class _JourneyState {
  _JourneyState({
    required this.journeyId,
    required this.residentId,
    required this.hostOwnerId,
    required this.homeSpaceId,
    required this.location,
    required this.invitationToken,
    required this.kind,
    required this.path,
    required this.status,
    this.indoor,
    this.deadline,
    this.destinationRoomId,
  }) : totalDistance = _pathDistance(path);

  final String journeyId;
  final String residentId;
  final String hostOwnerId;
  final String homeSpaceId;
  final VisitLocation location;
  final String? invitationToken;
  final _JourneyKind kind;

  /// 当前路径与总长；R3/W3 roomMove 运行中若门被关闭可按当前门状态重算替换。
  List<Waypoint> path;
  double totalDistance;

  /// roomMove 专用：manifest 门洞图（节点→房间/门映射）；其他 kind 为 null。
  /// 重算路径时与 [path] 一同替换为按最新门状态过滤的新图。
  IndoorGraph? indoor;

  /// roomMove 专用超时（室内距离短）；null 用全局默认 2min。
  final Duration? deadline;

  /// roomMove 目标房间；其他 kind 为 null。
  final String? destinationRoomId;

  JourneyStatus status;
  String? visitId;
  DateTime createdAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  DateTime updatedAt = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  double distance = 0;
  int direction = 1;
  bool active = true;
  bool arrivalAttempted = false;
  Duration activeTime = Duration.zero;
  String? failureReason;

  String get kindWire => switch (kind) {
    _JourneyKind.visit => 'visit',
    _JourneyKind.stroll => 'stroll',
    _JourneyKind.roomMove => 'roomMove',
  };

  WorldJourney snapshot() => WorldJourney(
    journeyId: journeyId,
    residentId: residentId,
    hostOwnerId: hostOwnerId,
    location: location,
    status: status,
    updatedAt: updatedAt,
    visitId: visitId,
    destinationRoomId: destinationRoomId,
  );
}

/// Runs server-authoritative movement at 4 Hz over the existing A* result.
///
/// State is intentionally process-local: a host restart loses active journey
/// cursors (the durable presence snapshot remains). There is no wall-clock
/// catch-up. Offline time and timer delays never turn into extra movement.
final class WorldJourneyService implements AiLifeJourneyService {
  WorldJourneyService({
    required this.presence,
    required this.clock,
    SpaceLayoutStore? layouts,
    this.doors,
    this.store,
    this.aiRoomMoveEnabled = true,
    this.aiVisitEnabled = false,
    this.worldActionEventRecorder,
  }) : _layouts = layouts;

  final PresenceService presence;
  final Clock clock;
  final SpaceLayoutStore? _layouts;

  /// R3/W5 行程持久化（可选；null 保持旧的纯内存行为）。
  final JourneyStore? store;
  final WorldActionEventHook? worldActionEventRecorder;

  /// 当前注入的布局存储（只读诊断；生产装配与 WorldModule 共享同一实例）。
  SpaceLayoutStore? get layoutStore => _layouts;

  /// R3/W3 权威门状态（可选）。`WorldModule` 装配时注入共享 [DoorRegistry]；
  /// 非 null 时 roomMove A* 按门状态过滤（关闭的铰链门不可穿越；arch 常开；
  /// 开启的铰链门可穿越）。null = 门状态未知（独立单测/旧装配）→ 铰链门放行，
  /// 保持 W1 行为。
  DoorRegistry? doors;

  /// v2.1 §9.5 配置开关：AI 自家房间移动（默认开，entry 星型图，仅自家）。
  final bool aiRoomMoveEnabled;

  /// v2.1 §9.5 配置开关：AI 串门（**默认关**，一期不接线执行；`AiWorldDecision`
  /// 的 visitIntent 仅解码保留。未来任何串门执行必须先过本开关 + `requestVisit`
  /// 全量好友/邀请/容量/接待判定）。
  final bool aiVisitEnabled;

  static const Duration tickInterval = Duration(milliseconds: 250);
  static const double _metersPerSecond = 4;
  static const Duration _activeDeadline = Duration(minutes: 2);
  static const Duration _roomMoveDeadline = Duration(seconds: 45);

  final Map<String, _JourneyState> _journeys = <String, _JourneyState>{};
  bool _online = true;
  bool _ticking = false;
  int _sequence = 0;

  WorldJourney? current(String residentId) => _journeys[residentId]?.snapshot();

  @override
  bool hasActive(String residentId) => _journeys[residentId]?.active ?? false;

  Future<void> setOnline(bool online) async {
    _online = online;
  }

  /// Starts a visit route. Admission remains deliberately deferred until the
  /// resident reaches the yard/door, where PresenceService applies all rules.
  Future<Result<WorldJourney>> start({
    required String residentId,
    required String hostOwnerId,
    required VisitLocation location,
    required WaypointGraph graph,
    String? invitationToken,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(hostOwnerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad journey id');
    }
    if (hasActive(residentId)) {
      return err(FailureCode.conflict, 'journey already active');
    }
    if (invitationToken != null && invitationToken.isEmpty) {
      return err(FailureCode.invalidArgument, 'bad invitation');
    }
    final from = 'home:$residentId';
    final to = location == VisitLocation.indoor
        ? 'door:$hostOwnerId'
        : 'yard:$hostOwnerId';
    final route = findPath(graph, from: from, to: to);
    if (route.isErr) return Err(route.failureOrNull!);
    final path = _waypoints(graph, route.value.waypointIds);
    if (path == null) {
      return err(FailureCode.invalidArgument, 'invalid journey path');
    }
    if (!_validJourneyPath(path, residentId, hostOwnerId, location)) {
      return err(
        FailureCode.invalidArgument,
        'journey crosses private region before admission',
      );
    }
    final now = clock.now().toUtc();
    final state = _JourneyState(
      journeyId: _newId(),
      residentId: residentId,
      hostOwnerId: hostOwnerId,
      homeSpaceId: residentId,
      location: location,
      invitationToken: invitationToken,
      kind: _JourneyKind.visit,
      path: path,
      status: JourneyStatus.enRoute,
    )..createdAt = now
      ..updatedAt = now;
    return _begin(state);
  }

  /// Starts the deterministic, visit-free neighborhood stroll used by the life
  /// presence bridge. The same active-journey guard protects manual visits.
  @override
  Future<Result<WorldJourney>> startStroll({
    required String residentId,
    required String homeSpaceId,
  }) async {
    try {
      validateId(residentId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad stroll id');
    }
    if (hasActive(residentId)) {
      return err(FailureCode.conflict, 'journey already active');
    }
    final nodes = <Waypoint>[
      Waypoint(
        id: 'home:$residentId',
        spaceId: homeSpaceId,
        x: 0,
        y: 0,
        z: 0.5,
      ),
      Waypoint(id: 'gate:$residentId', spaceId: homeSpaceId, x: 0, y: 0, z: -7),
      Waypoint(
        id: 'street-gate:$residentId',
        spaceId: 'street',
        x: 0,
        y: 0,
        z: 5,
      ),
      Waypoint(
        id: 'street-walk:$residentId',
        spaceId: 'street',
        x: 6,
        y: 0,
        z: 5,
      ),
    ];
    final built = WaypointGraph.build(
      nodes: nodes,
      edges: [
        WaypointEdge('home:$residentId', 'gate:$residentId'),
        WaypointEdge('gate:$residentId', 'street-gate:$residentId'),
        WaypointEdge('street-gate:$residentId', 'street-walk:$residentId'),
      ],
    );
    if (built.isErr) return Err(built.failureOrNull!);
    final route = findPath(
      built.value,
      from: 'home:$residentId',
      to: 'street-walk:$residentId',
    );
    if (route.isErr) return Err(route.failureOrNull!);
    final path = _waypoints(built.value, route.value.waypointIds);
    if (path == null) {
      return err(FailureCode.invalidArgument, 'invalid stroll path');
    }
    final now = clock.now().toUtc();
    final state = _JourneyState(
      journeyId: _newId(),
      residentId: residentId,
      hostOwnerId: homeSpaceId,
      homeSpaceId: homeSpaceId,
      location: VisitLocation.yard,
      invitationToken: null,
      kind: _JourneyKind.stroll,
      path: path,
      status: JourneyStatus.strolling,
    )..createdAt = now
      ..updatedAt = now;
    return _begin(state);
  }

  /// v2.1 §9.5/E6：AI 自家房间内的自主移动（roomMove）。
  ///
  /// 一期仅自家房间（entry 星型图，宿主从持久化布局确定性生成）；串门默认关
  /// （[aiVisitEnabled] 预留，未接线执行）。[activity] 是 `LifeActivity.name`
  /// 字符串（ai 侧传枚举名，本模块不依赖 ai 类型）；[preferredRoomId] 可显式
  /// 指定目标（必须真实存在）。目标无法解析（无亲和房间/显式房间不存在）、
  /// AI 不在自家空间或已在目标房间时返回 `Ok(null)`（不移动、不编造）。
  ///
  /// R3/W3：注入 [doors] 后 A* 只穿越「开启的铰链门 + 常开 arch」；关闭的铰链门
  /// 会切断路径，此时同样返回 `Ok(null)`（不移动、不穿门、不编造替代路径）；
  /// 门打开后再次调用即可成行。门状态由 `WorldModule` 装配的共享权威仓库提供。
  @override
  Future<Result<Object?>> startRoomMove({
    required String residentId,
    required String homeSpaceId,
    required String activity,
    String? preferredRoomId,
  }) async {
    if (!aiRoomMoveEnabled) {
      return err(FailureCode.forbidden, 'ai room move disabled');
    }
    try {
      validateId(residentId, kind: 'resident');
      validateId(homeSpaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad room move id');
    }
    if (hasActive(residentId)) {
      return err(FailureCode.conflict, 'journey already active');
    }
    final layouts = _layouts;
    if (layouts == null) {
      return err(FailureCode.unavailable, 'layout store unavailable');
    }
    final layout = await layouts.get(homeSpaceId);
    if (layout.isErr) return Err(layout.failureOrNull!);
    final targetRoom = resolveRoomForActivity(
      activity,
      layout.value.rooms,
      preferredRoomId: preferredRoomId,
    );
    if (targetRoom == null) return const Ok(null);
    final graphResult = buildIndoorGraph(
      spaceId: homeSpaceId,
      layout: layout.value,
      doorOpen: _doorOpenFor(homeSpaceId),
    );
    if (graphResult.isErr) {
      // legacy/过期 manifest 布局：不按旧房序或中文名猜路径，保持不移动。
      return const Ok(null);
    }
    final indoor = graphResult.value;
    final current = await presence.record(residentId);
    if (current.isErr) return Err(current.failureOrNull!);
    if (current.value.spaceId != homeSpaceId) {
      // 不在自家空间（散步/拜访中）时不做房间移动；由调用方的生活状态决定去向。
      return const Ok(null);
    }
    final rawCell = current.value.cellId;
    final originRoom =
        rawCell != null && indoor.manifest.rooms.containsKey(rawCell) ? rawCell : null;
    if (originRoom == targetRoom) return const Ok(null);
    final fromNode = originRoom != null ? indoor.roomNode(originRoom) : indoor.entryId;
    final toNode = indoor.roomNode(targetRoom);
    final route = findPath(indoor.graph, from: fromNode, to: toNode);
    if (route.isErr) {
      // R3/W3：关闭的铰链门切断路径时不移动（不是错误状态，也不绕路/穿门）。
      return const Ok(null);
    }
    final path = _waypoints(indoor.graph, route.value.waypointIds);
    if (path == null) {
      return err(FailureCode.invalidArgument, 'invalid room move path');
    }
    final now = clock.now().toUtc();
    final state = _JourneyState(
      journeyId: _newId(),
      residentId: residentId,
      hostOwnerId: homeSpaceId,
      homeSpaceId: homeSpaceId,
      location: VisitLocation.indoor,
      invitationToken: null,
      kind: _JourneyKind.roomMove,
      path: path,
      status: JourneyStatus.enRoute,
      indoor: indoor,
      deadline: _roomMoveDeadline,
      destinationRoomId: targetRoom,
    )..createdAt = now
      ..updatedAt = now;
    return _begin(state);
  }

  /// roomMove 门可通行性：未注入门仓库 → null（未知，铰链门放行）；注入后
  /// 仅 `open` 的铰链门放行（arch 由 `buildIndoorGraph` 直接放行）。
  bool Function(String doorId)? _doorOpenFor(String spaceId) {
    final registry = doors;
    if (registry == null) return null;
    return (doorId) =>
        registry.read(spaceId: spaceId, doorId: doorId).status ==
        DoorStatus.open;
  }

  Future<Result<WorldJourney>> _begin(_JourneyState state) async {
    // Publish the active marker before the first await so concurrent starts for
    // one resident cannot both pass the duplicate guard.
    _journeys[state.residentId] = state;
    final registered = await presence.registerResident(
      residentId: state.residentId,
      homeSpaceId: state.homeSpaceId,
    );
    if (registered.isErr) {
      _journeys.remove(state.residentId);
      return Err(registered.failureOrNull!);
    }
    final start = state.path.first;
    final isRoomMove = state.kind == _JourneyKind.roomMove;
    final moved = await presence.move(
      residentId: state.residentId,
      spaceId: isRoomMove ? state.homeSpaceId : start.spaceId,
      position: Position(start.x, start.y, start.z),
      motion: isRoomMove || state.kind == _JourneyKind.stroll
          ? PresenceMotion.walk
          : PresenceMotion.idle,
      location: isRoomMove ? VisitLocation.indoor : null,
      cellId: isRoomMove ? state.indoor?.roomOfNode(start.id) : null,
    );
    if (moved.isErr) {
      _journeys.remove(state.residentId);
      return Err(moved.failureOrNull!);
    }
    await _persist(state);
    await _recordJourney(state, WorldActionEvidenceState.planned);
    await _recordJourney(state, WorldActionEvidenceState.inProgress);
    return Ok(state.snapshot());
  }

  /// Advances every active route by at most one 250 ms step. Calls are
  /// non-reentrant because WorldModule owns one timer and awaits an in-flight
  /// tick before scheduling another.
  Future<void> tick() async {
    if (!_online || _ticking) return;
    _ticking = true;
    try {
      final active = _journeys.values.where((state) => state.active).toList();
      for (final state in active) {
        state.activeTime += tickInterval;
        final deadline = state.deadline ?? _activeDeadline;
        if (state.direction == 1 && state.activeTime > deadline) {
          try {
            await presence.recordJourneyTimeout(
              residentId: state.residentId,
              hostOwnerId: state.hostOwnerId,
            );
          } catch (_) {
            // Do not move home silently: retry the required event next tick.
            continue;
          }
          if (state.kind == _JourneyKind.roomMove) {
            // 自家室内超时：AI 已在自家，“返回自家”语义不适用；停在当前位置并记
            // 事件（不静默），不做原路返回以免造成 cellId 悬空。
            state.status = JourneyStatus.timedOut;
            state.active = false;
            state.failureReason = 'timed_out';
            state.updatedAt = clock.now().toUtc();
            await _persist(state);
            await _recordJourney(
              state,
              WorldActionEvidenceState.failed,
              reason: 'timed_out',
            );
            continue;
          }
          state.direction = -1;
          state.status = state.kind == _JourneyKind.stroll
              ? JourneyStatus.returning
              : JourneyStatus.timedOut;
          state.failureReason = 'timed_out';
          state.updatedAt = clock.now().toUtc();
          await _persist(state);
          await _recordJourney(
            state,
            WorldActionEvidenceState.failed,
            reason: 'timed_out',
          );
          continue;
        }
        await _advance(state);
      }
    } finally {
      _ticking = false;
    }
  }

  Future<void> _advance(_JourneyState state) async {
    final step = _metersPerSecond * tickInterval.inMilliseconds / 1000;
    final isRoomMove = state.kind == _JourneyKind.roomMove;
    var nextDistance = (state.distance + step * state.direction)
        .clamp(0.0, state.totalDistance)
        .toDouble();
    // R3/W3：roomMove 运行时按当前权威门状态复核本步将穿越的门洞。门在行程
    // 开始后被关闭时先尝试按最新门状态重算路径；没有替代路径则停在关着的门
    // 前（不穿门；仍受既有 deadline 超时兜底），绝不经由已关闭的铰链门。
    if (isRoomMove &&
        state.direction == 1 &&
        doors != null &&
        state.indoor != null) {
      final blocked = _firstBlockedDoorOnStep(state, nextDistance);
      if (blocked != null) {
        final replanned = await _replanRoomMove(state);
        if (!replanned) {
          // 无替代路径：停止本次 roomMove（停在关闭的门前、不穿门），记
          // `walk.denied` 审计；后续由生活心跳/调用方按新门状态重新发起。
          await _stopRoomMoveForClosedDoor(state);
          return;
        }
        nextDistance = (state.distance + step)
            .clamp(0.0, state.totalDistance)
            .toDouble();
      }
    }
    final sample = _sample(state.path, nextDistance);
    final atEnd = state.direction == 1
        ? nextDistance >= state.totalDistance - 1e-9
        : nextDistance <= 1e-9;
    final movingHome = state.direction == -1;
    // roomMove 全程在自家室内：presence 写 homeSpaceId（节点是 home-local 临时
    // 框架），并显式标记 indoor + 当前房间（entry 节点无房间 → null 保留原值）。
    final moved = await presence.move(
      residentId: state.residentId,
      spaceId: isRoomMove ? state.homeSpaceId : sample.waypoint.spaceId,
      position: Position(sample.x, sample.y, sample.z),
      motion: atEnd && (movingHome || isRoomMove)
          ? PresenceMotion.idle
          : PresenceMotion.walk,
      location: isRoomMove ? VisitLocation.indoor : null,
      cellId: isRoomMove ? state.indoor?.roomOfNode(sample.waypoint.id) : null,
    );
    if (moved.isErr) {
      // In particular, an unavailable presence service freezes both the cursor
      // and the public timestamp instead of accumulating missed movement.
      return;
    }
    state.distance = nextDistance;
    state.updatedAt = clock.now().toUtc();
    if (!atEnd) {
      await _persist(state);
      return;
    }

    if (movingHome) {
      state.active = false;
      if (state.kind == _JourneyKind.stroll) {
        state.status = JourneyStatus.completed;
      }
      await _persist(state);
      if (state.kind == _JourneyKind.stroll && state.failureReason == null) {
        await _recordJourney(state, WorldActionEvidenceState.completed);
      }
      return;
    }
    if (state.kind == _JourneyKind.roomMove) {
      // 到达目标房间：completed 并停止（不触发拜访；自家房间移动与拜访无关）。
      state.status = JourneyStatus.completed;
      state.active = false;
      await _persist(state);
      final confirmed = await presence.record(state.residentId);
      final arrived = confirmed.isOk &&
          confirmed.value.spaceId == state.homeSpaceId &&
          confirmed.value.location == VisitLocation.indoor &&
          confirmed.value.cellId == state.destinationRoomId;
      await _recordJourney(
        state,
        arrived
            ? WorldActionEvidenceState.completed
            : WorldActionEvidenceState.resultUnknown,
        reason: arrived ? null : 'arrival_unconfirmed',
        actualRoomId: arrived ? state.destinationRoomId : null,
      );
      return;
    }
    if (state.kind == _JourneyKind.stroll) {
      state.direction = -1;
      state.status = JourneyStatus.returning;
      await _persist(state);
      return;
    }
    if (state.arrivalAttempted) return;
    state.arrivalAttempted = true;
    Result<VisitSession> visit;
    try {
      visit = await presence.requestVisit(
        visitorId: state.residentId,
        hostOwnerId: state.hostOwnerId,
        location: state.location,
        invitationToken: state.invitationToken,
      );
    } catch (_) {
      visit = err(FailureCode.unavailable, 'visit unavailable');
    }
    state.updatedAt = clock.now().toUtc();
    if (visit.isOk) {
      state.visitId = visit.value.visitId;
      state.status = JourneyStatus.arrived;
      state.active = false;
    } else {
      // Keep the denied state visible while walking the same path backwards.
      state.status = JourneyStatus.denied;
      state.direction = -1;
      state.failureReason = 'visit_denied';
    }
    await _persist(state);
    await _recordJourney(
      state,
      visit.isOk
          ? WorldActionEvidenceState.completed
          : WorldActionEvidenceState.failed,
      reason: visit.isOk ? null : 'visit_denied',
    );
  }

  /// 运行中的 roomMove 因前方门被关闭且无替代路径：停在当前位置并终止行程
  ///（status=denied，写固定原因码 `door_closed` 的 walk.denied 审计，不静默）。
  Future<void> _stopRoomMoveForClosedDoor(_JourneyState state) async {
    state.active = false;
    state.status = JourneyStatus.denied;
    state.failureReason = 'door_closed';
    state.updatedAt = clock.now().toUtc();
    try {
      await presence.recordWalkDenied(
        residentId: state.residentId,
        spaceId: state.homeSpaceId,
        reason: 'door_closed',
      );
    } catch (_) {
      // 审计失败不恢复行程：绝不因日志问题穿门。
    }
    await _persist(state);
    await _recordJourney(
      state,
      WorldActionEvidenceState.failed,
      reason: 'door_closed',
    );
  }

  /// 本步 [state.distance, nextDistance] 将穿越的铰链门若当前不可通行，返回其
  /// doorId；否则 null。只检测同一门洞两侧锚点之间的穿越边
  ///（`door:<id>:A` ↔ `door:<id>:B`），arch 永远放行。
  String? _firstBlockedDoorOnStep(_JourneyState state, double nextDistance) {
    final indoor = state.indoor;
    if (indoor == null || nextDistance <= state.distance) return null;
    final path = state.path;
    var traversed = 0.0;
    for (var i = 1; i < path.length; i++) {
      final from = path[i - 1];
      final to = path[i];
      final length = _segmentLength(from, to);
      final segStart = traversed;
      final segEnd = traversed + length;
      traversed = segEnd;
      if (length <= 0) continue;
      // 只有同门洞两侧锚点之间的边才真正穿越门洞。
      final doorId = indoor.doorOfNode(from.id);
      if (doorId == null || indoor.doorOfNode(to.id) != doorId) continue;
      final door = indoor.manifest.doors[doorId];
      if (door == null || door.isArch) continue;
      // 本步区间与门洞穿越段有重叠（到达对侧节点即算穿越）。
      if (nextDistance <= segStart + 1e-9 || state.distance >= segEnd - 1e-9) {
        continue;
      }
      if (!indoorDoorPassable(doors, state.homeSpaceId, doorId)) {
        return doorId;
      }
    }
    return null;
  }

  /// 按当前权威门状态重算 roomMove 路径：从当前位置身后（或所在）节点出发，
  /// 用重新过滤的 indoor 图 A* 到目标房间。成功则替换 state 的 path/totalDistance/
  /// indoor 并把游标归零到新路径起点；无替代路径/缺布局返回 false（调用方停在
  /// 原地等待重试/超时，不穿门）。
  Future<bool> _replanRoomMove(_JourneyState state) async {
    final destination = state.destinationRoomId;
    final layouts = _layouts;
    if (destination == null || layouts == null || state.indoor == null) {
      return false;
    }
    try {
      final layout = await layouts.get(state.homeSpaceId);
      if (layout.isErr) return false;
      final built = buildIndoorGraph(
        spaceId: state.homeSpaceId,
        layout: layout.value,
        doorOpen: _doorOpenFor(state.homeSpaceId),
      );
      if (built.isErr) return false;
      final graph = built.value;
      final behind = _nodeAtOrBefore(state, state.distance);
      if (behind == null || graph.graph.node(behind) == null) return false;
      final route = findPath(
        graph.graph,
        from: behind,
        to: graph.roomNode(destination),
      );
      if (route.isErr) return false;
      final path = _waypoints(graph.graph, route.value.waypointIds);
      if (path == null || path.isEmpty) return false;
      state.path = path;
      state.totalDistance = _pathDistance(path);
      state.indoor = graph;
      state.distance = 0;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 旧路径上累计距离 ≤ [distance] 的最后一个节点 id（即「身后」节点；若在
  /// 两节点之间则取前一个节点，保证重算路径起点不在已关闭门洞的另一侧）。
  String? _nodeAtOrBefore(_JourneyState state, double distance) {
    final path = state.path;
    if (path.isEmpty) return null;
    var traversed = 0.0;
    var candidate = path.first.id;
    for (var i = 1; i < path.length; i++) {
      final length = _segmentLength(path[i - 1], path[i]);
      if (traversed + length <= distance + 1e-9) {
        traversed += length;
        candidate = path[i].id;
      } else {
        break;
      }
    }
    return candidate;
  }

  String _newId() =>
      'journey_${clock.now().toUtc().microsecondsSinceEpoch}_${++_sequence}';

  /// R3/W5 撤权：取消某访客待入室/进行中的 visit 行程（撤邀/拉黑/请出立即阻断）。
  Future<int> cancelVisitJourneys({
    required String residentId,
    required String hostOwnerId,
    required String reason,
  }) async {
    var cancelled = 0;
    for (final state in _journeys.values.toList(growable: false)) {
      if (!state.active ||
          state.kind != _JourneyKind.visit ||
          state.residentId != residentId ||
          state.hostOwnerId != hostOwnerId) {
        continue;
      }
      state.active = false;
      state.status = JourneyStatus.denied;
      state.failureReason = reason;
      state.updatedAt = clock.now().toUtc();
      await _persist(state);
      await _recordJourney(
        state,
        WorldActionEvidenceState.failed,
        reason: reason,
      );
      cancelled += 1;
    }
    return cancelled;
  }

  Future<void> _recordJourney(
    _JourneyState state,
    String evidenceState, {
    String? reason,
    String? actualRoomId,
  }) async {
    final recorder = worldActionEventRecorder;
    if (recorder == null) return;
    await recorder(
      WorldActionEvidenceEvent.journey(
        journeyId: state.journeyId,
        actorId: state.residentId,
        state: evidenceState,
        occurredAt: state.updatedAt,
        payload: <String, Object?>{
          'journeyKind': state.kindWire,
          'targetRoomId': ?state.destinationRoomId,
          'reason': ?reason,
          'actualRoomId': ?actualRoomId,
        },
      ),
    );
  }

  /// R3/W5：把当前行程状态写入 `world_journeys`（可选；写失败不影响内存行程推进，
  /// 重启恢复以进程内最终状态为准，审计/恢复兜底由 `WorldRecoveryService` 完成）。
  Future<void> _persist(_JourneyState state) async {
    final sink = store;
    if (sink == null) return;
    try {
      final pathJson = jsonEncode(<Map<String, Object?>>[
        for (final point in state.path)
          <String, Object?>{
            'id': point.id,
            'spaceId': point.spaceId,
            'x': point.x,
            'y': point.y,
            'z': point.z,
          },
      ]);
      final endedAt = state.active ? null : clock.now().toUtc();
      await sink.save(
        JourneyRecord(
          journeyId: state.journeyId,
          residentId: state.residentId,
          hostOwnerId: state.hostOwnerId,
          homeSpaceId: state.homeSpaceId,
          kind: state.kindWire,
          location: state.location.wire,
          status: state.status.wire,
          destinationRoomId: state.destinationRoomId,
          visitId: state.visitId,
          active: state.active,
          distance: state.distance,
          direction: state.direction,
          activeMs: state.activeTime.inMilliseconds,
          checkpointId: _nodeAtOrBefore(state, state.distance),
          pathJson: pathJson,
          createdAt: state.createdAt,
          updatedAt: state.updatedAt,
          endedAt: endedAt,
        ),
      );
    } catch (_) {
      // 行程持久化是恢复取证/诊断；写失败不得阻塞移动或改变内存行为。
    }
  }
}

/// Strict decoder for the client-exported graph. Only route endpoints belonging
/// to the authenticated resident/requested host and namespaced street waypoints
/// are accepted; arbitrary object IDs and client timing controls are rejected.
Result<WaypointGraph> decodeJourneyGraph(
  Object? raw, {
  required String residentId,
  required String hostOwnerId,
  required VisitLocation location,
}) {
  if (raw is! Map) return err(FailureCode.invalidArgument, 'bad graph');
  if (raw.keys.any((key) => key is! String)) {
    return err(FailureCode.invalidArgument, 'bad graph');
  }
  final graph = raw.cast<String, Object?>();
  if (graph.keys.toSet().difference(const {'nodes', 'edges'}).isNotEmpty) {
    return err(FailureCode.invalidArgument, 'bad graph fields');
  }
  final rawNodes = graph['nodes'];
  final rawEdges = graph['edges'];
  if (rawNodes is! List || rawEdges is! List) {
    return err(FailureCode.invalidArgument, 'bad graph collections');
  }
  if (rawNodes.isEmpty || rawNodes.length > 96 || rawEdges.length > 384) {
    return err(FailureCode.invalidArgument, 'graph bounds exceeded');
  }
  final nodes = <Waypoint>[];
  for (final entry in rawNodes) {
    if (entry is! Map || entry.keys.any((key) => key is! String)) {
      return err(FailureCode.invalidArgument, 'bad waypoint');
    }
    final node = entry.cast<String, Object?>();
    if (node.keys.toSet().difference(const {
      'id',
      'spaceId',
      'x',
      'y',
      'z',
    }).isNotEmpty) {
      return err(FailureCode.invalidArgument, 'bad waypoint fields');
    }
    final id = node['id'];
    final spaceId = node['spaceId'];
    final x = node['x'];
    final y = node['y'];
    final z = node['z'];
    if (id is! String ||
        !_expectedNodeId(id, residentId, hostOwnerId) ||
        spaceId is! String ||
        x is! num ||
        y is! num ||
        z is! num ||
        !x.isFinite ||
        !y.isFinite ||
        !z.isFinite) {
      return err(FailureCode.invalidArgument, 'bad waypoint');
    }
    if (!_expectedNodeSpace(id, spaceId, residentId, hostOwnerId)) {
      return err(FailureCode.invalidArgument, 'waypoint space mismatch');
    }
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad waypoint space');
    }
    nodes.add(
      Waypoint(
        id: id,
        spaceId: spaceId,
        x: x.toDouble(),
        y: y.toDouble(),
        z: z.toDouble(),
      ),
    );
  }
  final edges = <WaypointEdge>[];
  for (final entry in rawEdges) {
    if (entry is! Map || entry.keys.any((key) => key is! String)) {
      return err(FailureCode.invalidArgument, 'bad edge');
    }
    final edge = entry.cast<String, Object?>();
    if (edge.keys.toSet().difference(const {
      'from',
      'to',
      'bidirectional',
    }).isNotEmpty) {
      return err(FailureCode.invalidArgument, 'bad edge fields');
    }
    final from = edge['from'];
    final to = edge['to'];
    final bidirectional = edge['bidirectional'];
    if (from is! String ||
        to is! String ||
        (bidirectional != null && bidirectional is! bool)) {
      return err(FailureCode.invalidArgument, 'bad edge');
    }
    edges.add(
      WaypointEdge(from, to, bidirectional: bidirectional as bool? ?? true),
    );
  }
  final built = WaypointGraph.build(nodes: nodes, edges: edges);
  if (built.isErr) return built;
  final destination = location == VisitLocation.indoor
      ? 'door:$hostOwnerId'
      : 'yard:$hostOwnerId';
  if (built.value.node('home:$residentId') == null ||
      built.value.node(destination) == null) {
    return err(FailureCode.invalidArgument, 'journey endpoints missing');
  }
  return built;
}

bool _expectedNodeId(String id, String residentId, String hostOwnerId) {
  if (id.length > 64) return false;
  final endpoints = <String>{
    'home:$residentId',
    'gate:$residentId',
    'home:$hostOwnerId',
    'gate:$hostOwnerId',
    'yard:$hostOwnerId',
    'door:$hostOwnerId',
  };
  if (endpoints.contains(id)) return true;
  return RegExp(
    r'^street(?:$|(?::[A-Za-z0-9_-]+)$|(?:-[A-Za-z0-9_-]+)(?::[A-Za-z0-9_-]+)?$)',
  ).hasMatch(id);
}

bool _expectedNodeSpace(
  String id,
  String spaceId,
  String residentId,
  String hostOwnerId,
) {
  final isStreet = RegExp(
    r'^street(?:$|(?::[A-Za-z0-9_-]+)$|(?:-[A-Za-z0-9_-]+)(?::[A-Za-z0-9_-]+)?$)',
  ).hasMatch(id);
  if (isStreet) return spaceId == 'street';
  if (id == 'home:$residentId' || id == 'gate:$residentId') {
    return spaceId == residentId;
  }
  return spaceId == hostOwnerId;
}

/// Presence may cross the host's gate before admission. The yard is allowed for
/// a yard arrival or as the approach to an invited door, but home/door may only
/// be the final destination of their authorized journey type. A self-ID start
/// remains valid long enough for the ordinary policy to reject a self-visit.
bool _validJourneyPath(
  List<Waypoint> path,
  String residentId,
  String hostOwnerId,
  VisitLocation location,
) {
  for (var i = 0; i < path.length; i++) {
    final waypoint = path[i];
    if (waypoint.spaceId != hostOwnerId) continue;
    if (i == 0 &&
        residentId == hostOwnerId &&
        waypoint.id == 'home:$residentId') {
      continue;
    }
    if (waypoint.id == 'gate:$hostOwnerId') continue;
    final isDestination = i == path.length - 1;
    if (waypoint.id == 'yard:$hostOwnerId' &&
        (location == VisitLocation.indoor || isDestination)) {
      continue;
    }
    if (waypoint.id == 'door:$hostOwnerId' &&
        location == VisitLocation.indoor &&
        isDestination) {
      continue;
    }
    return false;
  }
  return true;
}

List<Waypoint>? _waypoints(WaypointGraph graph, List<String> ids) {
  final result = <Waypoint>[];
  for (final id in ids) {
    final node = graph.node(id);
    if (node == null) return null;
    result.add(node);
  }
  return List<Waypoint>.unmodifiable(result);
}

bool _isGateHandoff(Waypoint from, Waypoint to) {
  if (from.spaceId == to.spaceId) return false;
  final gate = from.id.startsWith('gate:') ? from : null;
  final streetGate = to.id.startsWith('street-gate:') ? to : null;
  if (gate == null || streetGate == null) {
    final reverseGate = to.id.startsWith('gate:') ? to : null;
    final reverseStreetGate = from.id.startsWith('street-gate:') ? from : null;
    if (reverseGate == null || reverseStreetGate == null) return false;
    return _matchingGates(reverseGate, reverseStreetGate);
  }
  return _matchingGates(gate, streetGate);
}

bool _matchingGates(Waypoint gate, Waypoint streetGate) =>
    gate.id == 'gate:${gate.spaceId}' &&
    streetGate.spaceId == 'street' &&
    streetGate.id == 'street-gate:${gate.spaceId}';

double _segmentLength(Waypoint from, Waypoint to) {
  // Matching gate names denote the same physical point in two frames. Other
  // legacy cross-space edges keep their timing, but _sample never mixes them.
  if (_isGateHandoff(from, to)) return 0;
  return from.distanceTo(to);
}

double _pathDistance(List<Waypoint> path) {
  var total = 0.0;
  for (var i = 1; i < path.length; i++) {
    total += _segmentLength(path[i - 1], path[i]);
  }
  return total;
}

({Waypoint waypoint, double x, double y, double z}) _sample(
  List<Waypoint> path,
  double distance,
) {
  if (path.length == 1 || distance <= 0) {
    final point = path.first;
    return (waypoint: point, x: point.x, y: point.y, z: point.z);
  }
  var traversed = 0.0;
  for (var i = 1; i < path.length; i++) {
    final from = path[i - 1];
    final to = path[i];
    final length = _segmentLength(from, to);
    if (length == 0) continue;
    if (distance <= traversed + length + 1e-9) {
      final fraction = ((distance - traversed) / length).clamp(0.0, 1.0);
      final point = fraction >= 1 ? to : from;
      if (from.spaceId != to.spaceId) {
        // A gate handoff is one physical point expressed in two frames. Never
        // numerically interpolate those coordinates; the renderer converts
        // each endpoint to the common street frame and sees no excursion.
        return (waypoint: point, x: point.x, y: point.y, z: point.z);
      }
      return (
        waypoint: point,
        x: from.x + (to.x - from.x) * fraction,
        y: from.y + (to.y - from.y) * fraction,
        z: from.z + (to.z - from.z) * fraction,
      );
    }
    traversed += length;
  }
  final point = path.last;
  return (waypoint: point, x: point.x, y: point.y, z: point.z);
}
