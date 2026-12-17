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
/// * **R3/W2 室内帧**：`subscribeHome`/`enterHome` 先登记订阅、再重放初始全量
///   快照，随后随 250ms tick 以 2–5Hz 扇出室内帧（居民同屏 ≤8、主人与有效室内
///   访客同 seq 同视图）；`frozen`/`frozenSince` 标记宿主离线冻结；切号时清掉
///   同设备其它账号的订阅。
/// * 与 journey/walk 共用 `WorldModule` 的唯一 250ms tick；离线时 presence 冻结，
///   本服务不补造位移。
library;

import 'dart:collection';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../world_frame_sink.dart';
import 'doors.dart' show DoorRegistry;
import 'home_sync.dart';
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

/// R3/W2 室内帧订阅：一台设备同一时刻只订阅一处室内（进入/切房/切号替换）。
final class _HomeSub {
  _HomeSub(this.accountId, this.deviceId, this.spaceId);
  final String accountId;
  final String deviceId;
  final String spaceId;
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
  final Map<String, _HomeSub> _home = <String, _HomeSub>{};
  final Map<String, int> _seq = <String, int>{};
  final Map<String, String> _lastSig = <String, String>{};
  final Map<String, DateTime> _lastAction = <String, DateTime>{};
  final LinkedHashMap<String, WorldActionResult> _dedup =
      LinkedHashMap<String, WorldActionResult>();
  int _eventSequence = 0;

  int get watchCount => _watch.length;

