/// R3/W4 宿主动作服务：把纯状态机接到真实布局/门/presence/时钟与 250ms tick。
///
/// 唯一世界写入者：生活心跳只提交 [AiLifeActivityIntent]；本服务按布局/门状态
/// 推进动作，并把状态的当前位置、姿态与已确认房间写入 PresenceService。心跳只
/// 刷新 life_presence 标签，不直接改位置，避免提前宣称“在家做饭”或覆盖到达位置。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'action_machine.dart';
import 'doors.dart';
import 'layout_store.dart';
import 'presence.dart';

final class WorldActionService implements AiLifeActionService {
  WorldActionService({
    required this.presence,
    required this.layouts,
    required this.doors,
    required this.clock,
  });

  final PresenceService presence;
  final SpaceLayoutStore layouts;
  final DoorRegistry doors;
  final Clock clock;

  final Map<String, WorldActionMachine> _machines =
      <String, WorldActionMachine>{};
  final Map<String, String> _residentSpace = <String, String>{};
  final Map<String, String> _lastPresenceStamp = <String, String>{};

  WorldActionMachine? _machineForResident(String residentId) {
    final spaceId = _residentSpace[residentId];
    if (spaceId == null) return null;
    return _machines[spaceId];
  }

  /// 当前/最近终态动作快照（未提交过动作返回 null）。
  WorldActionSnapshot? snapshotFor(String residentId) =>
      _machineForResident(residentId)?.snapshotFor(residentId);

  List<WorldActionSnapshot> historyFor(String residentId) =>
      _machineForResident(residentId)?.historyFor(residentId) ??
      const <WorldActionSnapshot>[];

  /// 统一事实投影；未提交过动作返回 null（由快照层回退既有事实）。
  WorldActionFact? factFor(String residentId, {bool privileged = true}) =>
      _machineForResident(residentId)?.factFor(
        residentId,
        privileged: privileged,
      );

  @override
  Future<AiLifeActionView?> actionView(String residentId) async {
    final fact = factFor(residentId, privileged: false);
    if (fact == null || fact.actionId == null) return null;
    return AiLifeActionView(
      phase: fact.phase,
      publicLabel: fact.publicLabel ?? '',
      redacted: fact.redacted,
      performing: fact.performing,
      arrived: fact.arrived,
    );
  }

  @override
  Future<Result<void>> submitIntent(AiLifeActivityIntent intent) async {
    final layoutResult = await layouts.get(intent.homeSpaceId);
    if (layoutResult.isErr) return Err(layoutResult.failureOrNull!);
    final machineResult = _machineForLayout(
      intent.homeSpaceId,
      layoutResult.value,
    );
    if (machineResult.isErr) return Err(machineResult.failureOrNull!);
    final machine = machineResult.value;
    final now = clock.now().toUtc();
    final submitted = machine.submit(
      WorldActionRequest(
        actionId: intent.actionId,
        residentId: intent.residentId,
        ownerId: intent.ownerId,
        homeSpaceId: intent.homeSpaceId,
        activity: intent.activity,
        windowStart: intent.windowStart.toUtc(),
        windowEnd: intent.windowEnd.toUtc(),
        fromRoomId: intent.fromRoomId,
      ),
      now: now,
    );
    if (submitted.isErr) return Err(submitted.failureOrNull!);
    _residentSpace[intent.residentId] = intent.homeSpaceId;
    await _syncPresence(
      intent.homeSpaceId,
      intent.residentId,
      submitted.value,
      force: true,
    );
    return const Ok<void>(null);
  }

  @override
  Future<void> cancelAction(String residentId, {required String reason}) async {
    final machine = _machineForResident(residentId);
    if (machine == null) return;
    final spaceId = _residentSpace[residentId]!;
    final snapshot = machine.cancel(
      residentId,
      now: clock.now().toUtc(),
      reason: reason,
    );
    if (snapshot != null) {
      await _syncPresence(spaceId, residentId, snapshot, force: true);
    }
  }

  /// 宿主 250ms tick：推进所有空间的动作状态机，并把有变化的动作位置写入
  /// presence（在线时 authority 位置；宿主离线时由 presence 冻结并拒绝写入）。
  Future<void> tick() async {
    final now = clock.now().toUtc();
    for (final entry in _machines.entries) {
      final spaceId = entry.key;
      final machine = entry.value;
      final before = machine.activeResidents.toSet();
      machine.tick(now);
      final after = machine.activeResidents.toSet();
      final affected = <String>{...before, ...after};
      for (final residentId in affected) {
        final snapshot = machine.snapshotFor(residentId);
        if (snapshot != null) {
          await _syncPresence(spaceId, residentId, snapshot);
        }
      }
    }
  }

  Result<WorldActionMachine> _machineForLayout(
    String spaceId,
    SpaceLayout layout,
  ) {
    final existing = _machines[spaceId];
    if (existing != null) {
      final current = existing.layout;
      final sameLayout =
          current.version == layout.version &&
          current.format == layout.format &&
          current.manifestVersion == layout.manifestVersion &&
          current.manifestSha256 == layout.manifestSha256 &&
          current.rooms.length == layout.rooms.length;
      if (sameLayout) return Ok(existing);
      if (existing.activeResidents.isNotEmpty) {
        return err(FailureCode.conflict, 'layout_changed');
      }
      _machines.remove(spaceId);
      _lastPresenceStamp.removeWhere((key, _) => key.startsWith('$spaceId/'));
    }
    final machine = WorldActionMachine(
      spaceId: spaceId,
      layout: layout,
      doorStatus: (doorId) =>
          doors.read(spaceId: spaceId, doorId: doorId).status,
      occupancy: ActivityOccupancy(),
    );
    _machines[spaceId] = machine;
    return Ok(machine);
  }

  Future<void> _syncPresence(
    String spaceId,
    String residentId,
    WorldActionSnapshot snapshot, {
    bool force = false,
  }) async {
    final key = '$spaceId/$residentId';
    final stamp =
        '${snapshot.revision}/${snapshot.state.wire}/${snapshot.x}/${snapshot.y}/${snapshot.z}/${snapshot.currentRoomId}';
    if (!force && _lastPresenceStamp[key] == stamp) return;
    _lastPresenceStamp[key] = stamp;
    try {
      await presence.registerResident(
        residentId: residentId,
        homeSpaceId: spaceId,
      );
      await presence.move(
        residentId: residentId,
        spaceId: spaceId,
        position: Position(snapshot.x, snapshot.y, snapshot.z),
        motion: snapshot.motion,
        location: VisitLocation.indoor,
        cellId: snapshot.currentRoomId,
        yaw: snapshot.yaw,
      );
    } catch (_) {
      // Presence 失败不破坏动作推进；下一 tick 有变化时重试。
      _lastPresenceStamp.remove(key);
    }
  }
}
