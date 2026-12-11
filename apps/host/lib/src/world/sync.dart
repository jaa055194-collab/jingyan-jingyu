/// v2.1 §5.6 多人实时动作同步：world 推送帧的脏空间扇出 + 幂等动作权威。
///
/// 设计（详见 `research/v2-multiplayer-sync.md` §4/§6）：
/// * **状态流为主、事件为辅**：每空间单调 `seq` 的全量快照（latest-wins）收敛
///   渲染状态；离散事件（动作/门/拜访）只做即时表现提示，丢失由下一帧快照纠正。
/// * **宿主权威**：动作（招手/坐/立/开关门/进房）经 commandId 去重 + 速率闸 +
///   权限校验后落 motion/门状态/室内层级；客户端永不提交权威坐标。
/// * **隐私门禁复用**：快照居民走 `PresenceService.visiblePositions`（indoor 仅
///   主人与有效室内访客）；订阅/事件按 `_canWatch`（街区/自己家/有效拜访）收敛，
///   拜访失效即在下一 tick 剪掉订阅，不泄露存在性（fail-closed）。
/// * **有界**：脏空间才发、每帧居民 ≤32、订阅 ≤13 空间、commandId 去重 LRU、
///   门状态内存态（宿主重启复位 closed，epoch 变化客户端整场景重置）。
/// * 与 journey/walk 共用 `WorldModule` 的唯一 250ms tick；离线时 presence 冻结，
///   本服务不补造位移。
library;

import 'dart:collection';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../world_frame_sink.dart';
import 'doors.dart' show DoorRegistry;
import 'presence.dart';

/// 门状态（内存态权威，首期不建表）。
abstract final class DoorState {
  static const String open = 'open';
  static const String closed = 'closed';
  static const String locked = 'locked';
}

/// 动作类型（固定枚举；未知 kind 一律拒绝）。
abstract final class WorldActionKind {
  static const String wave = 'wave';
  static const String sit = 'sit';
  static const String stand = 'stand';
  static const String doorOpen = 'door.open';
  static const String doorClose = 'door.close';
  static const String knock = 'knock';
  static const String enter = 'enter';
  static const String room = 'room';

  static const Set<String> all = {
    wave, sit, stand, doorOpen, doorClose, knock, enter, room,
  };
}

/// 世界事件类型（固定原因码/动作，绝不带正文）。
abstract final class WorldEventKind {
  static const String action = 'action';
  static const String doorChanged = 'door.changed';
  static const String doorDenied = 'door.denied';
  static const String visitStarted = 'visit.started';
  static const String visitEnded = 'visit.ended';
}

/// 同步上限（与桥接 presence/批量路由口径一致）。
abstract final class WorldSyncLimits {
  static const int maxWatchSpaces = 13;
  static const int maxCommandIdLength = 64;
  static const int maxDoorIdLength = 64;
  static const int maxCellIdLength = 64;
  static const int maxDedupEntries = 256;
  static const int maxResidentsPerSnapshot = maxWorldResidentsPerSnapshot;

  /// 动作速率闸：相邻两次受理 ≥250ms（≤4Hz），超限 rateLimited。
  static const Duration minActionInterval = Duration(milliseconds: 250);
}

/// 一次动作的受理结果（回给发起客户端做本地确认）。
final class WorldActionResult {
  const WorldActionResult({
    required this.kind,
    required this.spaceId,
    this.motion,
    this.doorId,
    this.doorState,
    this.cellId,
    this.location,
    this.duplicate = false,
  });

  final String kind;
  final String spaceId;
  final String? motion;
  final String? doorId;
  final String? doorState;
  final String? cellId;
  final String? location;

  /// 命中 commandId 去重时为 true（幂等重放，不产生新副作用）。
  final bool duplicate;

