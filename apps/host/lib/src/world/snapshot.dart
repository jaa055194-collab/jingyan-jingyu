/// v2.1 §9.5/E6 世界快照实现（world 模块）：纯确定性构建器 + 服务实现。
///
/// DTO/端口在中立层 `apps/host/lib/world_snapshot_port.dart`（ai 只依赖它）；
/// 本文件在 world 模块内，可安全 import world 类型（presence/layout/journey）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../../world_snapshot_port.dart';
import 'action_machine.dart';
import 'action_service.dart';
import 'interior_manifest.dart';
import 'journey.dart';
import 'layout_store.dart';
import 'presence.dart';

/// 单户同时访客上限（FR-37，与 presence 常量一致）。
const int worldSnapshotVisitCapacity = 4;

/// journey 只读快照子集（避免 ai 依赖 journey 实现文件）。
class WorldJourneySnapshot {
  const WorldJourneySnapshot({required this.status, this.destinationRoomId});
  final String status;
  final String? destinationRoomId;
}

/// 纯构建器输入。
class WorldSnapshotInput {
  const WorldSnapshotInput({
    required this.selfRecord,
    required this.layout,
    required this.occupants,
    required this.visits,
    required this.asOf,
    this.activity,
    this.journey,
    this.intent,
    this.action,
    this.selfRoomId,
    this.lastTimeInRoom,
    this.roles = const <String, String>{},
    this.onlineApproximateResidents = const <String>{},
  });

  final PresenceRecord selfRecord;
  final SpaceLayout layout;
  final List<PresenceRecord> occupants;
  final List<VisitSession> visits;
  final DateTime asOf;
  final String? activity;
  final WorldJourneySnapshot? journey;
  final Map<String, Object?>? intent;
  final WorldSnapshotAction? action;
  final String? selfRoomId;
  final String? lastTimeInRoom;
  final Map<String, String> roles;
  final Set<String> onlineApproximateResidents;
}

/// 把 world 动作事实投影为中立快照 DTO（同源字段，不重复解释）。
WorldSnapshotAction worldSnapshotActionFromFact(WorldActionFact fact) =>
    WorldSnapshotAction(
      actionId: fact.actionId,
      state: fact.state,
      phase: fact.phase,
      currentRoomId: fact.currentRoomId,
      targetRoomId: fact.targetRoomId,
      plannedActivity: fact.plannedActivity,
      currentActivity: fact.currentActivity,
      arrived: fact.arrived,
      performing: fact.performing,
      redacted: fact.redacted,
      publicLabel: fact.publicLabel,
      evidence: fact.evidence,
      statement: fact.statement,
    );

/// 从纯输入确定性构建有界快照（房间/家具/在场者/未知项上限；家具截断聚合）。
WorldSnapshot buildWorldSnapshot(WorldSnapshotInput input) {
  final rooms = <WorldSnapshotRoom>[];
  final unknown = <Map<String, Object?>>[];
  var truncatedFurnitureTotal = 0;
  for (final room in input.layout.rooms.take(WorldSnapshotLimits.maxRooms)) {
    final furniture = room.furniture
        .take(WorldSnapshotLimits.maxFurniturePerRoom)
        .map((item) => WorldSnapshotFurniture(
              itemId: item.itemId,
              assetId: item.assetId,
            ))
        .toList(growable: false);
    final truncated = room.furniture.length - furniture.length;
    if (truncated > 0) truncatedFurnitureTotal += truncated;
    rooms.add(WorldSnapshotRoom(
      roomId: room.roomId,
      name: room.name,
      furniture: furniture,
      truncatedFurniture: truncated > 0 ? truncated : 0,
    ));
  }
  if (input.layout.rooms.length > WorldSnapshotLimits.maxRooms) {
    unknown.add({'field': 'home.rooms', 'reason': 'truncated_by_limit'});
  }
  if (input.layout.rooms.isEmpty) {
    unknown.add({'field': 'home.rooms', 'reason': 'layout_empty'});
  }
  if (truncatedFurnitureTotal > 0) {
    unknown.add({
      'field': 'home.rooms[].furniture',
      'reason': 'truncated_by_limit',
      'count': truncatedFurnitureTotal,
    });
  }
  if (rooms.any((room) => room.furniture.isNotEmpty)) {
    unknown.add({
      'field': 'home.rooms[].furniture',
      'reason': 'asset_semantics_missing',
    });
  }

  final ranked = List<PresenceRecord>.of(input.occupants);
  ranked.sort((a, b) {
    int rank(PresenceRecord record) {
      if (record.residentId == input.selfRecord.residentId) return 0;
      final role = input.roles[record.residentId];
      if (role == 'owner') return 1;
      if (role == 'visitor' || role == 'friend_visitor') return 2;
      return 3;
    }

    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    return a.residentId.compareTo(b.residentId);
  });
  final occupants = <WorldSnapshotOccupant>[];
  for (final record in ranked.take(WorldSnapshotLimits.maxOccupants)) {
    final role = input.roles[record.residentId] ??
        (record.residentId == input.selfRecord.residentId ? 'owner' : 'other');
    occupants.add(WorldSnapshotOccupant(
      residentId: record.residentId,
      role: role,
      motion: record.motion.wire,
      roomId: record.cellId,
      status: record.status,
      onlineApproximate:
          input.onlineApproximateResidents.contains(record.residentId),
    ));
  }
  if (ranked.length > WorldSnapshotLimits.maxOccupants) {
    unknown.add({'field': 'occupants', 'reason': 'truncated_by_limit'});
  }

  final reachable = <String>[];
  final manifestFailure = validateManifestBackedLayout(
    input.layout.rooms,
    format: input.layout.format,
    manifestVersion: input.layout.manifestVersion,
    manifestSha256: input.layout.manifestSha256,
  );
  if (manifestFailure == null) {
    reachable.addAll(InteriorManifest.canonical.reachableRooms());
  } else {
    // legacy/过期布局：不宣称任何房间可达（不按旧房序或中文名猜路径）。
    unknown.add({'field': 'reachable.rooms', 'reason': 'legacy_layout'});
  }

  return WorldSnapshot(
    asOf: input.asOf.toUtc().toIso8601String(),
    selfResidentId: input.selfRecord.residentId,
    selfSpaceId: input.selfRecord.spaceId,
    selfMotion: input.selfRecord.motion.wire,
    selfRoomId: input.selfRoomId ?? input.selfRecord.cellId,
    activity: input.activity,
    journeyStatus: input.journey?.status,
    journeyDestinationRoomId: input.journey?.destinationRoomId,
    layoutVersion: input.layout.version,
    lastTimeInRoom: input.lastTimeInRoom,
    rooms: rooms,
    occupants: occupants,
    visitActiveCount: input.visits.where((visit) => visit.isActive).length,
    visitCapacity: worldSnapshotVisitCapacity,
    reachableRooms: reachable,
    intent: input.intent,
    action: input.action,
    unknown: unknown.take(WorldSnapshotLimits.maxUnknownEntries).toList(),
  );
}

