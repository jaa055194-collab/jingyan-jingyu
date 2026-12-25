/// R3/W4 宿主动作服务：把纯状态机接到真实布局/门/presence/时钟与 250ms tick。
///
/// 唯一世界写入者：生活心跳只提交 [AiLifeActivityIntent]；本服务按布局/门状态
/// 推进动作，并把状态的当前位置、姿态与已确认房间写入 PresenceService。心跳只
/// 刷新 life_presence 标签，不直接改位置，避免提前宣称“在家做饭”或覆盖到达位置。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/world_action_events.dart';
import 'action_machine.dart';
import 'doors.dart';
import 'interact_service.dart';
import 'layout_store.dart';
import 'presence.dart';

final class WorldActionService implements AiLifeActionService {
  WorldActionService({
    required this.presence,
    required this.layouts,
    required this.doors,
    required this.clock,
    WorldInteractService? interact,
    this.worldActionEventRecorder,
  }) : _interact = interact;

  final PresenceService presence;
  final SpaceLayoutStore layouts;
  final DoorRegistry doors;
  final Clock clock;
  final WorldActionEventHook? worldActionEventRecorder;
  final Map<String, int> _recordedEventSeq = <String, int>{};

  /// R3/W5（GPT 增量①）：生活活动与实体槽位共用同一 `WorldInteractService`/claim
  /// 账本（当前接入 study 读书 → StudyChair；其它活动列后续）。
  WorldInteractService? _interact;
  final Map<String, String> _seatClaims = <String, String>{};

  /// 模块装配时注入共享交互服务（宿主默认/生产装配共享 presence/claim 账本）。
  void attachInteract(WorldInteractService interact) {
    _interact = interact;
  }

  static String? _seatForSpot(String? spotId) {
    if (spotId == null) return null;
    final parts = spotId.split(':');
    if (parts.length != 3 || parts[0] != 'spot') return null;
    return switch (parts[1]) {
      'reading' => 'furn:StudyChair',
      _ => null,
    };
  }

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
    await _recordMachineEvents(machine, intent.residentId);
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
    await _releaseSeatClaims(
      spaceId,
      (key) => key.startsWith('$spaceId/$residentId/'),
    );
    await _recordMachineEvents(machine, residentId);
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
      await _reconcileSeatClaims(spaceId, machine, now);
      for (final residentId in affected) {
        await _recordMachineEvents(machine, residentId);
      }
    }
  }

  /// R3/W5：读书进入 acting 时向交互服务申请实体座位；被占/落点失败则取消该动作
  /// （不绕过 claim 账本；生活心跳下一窗口有限重试），终态/取消时释放。
  Future<void> _reconcileSeatClaims(
    String spaceId,
    WorldActionMachine machine,
    DateTime now,
  ) async {
    final interact = _interact;
    if (interact == null) return;
    for (final residentId in machine.activeResidents.toList(growable: false)) {
      final snapshot = machine.snapshotFor(residentId);
      if (snapshot == null) continue;
      final seatId = _seatForSpot(snapshot.targetSpotId);
      if (seatId == null || snapshot.state != WorldActionState.acting) continue;
      final key = '$spaceId/$residentId/${snapshot.actionId}';
      if (_seatClaims.containsKey(key)) continue;
      final outcome = await interact.handleCommand(
        spaceId: spaceId,
        actor: InteractActor(kind: 'ai', id: residentId),
        commandId: 'w4:seat:${snapshot.actionId}',
        action: 'seat.sit',
        objectId: seatId,
        actionId: snapshot.actionId,
      );
      if (outcome.isOk) {
        _seatClaims[key] = seatId;
      } else {
        // 不绕过占用：该动作按失败取消（生活心跳下一窗口有限重试）。
        final reason = outcome.json['reason'];
        final snapshot2 = machine.cancel(
          residentId,
          now: now,
          reason: reason is String ? reason : 'seat_occupied',
        );
        if (snapshot2 != null) {
          await _syncPresence(spaceId, residentId, snapshot2, force: true);
        }
      }
    }
    await _releaseSeatClaims(spaceId, (key) {
      if (!key.startsWith('$spaceId/')) return false;
      for (final residentId in machine.activeResidents) {
        if (key.startsWith('$spaceId/$residentId/')) return false;
      }
      return true;
    });
  }

  Future<void> _releaseSeatClaims(
    String spaceId,
    bool Function(String key) shouldRelease,
  ) async {
    final interact = _interact;
    if (interact == null) return;
    for (final key in _seatClaims.keys.toList(growable: false)) {
      if (!shouldRelease(key)) continue;
      final seatId = _seatClaims.remove(key)!;
      final residentId = key.split('/')[1];
      await interact.releaseSeat(
        spaceId: spaceId,
        residentId: residentId,
        objectId: seatId,
        reason: 'activity_done',
      );
      // 释放幂等：无论是否 still active，都清掉本地键。
    }
  }

  /// 按状态机事件序号做差量登记；历史中的 replaced/failed 也不会被新动作遮蔽。
  Future<void> _recordMachineEvents(
    WorldActionMachine machine,
    String residentId,
  ) async {
    final recorder = worldActionEventRecorder;
    if (recorder == null) return;
    final snapshots = <String, WorldActionSnapshot>{
      for (final snapshot in machine.historyFor(residentId))
        snapshot.actionId: snapshot,
    };
    final current = machine.snapshotFor(residentId);
    if (current != null) snapshots[current.actionId] = current;
    for (final snapshot in snapshots.values) {
      var previousSeq = _recordedEventSeq[snapshot.actionId] ?? 0;
      for (final event in snapshot.events) {
        if (event.seq <= previousSeq) continue;
        previousSeq = event.seq;
        final state = switch (event.kind) {
          WorldActionEventKind.reserved => WorldActionEvidenceState.planned,
          WorldActionEventKind.actionStarted =>
            WorldActionEvidenceState.inProgress,
          WorldActionEventKind.completed => WorldActionEvidenceState.completed,
          WorldActionEventKind.failed ||
          WorldActionEventKind.cancelled ||
          WorldActionEventKind.replaced ||
          WorldActionEventKind.skipped => WorldActionEvidenceState.failed,
          _ => null,
        };
        if (state == null) continue;
        final eventReason = event.detail['reason'];
        final reason = eventReason is String ? eventReason : snapshot.reasonCode;
        await recorder(
          WorldActionEvidenceEvent.action(
            actionId: snapshot.actionId,
            actorId: snapshot.residentId,
            state: state,
            occurredAt: event.at,
            payload: <String, Object?>{
              'activity': snapshot.activity,
              'reason': ?reason,
            },
          ),
        );
      }
      _recordedEventSeq[snapshot.actionId] = previousSeq;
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