  /// 当前室内帧订阅数（诊断/测试用）。
  int get homeSubscriberCount => _home.length;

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
    // 切号：同一设备换账号后，清掉旧账号在该设备上的全部订阅，不残留、不跨号投递。
    _dropOtherAccountsOnDevice(account, device);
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
    final key = _key(accountId, deviceId);
    _watch.remove(key);
    _home.remove(key);
  }

  /// 连接关闭时由 StreamHub 调用，剪掉订阅避免向死连接扇出。
  @override
  void onConnectionClosed({required String accountId, required String deviceId}) {
    clearWatch(accountId: accountId, deviceId: deviceId);
  }

  /// 由 WorldModule 的 250ms tick 调用（单飞守卫在调用方）。
  Future<void> tick() async {
    if (_sink == null || (_watch.isEmpty && _home.isEmpty)) return;
    // 拜访失效剪订阅：非街区/非自己家的空间必须仍持有效拜访。
    for (final watch in _watch.values.toList(growable: false)) {
      for (final space in watch.spaceIds.toList(growable: false)) {
        if (space == 'street' || space == watch.accountId) continue;
        if (await presence.homeSpaceOf(watch.accountId) == space) continue;
        if (await presence.activeVisitInSpace(
              visitorId: watch.accountId,
              spaceId: space,
            ) !=
            null) {
          continue;
        }
        watch.spaceIds.remove(space);
      }
      if (watch.spaceIds.isEmpty) {
        _watch.remove(_key(watch.accountId, watch.deviceId));
      }
    }
    // 室内订阅安全网：失去主人/有效 indoor 拜访即剪掉（fail-closed，不再扇出）。
    for (final entry in _home.entries.toList(growable: false)) {
      final sub = entry.value;
      if (await _canAccessHome(sub.accountId, sub.spaceId)) continue;
      _home.remove(entry.key);
    }
    final spaces = <String>{};
    for (final watch in _watch.values) {
      spaces.addAll(watch.spaceIds);
    }
    for (final sub in _home.values) {
      spaces.add(sub.spaceId);
    }
    await _fanoutSpaces(spaces, force: false);
  }

  /// R3/W2 室内帧订阅：**先登记订阅，再重放初始全量快照**，随后随 250ms tick
  /// 以 2–5Hz 扇出增量帧；返回回执（seq/epoch/frozen/游标续传状态）。
  ///
  /// * 只有主人或持有效 **indoor** 拜访的访客可订阅（fail-closed，不泄露存在性）；
  /// * `afterSeq`/`epoch` 用于晚入/重连续传：仅同 epoch 下按 seq 升序重放游标
  ///   之后的事件；epoch 不符或游标超前时 `reset=true`，以本次全量快照重建；
  /// * 同一设备切号时清掉其它账号的订阅（不跨账号投递/残留）。
  Future<Result<HomeSubscriptionReceipt>> subscribeHome({
    required String accountId,
    required String deviceId,
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async {
    final String account;
    final String device;
    final String space;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (afterSeq != null && afterSeq < 0) {
      return err(FailureCode.invalidArgument, 'bad afterSeq');
    }
    if (epoch != null && (epoch.isEmpty || epoch.length > 64)) {
      return err(FailureCode.invalidArgument, 'bad epoch');
    }
    if (!await _canAccessHome(account, space)) {
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    final key = _key(account, device);
    _dropOtherAccountsOnDevice(account, device);
    // 该空间是否已有其它订阅者（它们可能还在等一个脏帧；新订阅者不应吞掉它）。
    final othersListening = _watch.values.any(
          (watch) => watch.spaceIds.contains(space) && watch.deviceId != device,
        ) ||
        _home.values.any(
          (sub) => sub.spaceId == space && _key(sub.accountId, sub.deviceId) != key,
        );
    // 先订阅：此后该空间的任何变化都会进入本设备的扇出集合（不会漏掉
    // 快照重放与后续增量帧之间的事件）。
    _home[key] = _HomeSub(account, device, space);
    final now = clock.now().toUtc();
    final seq = _nextSeq(space);
    final online = presence.isOnline;
    final frozenSince = online
        ? null
        : (presence.frozenSince ?? now).millisecondsSinceEpoch;
    final doorsMap = <String, String>{
      for (final door in _doors.list(space)) door.doorId: door.status.wire,
    };
    final doorsJson = <Map<String, Object?>>[
      for (final entry in doorsMap.entries)
        {'doorId': entry.key, 'state': entry.value},
    ];
    final frame = await _buildFrame(
      viewerId: account,
      spaceId: space,
      seq: seq,
      now: now,
      home: true,
      doorsJson: doorsJson,
      frozen: !online,
      frozenSince: frozenSince,
    );
    if (frame == null) {
      _home.remove(key);
      return err(FailureCode.internal, 'home snapshot unavailable');
    }
    // 本次快照已反映当前状态：若此前无人等待脏帧（或旧签名即为当前状态），
    // 记为已发布，避免下一 tick 无变化重复发帧；否则保留脏标记让其它订阅者
    // 仍能在下一 tick 收到更新。
    final raw = await presence.positions(space);
    if (raw.isOk) {
      final sig = _signature(
        raw.value,
        doorsMap,
        frozen: !online,
        frozenSince: frozenSince,
      );
      if (!othersListening || _lastSig[space] == sig) {
        _lastSig[space] = sig;
      }
    }
    // 订阅已登记 → 重放初始全量快照（内部状态已含此前所有变化）。
    _sink?.deliverWorldFrame(
      accountId: account,
      deviceId: device,
      encoded: encodeFrame(frame),
    );
    final mismatchEpoch = epoch != null && epoch != this.epoch;
    final ahead = afterSeq != null && afterSeq > seq;
    return Ok(HomeSubscriptionReceipt(
      spaceId: space,
      epoch: this.epoch,
      seq: seq,
      tServer: now.millisecondsSinceEpoch,
      reset: mismatchEpoch || ahead,
      frozen: !online,
      frozenSince: frozenSince,
    ));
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
      final doorsJson = <Map<String, Object?>>[
        for (final entry in doors.entries)
          {'doorId': entry.key, 'state': entry.value},
      ];
      final online = presence.isOnline;
      final frozenSince = online
          ? null
          : (presence.frozenSince ?? clock.now().toUtc())
              .millisecondsSinceEpoch;
      final sig = _signature(
        raw.value,
        doors,
        frozen: !online,
        frozenSince: frozenSince,
      );
      if (!force && sig == _lastSig[space]) continue;
      _lastSig[space] = sig;
      final seq = _nextSeq(space);
      final now = clock.now().toUtc();
      final homeKeysForSpace = <String>{
        for (final entry in _home.entries)
          if (entry.value.spaceId == space) entry.key,
      };
      // 室内帧订阅者：每订阅者按隐私门禁取可见居民，再走与观看者无关的投影
      //（同屏 ≤8、同一 seq/门状态 → 主人与有效室内访客视图一致）。
      for (final entry in _home.entries.toList(growable: false)) {
        final sub = entry.value;
        if (sub.spaceId != space) continue;
        if (!await _canAccessHome(sub.accountId, space)) continue;
        final frame = await _buildFrame(
          viewerId: sub.accountId,
          spaceId: space,
          seq: seq,
          now: now,
          home: true,
          doorsJson: doorsJson,
          frozen: !online,
          frozenSince: frozenSince,
        );
        if (frame == null) continue;
        sink.deliverWorldFrame(
          accountId: sub.accountId,
          deviceId: sub.deviceId,
          encoded: encodeFrame(frame),
        );
      }
      for (final entry in _watch.entries.toList(growable: false)) {
        final watch = entry.value;
        if (!watch.spaceIds.contains(space)) continue;
        // 同一设备已订阅该空间室内帧时只发室内帧，避免同 seq 双份不同语义帧。
        if (homeKeysForSpace.contains(entry.key)) continue;
        final frame = await _buildFrame(
          viewerId: watch.accountId,
          spaceId: space,
          seq: seq,
          now: now,
          home: false,
          doorsJson: doorsJson,
          frozen: !online,
          frozenSince: frozenSince,
        );
        if (frame == null) continue;
        sink.deliverWorldFrame(
          accountId: watch.accountId,
          deviceId: watch.deviceId,
          encoded: encodeFrame(frame),
        );
      }
    }
  }

  /// 构建某观看者在该空间的一帧全量快照（室内/街区共用；`home=true` 时按
  /// 同屏 ≤8 的视图无关投影收敛居民）。
  Future<WorldSnapshotFrame?> _buildFrame({
    required String viewerId,
    required String spaceId,
    required int seq,
    required DateTime now,
    required bool home,
    required List<Map<String, Object?>> doorsJson,
    required bool frozen,
    int? frozenSince,
  }) async {
    final visible = await presence.visiblePositions(
      viewerId: viewerId,
      spaceId: spaceId,
    );
    if (visible.isErr) return null;
    final viewerVisit = await presence.activeVisitInSpace(
      visitorId: viewerId,
      spaceId: spaceId,
    );
    final residents = home
        ? selectHomeResidents(visible.value, spaceId: spaceId)
            .map((record) => record.toJson())
            .toList(growable: false)
        : visible.value
            .take(WorldSyncLimits.maxResidentsPerSnapshot)
            .map((record) => record.toJson())
            .toList(growable: false);
    return WorldSnapshotFrame(
      id: 'ws-$spaceId-$seq',
      at: now,
      spaceId: spaceId,
      epoch: epoch,
      seq: seq,
      tServer: now.millisecondsSinceEpoch,
      residents: residents,
      doors: doorsJson,
      visits: [if (viewerVisit != null) viewerVisit.toJson()],
      home: home,
      frozen: frozen,
      frozenSince: frozen ? frozenSince : null,
    );
  }

  int _nextSeq(String space) {
    final seq = (_seq[space] ?? 0) + 1;
    _seq[space] = seq;
    return seq;
  }

  /// 室内订阅权限：空间主人（自己家）或持有效 **indoor** 拜访的访客。
  Future<bool> _canAccessHome(String accountId, String spaceId) async {
    try {
      if (spaceId == accountId) return true;
      if (await presence.homeSpaceOf(accountId) == spaceId) return true;
      final visit = await presence.activeVisitInSpace(
        visitorId: accountId,
        spaceId: spaceId,
      );
      return visit != null && visit.location == VisitLocation.indoor;
    } catch (_) {
      return false;
    }
  }

  /// 切号：同一设备上其它账号的 watch / 室内订阅全部清掉（不跨账号残留）。
  void _dropOtherAccountsOnDevice(String accountId, String deviceId) {
    _watch.removeWhere(
      (_, watch) => watch.deviceId == deviceId && watch.accountId != accountId,
    );
    _home.removeWhere(
      (_, sub) => sub.deviceId == deviceId && sub.accountId != accountId,
    );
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

  /// 记录并扇出一条离散事件：投递给当前关注该空间的 watch 与室内订阅者。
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
    final seq = _nextSeq(spaceId);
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
    for (final entry in _home.entries.toList(growable: false)) {
      final sub = entry.value;
      if (sub.spaceId != spaceId) continue;
      sink.deliverWorldFrame(
        accountId: sub.accountId,
        deviceId: sub.deviceId,
        encoded: encoded,
      );
    }
  }

  String _signature(
    List<PresenceRecord> records,
    Map<String, String> doors, {
    bool frozen = false,
    int? frozenSince,
  }) {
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
    buffer
      ..write('F')
      ..write(frozen ? '1' : '0')
      ..write(':')
      ..write(frozenSince ?? '')
      ..write(';');
    return buffer.toString();
  }
}