/// 世界快照服务（实现中立端口；经 HostServices 消费 world 服务，不改 world_module 之外）。
final class WorldSnapshotService implements WorldSnapshotPort {
  WorldSnapshotService({
    required this.presence,
    required this.layouts,
    this.clock = const SystemClock(),
    this.journeys,
    this.actions,
  });

  final PresenceService presence;
  final SpaceLayoutStore layouts;
  final Clock clock;

  /// 可选行程服务：提供 journey 事实（状态/目标房间）。null 时快照不含行程。
  final WorldJourneyService? journeys;

  /// R3/W4 动作服务：提供唯一只读事实投影（当前房间/目标/计划活动/当前活动）。
  final WorldActionService? actions;

  static WorldSnapshotService? fromServices(
    HostServices services, {
    Clock clock = const SystemClock(),
  }) {
    final presence = services.maybeGet<PresenceService>();
    final layouts = services.maybeGet<SpaceLayoutStore>();
    if (presence == null || layouts == null) return null;
    return WorldSnapshotService(
      presence: presence,
      layouts: layouts,
      clock: clock,
      journeys: services.maybeGet<WorldJourneyService>(),
      actions: services.maybeGet<WorldActionService>(),
    );
  }

  @override
  Future<Result<WorldSnapshot>> snapshotFor({
    required String ownerId,
    required String selfResidentId,
    String? activity,
    Map<String, Object?>? intent,
    Map<String, String> roles = const <String, String>{},
    Set<String> onlineApproximateResidents = const <String>{},
    String? lastTimeInRoom,
  }) async {
    final String homeSpace;
    try {
      homeSpace = await presence.homeSpaceOf(ownerId) ?? ownerId;
    } catch (_) {
      return err(FailureCode.internal, 'home space unavailable');
    }
    final layout = await layouts.get(homeSpace);
    if (layout.isErr) return Err(layout.failureOrNull!);
    final self = await presence.record(selfResidentId);
    if (self.isErr) return Err(self.failureOrNull!);
    final positions = await presence.positions(homeSpace);
    if (positions.isErr) return Err(positions.failureOrNull!);
    final visits = await presence.activeVisits(ownerId);
    // 行程事实（内存态；重启后为 null，快照里 journey 缺失即“未知行程”，AI
    // 不得声称在途——NFR-08）。仅取该 AI 自己的行程，不读他人。
    WorldJourneySnapshot? journey;
    final journeys = this.journeys;
    if (journeys != null) {
      try {
        final active = journeys.current(selfResidentId);
        if (active != null) {
          journey = WorldJourneySnapshot(
            status: active.status.wire,
            destinationRoomId: active.destinationRoomId,
          );
        }
      } catch (_) {
        journey = null;
      }
    }
    // W4 动作服务挂载时，快照中的“当前活动”只能来自动作事实：未真正开始动作
    // 前保持为空，计划/目的地作为意图放在 action 投影中，避免快照把意向写成事实。
    final actionFact = actions?.factFor(selfResidentId);
    final effectiveActivity = actions != null
        ? actionFact?.currentActivity
        : activity;
    return Ok(buildWorldSnapshot(WorldSnapshotInput(
      selfRecord: self.value,
      layout: layout.value,
      occupants: positions.value,
      visits: visits,
      asOf: clock.now(),
      activity: effectiveActivity,
      journey: journey,
      intent: intent,
      action: actionFact == null
          ? null
          : worldSnapshotActionFromFact(actionFact),
      selfRoomId: self.value.cellId,
      lastTimeInRoom: lastTimeInRoom,
      roles: roles,
      onlineApproximateResidents: onlineApproximateResidents,
    )));
  }
}