  Map<String, Object?> toJson() => {
        'kind': kind,
        'spaceId': spaceId,
        if (motion != null) 'motion': motion,
        if (doorId != null) 'doorId': doorId,
        if (doorState != null) 'doorState': doorState,
        if (cellId != null) 'cellId': cellId,
        if (location != null) 'location': location,
        'duplicate': duplicate,
      };
}

final class _Watch {
  _Watch(this.accountId, this.deviceId, this.spaceIds);
  final String accountId;
  final String deviceId;
  final Set<String> spaceIds;
}

/// 多人实时动作同步服务。由 `WorldModule` 持有并接入唯一 250ms tick。
final class WorldSyncService implements WorldSyncPort {
  WorldSyncService({
    required this.presence,
    DoorRegistry? doors,
    this.clock = const SystemClock(),
    String? epoch,
  }) : _doors = doors ?? DoorRegistry(clock: clock),
       epoch = epoch ?? 'w${clock.now().microsecondsSinceEpoch}';

  final PresenceService presence;
  final DoorRegistry _doors;
  final Clock clock;

  /// 宿主进程标识；重启即变化，客户端据此整场景重置（不补造中间轨迹）。
  final String epoch;

  WorldFrameSink? _sink;
  final Map<String, _Watch> _watch = <String, _Watch>{};
  final Map<String, int> _seq = <String, int>{};
  final Map<String, String> _lastSig = <String, String>{};
  final Map<String, DateTime> _lastAction = <String, DateTime>{};
  final LinkedHashMap<String, WorldActionResult> _dedup =
      LinkedHashMap<String, WorldActionResult>();
  int _eventSequence = 0;

  int get watchCount => _watch.length;

  @override
  void attachSink(WorldFrameSink sink) => _sink = sink;

  String _key(String accountId, String deviceId) => '$accountId/$deviceId';

  /// 订阅空间/cell（HTTP `POST /world/watch`）。空数组取消订阅。
  ///
  /// 只保留有权看到的空间（街区/自己家/有效拜访）；新订阅立即补一帧全量快照。
  Future<Result<void>> setWatch({
    required String accountId,
    required String deviceId,
    required List<String> spaceIds,
  }) async {
    final String account;
    final String device;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (spaceIds.length > WorldSyncLimits.maxWatchSpaces) {
      return err(FailureCode.invalidArgument, 'too many watched spaces');
    }
    final key = _key(account, device);
    if (spaceIds.isEmpty) {
      _watch.remove(key);
      return const Ok<void>(null);
    }
    final allowed = <String>{};
    for (final raw in spaceIds) {
      final String space;
      try {
        space = validateId(raw, kind: 'space');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'bad space id');
      }
      if (await _canWatch(account, space)) allowed.add(space);
    }
    if (allowed.isEmpty) {
      _watch.remove(key);
      return const Ok<void>(null);
    }
    _watch[key] = _Watch(account, device, allowed);
    // 新订阅立即补全量快照（断线重连/首次进入都走这里）。
    for (final space in allowed) {
      _lastSig.remove(space);
    }
    await _fanoutSpaces(allowed, force: true);
    return const Ok<void>(null);
  }

  void clearWatch({required String accountId, required String deviceId}) {
    _watch.remove(_key(accountId, deviceId));
  }

  /// 连接关闭时由 StreamHub 调用，剪掉订阅避免向死连接扇出。
  @override
  void onConnectionClosed({required String accountId, required String deviceId}) {
    clearWatch(accountId: accountId, deviceId: deviceId);
  }

  /// 由 WorldModule 的 250ms tick 调用（单飞守卫在调用方）。
  Future<void> tick() async {
    if (_sink == null || _watch.isEmpty) return;
    // 拜访失效剪订阅：非街区/非自己家的空间必须仍持有效拜访。
    for (final watch in _watch.values.toList(growable: false)) {
      for (final space in watch.spaceIds.toList(growable: false)) {
        if (space == 'street' || space == watch.accountId) continue;
        if (await presence.homeSpaceOf(watch.accountId) == space) continue;
        if (await presence.activeVisitInSpace(
              visitorId: watch.accountId,
              spaceId: space,
            ) ==
            null) {
          watch.spaceIds.remove(space);
        }
      }
      if (watch.spaceIds.isEmpty) {
        _watch.remove(_key(watch.accountId, watch.deviceId));
      }
    }
    final spaces = <String>{};
    for (final watch in _watch.values) {
      spaces.addAll(watch.spaceIds);
    }
    await _fanoutSpaces(spaces, force: false);
  }

  Future<void> _fanoutSpaces(Set<String> spaces, {required bool force}) async {
    final sink = _sink;
    if (sink == null) return;
    for (final space in spaces) {
      final raw = await presence.positions(space);
      if (raw.isErr) continue;
      final doors = <String, String>{
        for (final door in _doors.list(space)) door.doorId: door.status.wire,
      };
      final sig = _signature(raw.value, doors);
      if (!force && sig == _lastSig[space]) continue;
      _lastSig[space] = sig;
      final seq = (_seq[space] ?? 0) + 1;
      _seq[space] = seq;
      final now = clock.now().toUtc();
      final tServer = now.millisecondsSinceEpoch;
      for (final watch in _watch.values) {
        if (!watch.spaceIds.contains(space)) continue;
        final visible = await presence.visiblePositions(
          viewerId: watch.accountId,
          spaceId: space,
        );
        if (visible.isErr) continue;
        final residents = visible.value
            .take(WorldSyncLimits.maxResidentsPerSnapshot)
            .map((r) => r.toJson())
            .toList(growable: false);
        final viewerVisit = await presence.activeVisitInSpace(
          visitorId: watch.accountId,
          spaceId: space,
        );
        final frame = WorldSnapshotFrame(
          id: 'ws-$space-$seq',
          at: now,
          spaceId: space,
          epoch: epoch,
          seq: seq,
          tServer: tServer,
          residents: residents,
          doors: [
            for (final entry in doors.entries)
              {'doorId': entry.key, 'state': entry.value},
          ],
          visits: [
            if (viewerVisit != null) viewerVisit.toJson(),
          ],
        );
        sink.deliverWorldFrame(
          accountId: watch.accountId,
          deviceId: watch.deviceId,
          encoded: encodeFrame(frame),
        );
      }
    }
  }

  /// 受理一次幂等动作。拒绝返回固定失败码；越权门动作留 `door.denied` 事件。
  Future<Result<WorldActionResult>> applyAction({
    required String accountId,
    required String deviceId,
    required String commandId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
  }) async {
    final String account;
    final String device;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (commandId.isEmpty ||
        commandId.length > WorldSyncLimits.maxCommandIdLength) {
      return err(FailureCode.invalidArgument, 'bad command id');
    }
    if (!WorldActionKind.all.contains(kind)) {
      return err(FailureCode.invalidArgument, 'unknown action kind');
    }
    final dedupKey = '${_key(account, device)}/$commandId';
    final cached = _dedup[dedupKey];
    if (cached != null) {
      return Ok(WorldActionResult(
        kind: cached.kind,
        spaceId: cached.spaceId,
        motion: cached.motion,
        doorId: cached.doorId,
        doorState: cached.doorState,
        cellId: cached.cellId,
        location: cached.location,
        duplicate: true,
      ));
    }
    final now = clock.now().toUtc();
    final last = _lastAction[account];
    if (last != null &&
        now.difference(last) < WorldSyncLimits.minActionInterval) {
      return err(FailureCode.rateLimited, 'action exceeds rate limit');
    }

    final result = await _apply(
      accountId: account,
      kind: kind,
      spaceId: spaceId,
      targetId: targetId,
      cellId: cellId,
    );
    if (result.isOk) {
      _lastAction[account] = now;
      _dedup[dedupKey] = result.value;
      if (_dedup.length > WorldSyncLimits.maxDedupEntries) {
        _dedup.remove(_dedup.keys.first);
      }
    }
    return result;
  }

  Future<Result<WorldActionResult>> _apply({
    required String accountId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
  }) async {
    switch (kind) {
      case WorldActionKind.wave:
      case WorldActionKind.sit:
      case WorldActionKind.stand:
        return _motionAction(accountId, kind);
      case WorldActionKind.doorOpen:
      case WorldActionKind.doorClose:
        return _doorAction(accountId, kind, spaceId, targetId);
      case WorldActionKind.knock:
        return _knockAction(accountId, spaceId);
      case WorldActionKind.enter:
      case WorldActionKind.room:
        return _roomAction(accountId, kind, spaceId, cellId);
      default:
        return err(FailureCode.invalidArgument, 'unknown action kind');
    }
  }

  Future<Result<WorldActionResult>> _motionAction(
      String accountId, String kind) async {
    final current = await presence.record(accountId);
    if (current.isErr) {
      final registered = await presence.registerResident(
        residentId: accountId,
        homeSpaceId: accountId,
      );
      if (registered.isErr) return Err(registered.failureOrNull!);
    }
    final record = (await presence.record(accountId)).valueOrNull;
    if (record == null) return err(FailureCode.notFound, 'resident not found');
    final motion = switch (kind) {
      WorldActionKind.wave => PresenceMotion.wave,
      WorldActionKind.sit => PresenceMotion.sit,
      _ => PresenceMotion.idle,
    };
    final moved = await presence.move(
      residentId: accountId,
      spaceId: record.spaceId,
      position: record.position,
      motion: motion,
      location: record.location,
      cellId: record.cellId,
      yaw: record.yaw,
    );
    if (moved.isErr) return Err(moved.failureOrNull!);
    _emitEvent(
      spaceId: record.spaceId,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: kind,
    );
    _lastSig.remove(record.spaceId);
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: record.spaceId,
      motion: motion.wire,
    ));
  }

  Future<Result<WorldActionResult>> _doorAction(
      String accountId, String kind, String? spaceId, String? targetId) async {
    if (spaceId == null || targetId == null) {
      return err(FailureCode.invalidArgument, 'door action needs spaceId/targetId');
    }
    final String space;
    final String door;
    try {
      space = validateId(spaceId, kind: 'space');
      door = validateId(targetId, kind: 'door');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad door id');
    }
    if (door.length > WorldSyncLimits.maxDoorIdLength) {
      return err(FailureCode.invalidArgument, 'door id too long');
    }
    if (!await _canWatch(accountId, space)) {
      _emitEvent(
        spaceId: space,
        kind: WorldEventKind.doorDenied,
        actorId: accountId,
        doorId: door,
        reason: 'door_locked',
      );
      await presence.recordWalkDenied(
        residentId: accountId,
        spaceId: space,
        reason: 'door_locked',
      );
      return err(FailureCode.forbidden, 'door_locked');
    }
    final outcome = await _doors.set(
      spaceId: space,
      doorId: door,
      open: kind == WorldActionKind.doorOpen,
    );
    final state = outcome.state.status.wire;
    _emitEvent(
      spaceId: space,
      kind: WorldEventKind.doorChanged,
      actorId: accountId,
      doorId: door,
      reason: state,
    );
    _lastSig.remove(space);
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: space,
      doorId: door,
      doorState: state,
    ));
  }

  Future<Result<WorldActionResult>> _knockAction(
      String accountId, String? spaceId) async {
    if (spaceId == null) {
      return err(FailureCode.invalidArgument, 'knock needs spaceId');
    }
    final String space;
    try {
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    _emitEvent(
      spaceId: space,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: WorldActionKind.knock,
    );
    return Ok(WorldActionResult(kind: WorldActionKind.knock, spaceId: space));
  }

  Future<Result<WorldActionResult>> _roomAction(
      String accountId, String kind, String? spaceId, String? cellId) async {
    if (spaceId == null) {
      return err(FailureCode.invalidArgument, 'room action needs spaceId');
    }
    final String space;
    try {
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    if (cellId != null &&
        (cellId.isEmpty ||
            cellId.length > WorldSyncLimits.maxCellIdLength ||
            cellId.codeUnits.any((u) => u < 0x20 || u == 0x7f))) {
      return err(FailureCode.invalidArgument, 'bad cell id');
    }
    if (!await _canWatch(accountId, space)) {
      await presence.recordWalkDenied(
        residentId: accountId,
        spaceId: space,
        reason: 'door_locked',
      );
      return err(FailureCode.forbidden, 'door_locked');
    }
    final current = await presence.record(accountId);
    if (current.isErr) {
      final registered = await presence.registerResident(
        residentId: accountId,
        homeSpaceId: accountId,
      );
      if (registered.isErr) return Err(registered.failureOrNull!);
    }
    final record = (await presence.record(accountId)).valueOrNull;
    if (record == null) return err(FailureCode.notFound, 'resident not found');
    final moved = await presence.move(
      residentId: accountId,
      spaceId: space,
      position: record.position,
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    if (moved.isErr) return Err(moved.failureOrNull!);
    _emitEvent(
      spaceId: space,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: kind,
    );
    _lastSig.remove(space);
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: space,
      cellId: cellId,
      location: VisitLocation.indoor.wire,
    ));
  }

  Future<bool> _canWatch(String accountId, String spaceId) async {
    try {
      if (spaceId == 'street') return true;
      if (spaceId == accountId) return true;
      if (await presence.homeSpaceOf(accountId) == spaceId) return true;
      return await presence.activeVisitInSpace(
            visitorId: accountId,
            spaceId: spaceId,
          ) !=
          null;
    } catch (_) {
      return false;
    }
  }

  void _emitEvent({
    required String spaceId,
    required String kind,
    required String actorId,
    String? targetId,
    String? visitId,
    String? doorId,
    String? reason,
  }) {
    final sink = _sink;
    if (sink == null) return;
    final seq = (_seq[spaceId] ?? 0) + 1;
    _seq[spaceId] = seq;
    final eventId = 'we-${++_eventSequence}';
    final frame = WorldEventFrame(
      id: eventId,
      at: clock.now().toUtc(),
      spaceId: spaceId,
      seq: seq,
      eventId: eventId,
      kind: kind,
      actorId: actorId,
      targetId: targetId,
      visitId: visitId,
      doorId: doorId,
      reason: reason,
    );
    final encoded = encodeFrame(frame);
    for (final watch in _watch.values) {
      if (!watch.spaceIds.contains(spaceId)) continue;
      sink.deliverWorldFrame(
        accountId: watch.accountId,
        deviceId: watch.deviceId,
        encoded: encoded,
      );
    }
  }

  String _signature(List<PresenceRecord> records, Map<String, String> doors) {
    final buffer = StringBuffer();
    for (final r in records) {
      buffer
        ..write(r.residentId)
        ..write('|')
        ..write(r.spaceId)
        ..write('|')
        ..write(r.position.x)
        ..write(',')
        ..write(r.position.y)
        ..write(',')
        ..write(r.position.z)
        ..write('|')
        ..write(r.motion.wire)
        ..write('|')
        ..write(r.location?.wire ?? '')
        ..write('|')
        ..write(r.cellId ?? '')
        ..write('|')
        ..write(r.yaw ?? '')
        ..write('|')
        ..write(r.updatedAt.microsecondsSinceEpoch)
        ..write(';');
    }
    for (final entry in doors.entries) {
      buffer
        ..write('D')
        ..write(entry.key)
        ..write('=')
        ..write(entry.value)
        ..write(';');
    }
    return buffer.toString();
  }
}