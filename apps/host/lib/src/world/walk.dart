/// v2.1 §5.4/§5.6 行走权威：客户端只提交**有界移动意图**，宿主按既有 250ms
/// tick 推进自身 presence，并把权威位置回给客户端做 `player` 校正。
///
/// 约束：
/// * 客户端永不提交权威坐标；意图只有方向（长度 0–1 的地面向量）、速度档、
///   可选 cellId/location 与 seq；坐标由宿主推进与钳制。
/// * 频率上限 ≤5Hz/居民（相邻两次受理至少间隔 200ms），超限返回
///   `FailureCode.rateLimited`，不静默丢弃。
/// * 权限复用拜访权威：公共街区人人可走；自己家可走；他人空间必须持有该户
///   有效拜访（`yard` 或 `indoor`），室内（`location=indoor` 或带 `cellId`）
///   还必须持有**有效室内拜访**；被拒写固定原因码的 `walk.denied` 事件。
/// * 边界取渲染页同一套几何常量（`packages/jingyu_street3d_web/web/src/lots.js`
///   的 SLOT_COUNT/COLUMN_SPACING/PLOT_HALF/PLOT_OFFSET），外景只做粗粒度 clamp。
///   W1 起室内不再有 9×6/9×9 回退盒：必须持有 format=2 的同摘要 manifest 布局，
///   cellId 与 bounds 全部来自 canonical manifest。
/// * R3/W3 室内行走权威（`InteriorManifest.canonical`）：
///   - **带 cellId 的室内行走**：仍以该房间 canonical 盒为硬边界（不跨房），
///     叠加家具碰撞（AABB 外扩玩家半径 0.3m，按轴滑动 + 0.1m 扫掠采样防高速
///     穿模）——不会穿家具/穿墙。
///   - **无 cellId 的自由室内行走**（`location=indoor` 且本次意图不带 cellId）：
///     以清单房间并集为界；跨房只允许经「常开 arch」或「权威门状态为 open 的
///     铰链门」，且穿越点必须落在该门洞宽度（两端外扩玩家半径）内；关闭的
///     铰链门/无门墙体一律挡住（碰撞轴滑动，不穿墙）。返回的 presence
///     `cellId` 更新为目标点所在 canonical 房间。
///   - **显式零位移换房（room change）**：`dx=dz=0`（`magnitude < 0.05`）且
///     `cellId` 指向与来源房间不同的相邻房间时，必须经可通行的 canonical 门/洞
///     （arch 常开；铰链门须 `open`）；否则拒绝（`forbidden: door_closed` 并记
///     `walk.denied`；`invalidArgument: room_not_adjacent`；未知房间 `notFound`）。
///     零位移换房在**受理时即权威生效**（与 tick 相同的目标房间 clamp/presence
///     写入，必要时落到目标房间 canonical 安全锚点），响应里的
///     `cellId/x/z` 已是目标房间值。移动中的意图若同时改变房间（`cellId` 与来源
///     房间不同）被拒绝（`invalidArgument: room_change_requires_zero_move`）。
///   - **5Hz 行走桶只约束普通行走**：显式零位移换房不检查也不刷新 200ms 行走桶
///     （不占用步行节流）；普通行走（含同房间零位移）仍按 200ms 限频。
///   - **seq 原子性**：同一居民的 `submit` 全程按居民串行（从 stale seq 检查到
///     意图/位置提交），tick 也取同一把居民锁；并发到达的旧 seq 输入只能看到
///     新 seq 已提交后的状态而被判 409，绝不会覆盖较新的换房/调度旧意图。
/// * R3/W3 seq 校正契约：响应 `seq` 对同一居民**单调非减**——缺省取宿主全局
///   序号且不低于该居民上次已受理 seq；显式 `intent.seq` 低于该居民上次已受理
///   seq 视为过期意图，返回 `FailureCode.conflict`（HTTP 409）且不改变位置/
///   意图/限频窗口。相同或更大的 seq 受理后，客户端应把响应里的权威 presence
///   （x/z/yaw/cellId/location）作为 `player` 校正（仅当响应 seq ≥ 已应用 seq
///   时覆盖本地预测；更小 seq 的迟到响应丢弃）。
/// * 宿主离线时 presence 冻结：tick 不累加、不补造位移；恢复后从当前位置续算。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

import 'door_occupancy.dart';
import 'doors.dart';
import 'indoor_rules.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';
import 'presence.dart';

/// 行走几何边界（与 `packages/jingyu_street3d_web/web/src/lots.js` 对齐）。
abstract final class WalkBounds {
  /// 街道全局坐标：12 个地块、列距 16m、地块半宽 7m、中线偏移 12m。
  static const double streetMinX = -7;
  static const double streetMaxX = 87;
  static const double streetMinZ = -19;
  static const double streetMaxZ = 19;

  /// 自家/好友地块局部坐标（`PLOT_HALF`）。
  static const double plotHalf = 7;

  static const double defaultSpeed = 2.0;
  static const double maxSpeed = 3.5;
  static const double minMoveMagnitude = 0.05;

  /// 与 journey tick 同拍（NFR-04 2–5Hz 上限内的 4Hz）。
  static const Duration tickInterval = Duration(milliseconds: 250);

  /// 意图有效期：超过后视为松手/断线，位置停住并转 idle。
  static const Duration intentTtl = Duration(milliseconds: 600);

  /// ≤5Hz：相邻两次受理的最小间隔。
  static const Duration minIntentInterval = Duration(milliseconds: 200);

  /// 有界内存：同时最多保留的行走居民数，超出按最旧未刷新淘汰。
  static const int maxWalkers = 64;

  /// 室内碰撞扫掠采样步长（米）：单 tick 位移（最大 3.5m/s × 0.25s = 0.875m）
  /// 被切成 ≤0.1m 的子步逐点检查，避免高速一步跨过窄的家具外扩盒（最窄外扩盒
  /// 约 0.6m 宽）。
  static const double collisionSweepStep = 0.1;

  /// 单条意图最大位移量（米/秒）之外的坐标钳制容差。
  static const double maxCellIdLength = 64;
}

/// 一次有界移动意图。字段校验在 [WalkAuthorityService.submit] 内完成。
final class WalkIntent {
  const WalkIntent({
    required this.dx,
    required this.dz,
    this.speed = WalkBounds.defaultSpeed,
    this.cellId,
    this.location,
    this.seq,
  });

  /// 街区坐标系下的地面方向；长度 0–1，宿主不把它当位移。
  final double dx;
  final double dz;

  /// 米/秒；0 表示站住。
  final double speed;

  /// 室内房间/单元格（可选，≤64 个 UTF-16 码元、不含控制字符）。
  final String? cellId;

  /// 室内/小院层级（可选）；省略时沿用该居民既有值。
  final VisitLocation? location;

  /// 客户端单调序号（可选，≥0），原样回传用于对账。
  final int? seq;

  double get magnitude => math.sqrt(dx * dx + dz * dz);
}

/// 受理后的权威快照：当前 presence 记录 + 回显 seq。
final class WalkSnapshot {
  const WalkSnapshot({required this.seq, required this.record});

  final int seq;
  final PresenceRecord record;

  Map<String, Object?> toJson() => {'seq': seq, ...record.toJson()};
}

final class _Walker {
  _Walker({
    required this.intent,
    required this.spaceId,
    required this.lastAccepted,
    required this.seq,
    this.bounds,
    this.declaredCellId,
    this.freeIndoor = false,
    this.indoor = false,
  });

  WalkIntent intent;
  String spaceId;
  DateTime lastAccepted;
  int seq;
  bool idlePublished = false;
  String? lastPublishedSpaceId;
  final RoomBounds? bounds;

  /// 受理时确定的房间（intent.cellId 或居民既有 canonical cellId）；null 表示
  /// 室内自由行走（仅 `freeIndoor` 时）。
  final String? declaredCellId;

  /// 无 cellId 的室内自由行走：允许经开启门/arch 跨房，穿过门洞时更新 cellId。
  final bool freeIndoor;

  /// 本次意图是否按室内权威规则推进（家具/墙/门碰撞）。
  final bool indoor;
}

/// 行走权威服务。由 `WorldModule` 持有唯一 250ms tick。
final class WalkAuthorityService {
  WalkAuthorityService({
    required this.presence,
    this.layouts,
    this.doors,
    this.clock = const SystemClock(),
  });

  final PresenceService presence;

  /// 可选布局源，供 v1.6 cellId 校验与按房间盒 clamp；缺省时回退整栋别墅盒。
  final SpaceLayoutStore? layouts;

  /// R3/W3 权威门状态（可选）。`WorldModule` 装配时注入共享 [DoorRegistry]；
  /// 非 null 时关闭的铰链门挡住室内跨房/门洞穿越，换房校验也要求门已开。
  /// null = 门状态未知 → 铰链门放行（独立单测/旧装配保持 W1 行为）。
  DoorRegistry? doors;

  final Clock clock;

  final Map<String, _Walker> _walkers = <String, _Walker>{};
  int _sequence = 0;

  /// 每个居民已受理的最大 walk seq（单调非减 + 过期意图拒绝）；有界 LRU。
  final Map<String, int> _lastSeq = <String, int>{};
  static const int _maxLastSeqEntries = 1024;

  /// 普通行走的 5Hz 节流桶（上次受理普通行走的宿主时刻）；显式零位移换房
  /// 不读也不写本表。有界 LRU。
  final Map<String, DateTime> _lastWalkAt = <String, DateTime>{};
  static const int _maxLastWalkEntries = 1024;

  /// 每居民串行锁：submit（seq 检查→写意图/换房位置→提交）与 tick 对同一居民
  /// 互斥，保证 seq 原子性与旧意图不会覆盖较新的换房。
  final Map<String, Future<void>> _residentTails = <String, Future<void>>{};

  int get walkerCount => _walkers.length;

  void _recordLastSeq(String residentId, int seq) {
    _lastSeq.remove(residentId);
    _lastSeq[residentId] = seq;
    while (_lastSeq.length > _maxLastSeqEntries) {
      _lastSeq.remove(_lastSeq.keys.first);
    }
  }

  void _recordWalkAt(String residentId, DateTime at) {
    _lastWalkAt.remove(residentId);
    _lastWalkAt[residentId] = at;
    while (_lastWalkAt.length > _maxLastWalkEntries) {
      _lastWalkAt.remove(_lastWalkAt.keys.first);
    }
  }

  Future<T> _withResidentLock<T>(
    String residentId,
    Future<T> Function() action,
  ) {
    final previous = _residentTails[residentId];
    final done = Completer<void>();
    final tail = done.future;
    _residentTails[residentId] = tail;
    return () async {
      if (previous != null) await previous;
      try {
        return await action();
      } finally {
        done.complete();
        if (identical(_residentTails[residentId], tail)) {
          _residentTails.remove(residentId);
        }
      }
    }();
  }

  /// 受理一次移动意图。拒绝一律返回固定失败码并留 `walk.denied` 事件（除
  /// 限频/过期 seq/换房校验外；这些是节流或非法意图，不写越权审计）。
  ///
  /// 同一居民全程串行（[_withResidentLock]）：stale seq 检查、限频、权限、换房
  /// 校验、显式换房的权威写入与意图提交是一个原子段；tick 对同一居民也取锁。
  Future<Result<WalkSnapshot>> submit({
    required String residentId,
    required String spaceId,
    required WalkIntent intent,
  }) async {
    final String resident;
    final String space;
    try {
      resident = validateId(residentId, kind: 'resident');
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    final validation = _validate(intent);
    if (validation != null) return Err(validation);
    return _withResidentLock(
      resident,
      () => _submitLocked(resident: resident, space: space, intent: intent),
    );
  }

  Future<Result<WalkSnapshot>> _submitLocked({
    required String resident,
    required String space,
    required WalkIntent intent,
  }) async {
    final now = clock.now().toUtc();
    final existing = _walkers[resident];
    // R3/W3：过期 seq（低于该居民上次已受理 seq）直接拒绝，不改位置/意图/限频。
    // 本检查与后续提交同处居民锁内，并发旧输入不可能在检查后覆盖新状态。
    final lastSeq = _lastSeq[resident] ?? 0;
    final requestedSeq = intent.seq;
    if (requestedSeq != null && requestedSeq < lastSeq) {
      return err(FailureCode.conflict, 'stale walk seq');
    }
    final zeroMove = intent.magnitude < WalkBounds.minMoveMagnitude;
    // 零位移且带 cellId 的意图可能是显式换房：它不受 5Hz 行走桶约束，先放行到
    // 取到当前记录后再判定是否真是「换到另一个房间」。
    final transitionCandidate = zeroMove && intent.cellId != null;
    final lastWalk = _lastWalkAt[resident];
    final throttled =
        lastWalk != null &&
        now.difference(lastWalk) < WalkBounds.minIntentInterval;
    if (throttled && !transitionCandidate) {
      return err(FailureCode.rateLimited, 'walk intent exceeds 5Hz');
    }

    // 权限：公共街区 / 自己家 / 他人空间需有效拜访，室内需有效室内拜访。
    final permission = await _authorize(
      residentId: resident,
      spaceId: space,
      intent: intent,
    );
    if (permission != null) {
      await presence.recordWalkDenied(
        residentId: resident,
        spaceId: space,
        reason: permission.failureOrNull?.message ?? 'denied',
      );
      return Err(permission.failureOrNull!);
    }

    // 首次行走先登记居民（home = 自己的账号），与 journey 的登记口径一致。
    final current = await presence.record(resident);
    if (current.isErr) {
      final registered = await presence.registerResident(
        residentId: resident,
        homeSpaceId: resident,
      );
      if (registered.isErr) return Err(registered.failureOrNull!);
    }
    final recordBefore = await presence.record(resident);
    if (recordBefore.isErr) return Err(recordBefore.failureOrNull!);
    final currentRecord = recordBefore.value;
    final manifest = InteriorManifest.canonical;

    // R3/W3：室内换房必须经相邻且可通行的门洞（arch 常开；铰链门须 open），
    // 不再瞬移；只有零位移意图可换房（roomChange），移动中的换房被拒绝。
    final effectiveLocation =
        _effectiveLocation(intent) ?? currentRecord.location;
    final targetCell = intent.cellId;
    var isCellTransition = false;
    if (targetCell != null && effectiveLocation == VisitLocation.indoor) {
      final originRoom = indoorOriginRoom(manifest, currentRecord, space);
      if (originRoom != null && originRoom != targetCell) {
        // 先做目标房间/相邻/门状态校验（未知房间维持 notFound 旧口径），再要求
        // 换房意图必须是零位移（移动中的跨房由客户端先停下再 roomChange）。
        final invalid = validateIndoorRoomChange(
          spaceId: space,
          fromRoom: originRoom,
          toRoom: targetCell,
          manifest: manifest,
          doors: doors,
        );
        if (invalid != null) {
          if (invalid.code == FailureCode.forbidden) {
            // 关闭的门 = 行走权威拒绝：留 `walk.denied` 审计（固定原因码）。
            await presence.recordWalkDenied(
              residentId: resident,
              spaceId: space,
              reason: invalid.message,
            );
          }
          return Err(invalid);
        }
        if (!zeroMove) {
          return err(
            FailureCode.invalidArgument,
            'room_change_requires_zero_move',
          );
        }
        isCellTransition = true;
      }
    }
    // 同房间零位移 / 首次进入等非换房意图仍受 5Hz 行走桶约束。
    if (throttled && !isCellTransition) {
      return err(FailureCode.rateLimited, 'walk intent exceeds 5Hz');
    }

    final room = await _roomFor(space, intent.cellId, effectiveLocation);
    if (room.isErr) return Err(room.failureOrNull!);
    final indoor = space != 'street' && effectiveLocation == VisitLocation.indoor;
    // 声明房间只来自本次意图的 cellId：带 cellId → 房间盒硬边界（不跨房）；
    // 不带 cellId → 自由室内行走（可经开启门/arch 跨房并更新 cellId）。
    final declaredCellId = indoor ? intent.cellId : null;
    final freeIndoor = indoor && declaredCellId == null;

    _sequence += 1;
    final baseSeq = requestedSeq ?? _sequence;
    final seq = baseSeq < lastSeq ? lastSeq : baseSeq;
    final walker = _Walker(
      intent: intent,
      spaceId: space,
      lastAccepted: now,
      seq: seq,
      bounds: room.value,
      declaredCellId: declaredCellId,
      freeIndoor: freeIndoor,
      indoor: indoor,
    );

    // 显式零位移换房：受理时即权威生效——把当前位置 clamp 到目标房间盒（与
    // tick 的目标房间 clamp 同口径）；若 clamp 点撞家具则落到该房间 canonical
    // 安全锚点。响应直接返回写入后的记录（cellId/x/z 已是目标房间值）。
    WalkSnapshot? appliedTransition;
    if (isCellTransition) {
      final targetRoom = manifest.rooms[targetCell!]!;
      var targetX = currentRecord.position.x
          .clamp(targetRoom.minX, targetRoom.maxX)
          .toDouble();
      var targetZ = currentRecord.position.z
          .clamp(targetRoom.minZ, targetRoom.maxZ)
          .toDouble();
      if (_furnitureBlocked(manifest, targetX, targetZ)) {
        targetX = targetRoom.anchor.x;
        targetZ = targetRoom.anchor.z;
      }
      final moved = await presence.move(
        residentId: resident,
        spaceId: space,
        position: Position(targetX, currentRecord.position.y, targetZ),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
        cellId: targetCell,
        yaw: currentRecord.yaw,
      );
      if (moved.isErr) return Err(moved.failureOrNull!);
      appliedTransition = WalkSnapshot(seq: seq, record: moved.value);
    }

    if (existing == null && _walkers.length >= WalkBounds.maxWalkers) {
      _evictOldest();
    }
    _walkers[resident] = walker;
    _recordLastSeq(resident, seq);
    // 步行 5Hz 桶只被普通行走刷新；显式换房不占用行走节流窗口。
    if (!isCellTransition) _recordWalkAt(resident, now);

    if (appliedTransition != null) return Ok(appliedTransition);
    final record = await presence.record(resident);
    if (record.isErr) return Err(record.failureOrNull!);
    return Ok(WalkSnapshot(seq: seq, record: record.value));
  }

  /// 由 WorldModule 的 250ms tick 调用；单飞守卫在调用方。
  ///
  /// 每个居民在 [_withResidentLock] 内推进：与 submit 互斥，避免并发旧意图在
  /// 新换房提交之后回写位置/意图。
  Future<void> tick() async {
    if (_walkers.isEmpty) return;
    final residents = _walkers.keys.toList(growable: false);
    for (final residentId in residents) {
      await _withResidentLock(residentId, () => _tickResident(residentId));
    }
  }

  Future<void> _tickResident(String residentId) async {
    final walker = _walkers[residentId];
    if (walker == null) return;
    final now = clock.now().toUtc();
    if (now.difference(walker.lastAccepted) > WalkBounds.intentTtl) {
      _walkers.remove(residentId);
      if (walker.idlePublished) return;
      final current = await presence.record(residentId);
      if (current.isErr) return;
      await presence.move(
        residentId: residentId,
        spaceId: current.value.spaceId,
        position: current.value.position,
        motion: PresenceMotion.idle,
        location: _effectiveLocation(walker.intent),
        cellId: walker.intent.cellId,
      );
      return;
    }
    final current = await presence.record(residentId);
    if (current.isErr) {
      // 居民被删除/未登记：丢掉意图，不再重试。
      _walkers.remove(residentId);
      return;
    }
    final record = current.value;
    if (record.spaceId != walker.spaceId &&
        walker.lastPublishedSpaceId != null &&
        record.spaceId != walker.lastPublishedSpaceId) {
      // 行程接管（例如到达拜访）：行走意图作废，避免两个权威打架。
      _walkers.remove(residentId);
      return;
    }
    final step = walker.intent.speed * WalkBounds.tickInterval.inMilliseconds /
        1000;
    final moving = walker.intent.magnitude >= WalkBounds.minMoveMagnitude;
    final location = _effectiveLocation(walker.intent) ?? record.location;
    final rawX = record.position.x + (moving ? walker.intent.dx * step : 0);
    final rawZ = record.position.z + (moving ? walker.intent.dz * step : 0);
    double targetX;
    double targetZ;
    String? cellIdForMove = walker.intent.cellId;
    if (walker.indoor && walker.spaceId != 'street') {
      // R3/W3 室内权威碰撞：房间盒 clamp + 家具 AABB（外扩玩家半径，扫掠）
      // + 关闭门/墙体（自由室内行走）。撞墙/撞家具时按轴滑动，不穿透。
      final resolved = _resolveIndoorTarget(
        spaceId: walker.spaceId,
        fromX: record.position.x,
        fromZ: record.position.z,
        rawX: rawX,
        rawZ: rawZ,
        walker: walker,
      );
      targetX = resolved.x;
      targetZ = resolved.z;
      if (walker.freeIndoor) cellIdForMove = resolved.cellId;
    } else {
      final target = _clamp(
        walker.spaceId,
        location,
        rawX,
        rawZ,
        walker.bounds,
      );
      targetX = target.x;
      targetZ = target.z;
    }
    final yaw = moving ? _yaw(walker.intent) : record.yaw;
    final moved = await presence.move(
      residentId: residentId,
      spaceId: walker.spaceId,
      position: Position(targetX, record.position.y, targetZ),
      motion: moving ? PresenceMotion.walk : PresenceMotion.idle,
      location: _effectiveLocation(walker.intent),
      cellId: cellIdForMove,
      yaw: yaw,
    );
    // 离线/写失败：冻结该居民（不累加、不补造），下一 tick 再试。
    if (moved.isErr) return;
    walker.idlePublished = !moving;
    walker.lastPublishedSpaceId = walker.spaceId;
  }

  Future<Result<RoomBounds?>> _roomFor(
    String spaceId,
    String? cellId,
    VisitLocation? location,
  ) async {
    final wantsIndoor = cellId != null || location == VisitLocation.indoor;
    if (!wantsIndoor) return const Ok(null);
    final store = layouts;
    if (store == null) {
      return err(FailureCode.unavailable, 'layout store unavailable');
    }
    final layout = await store.get(spaceId);
    if (layout.isErr) return Err(layout.failureOrNull!);
    final manifest = InteriorManifest.canonical;
    final invalid = validateManifestBackedLayout(
      layout.value.rooms,
      format: layout.value.format,
      manifestVersion: layout.value.manifestVersion,
      manifestSha256: layout.value.manifestSha256,
      manifest: manifest,
    );
    if (invalid != null) {
      // legacy 或过期 manifest：不回退旧 9×6 盒，也不猜房间映射。
      return err(FailureCode.invalidArgument, 'interior manifest layout required');
    }
    if (cellId != null) {
      final room = manifest.rooms[cellId];
      if (room == null) return err(FailureCode.notFound, 'room not found');
      return Ok(RoomBounds(
        minX: room.minX,
        maxX: room.maxX,
        minZ: room.minZ,
        maxZ: room.maxZ,
      ));
    }
    // 室内但未给 cellId：只允许在 canonical 平面并集内移动（不做跨墙判断）。
    return Ok(RoomBounds(
      minX: manifest.rooms.values.map((r) => r.minX).reduce(math.min),
      maxX: manifest.rooms.values.map((r) => r.maxX).reduce(math.max),
      minZ: manifest.rooms.values.map((r) => r.minZ).reduce(math.min),
      maxZ: manifest.rooms.values.map((r) => r.maxZ).reduce(math.max),
    ));
  }

  /// 室内一步目标解析：房间/并集 clamp → 家具 AABB（外扩玩家半径）碰撞 →
  /// 自由室内行走的墙体/门洞穿越校验；受阻时先沿 x、再沿 z 滑动，仍受阻则原地。
  ({double x, double z, String? cellId}) _resolveIndoorTarget({
    required String spaceId,
    required double fromX,
    required double fromZ,
    required double rawX,
    required double rawZ,
    required _Walker walker,
  }) {
    final manifest = InteriorManifest.canonical;
    final declared = walker.declaredCellId;
    var x = rawX;
    var z = rawZ;
    if (declared != null) {
      final room = manifest.rooms[declared];
      if (room != null) {
        x = x.clamp(room.minX, room.maxX).toDouble();
        z = z.clamp(room.minZ, room.maxZ).toDouble();
      }
    } else if (walker.bounds != null) {
      final bounds = walker.bounds!;
      x = x.clamp(bounds.minX, bounds.maxX).toDouble();
      z = z.clamp(bounds.minZ, bounds.maxZ).toDouble();
    }

    // 单点是否可行走：房间盒/并集内 + 不撞家具（外扩玩家半径 0.3m）。
    bool pointOk(double nx, double nz) {
      if (declared != null) {
        final room = manifest.rooms[declared];
        if (room == null || !room.contains(nx, nz)) return false;
        return !_furnitureBlocked(manifest, nx, nz);
      }
      if (manifest.roomContaining(nx, nz) == null) return false;
      return !_furnitureBlocked(manifest, nx, nz);
    }

    // 从当前位置到候选点的整段是否可走：目标点合法 + 自由室内跨墙/门洞校验
    // + 扫掠采样（≤ collisionSweepStep=0.1m）防止高速一步穿过窄的家具外扩盒。
    bool reachable(double tx, double tz) {
      if (!pointOk(tx, tz)) return false;
      if (declared == null && !_canCross(spaceId, manifest, fromX, fromZ, tx, tz)) {
        return false;
      }
      final dx = tx - fromX;
      final dz = tz - fromZ;
      final dist = math.sqrt(dx * dx + dz * dz);
      final steps = math.max(
        1,
        (dist / WalkBounds.collisionSweepStep).ceil(),
      );
      for (var i = 1; i < steps; i++) {
        final t = i / steps;
        if (!pointOk(fromX + dx * t, fromZ + dz * t)) return false;
      }
      return true;
    }

    String? cellAt(double nx, double nz) =>
        manifest.roomContaining(nx, nz)?.id;

    if (reachable(x, z)) {
      return (x: x, z: z, cellId: walker.freeIndoor ? cellAt(x, z) : null);
    }
    if (reachable(x, fromZ)) {
      return (
        x: x,
        z: fromZ,
        cellId: walker.freeIndoor ? cellAt(x, fromZ) : null,
      );
    }
    if (reachable(fromX, z)) {
      return (
        x: fromX,
        z: z,
        cellId: walker.freeIndoor ? cellAt(fromX, z) : null,
      );
    }
    return (
      x: fromX,
      z: fromZ,
      cellId: walker.freeIndoor ? cellAt(fromX, fromZ) : null,
    );
  }

  /// 家具碰撞：点落在任一家具 AABB 外扩玩家半径（0.3m）内即不可行走。
  /// 低矮/任意高度家具在 2D 地面规划中统一按占位处理（与占用区同一半径）。
  static bool _furnitureBlocked(InteriorManifest manifest, double x, double z) {
    const r = DoorOccupancyGeometry.playerRadius;
    for (final item in manifest.furniture) {
      if (x >= item.minX - r &&
          x <= item.maxX + r &&
          z >= item.minZ - r &&
          z <= item.maxZ + r) {
        return true;
      }
    }
    return false;
  }

  /// 自由室内行走跨房校验：同房间直接通过；跨房必须经连接两房的 canonical
  /// 门洞，穿越点落在门洞宽度（两端外扩玩家半径）内，且门可通行（arch 或
  /// 权威 open；门仓库缺失视为未知放行）。
  bool _canCross(
    String spaceId,
    InteriorManifest manifest,
    double fromX,
    double fromZ,
    double toX,
    double toZ,
  ) {
    final fromRoom = manifest.roomContaining(fromX, fromZ);
    final toRoom = manifest.roomContaining(toX, toZ);
    if (fromRoom == null || toRoom == null) return false;
    if (fromRoom.id == toRoom.id) return true;
    for (final door in manifest.doors.values) {
      if (!door.connects.contains(fromRoom.id) ||
          !door.connects.contains(toRoom.id)) {
        continue;
      }
      if (!door.isArch && !indoorDoorPassable(doors, spaceId, door.id)) {
        continue;
      }
      if (_segmentCrossesOpening(door, fromX, fromZ, toX, toZ)) return true;
    }
    return false;
  }

  /// 线段 (from→to) 是否穿过门洞线（hinge 沿 dir 的线段）且交点在门洞宽度内
  ///（两端外扩玩家半径，闭区间）。
  static bool _segmentCrossesOpening(
    InteriorDoor door,
    double fromX,
    double fromZ,
    double toX,
    double toZ,
  ) {
    const r = DoorOccupancyGeometry.playerRadius;
    const eps = 1e-9;
    final dirX = door.dir.x;
    final dirZ = door.dir.z;
    // 垂直门洞方向 n = (-dirZ, dirX)；side = (p - hinge)·n。
    double side(double px, double pz) =>
        -(px - door.hinge.x) * dirZ + (pz - door.hinge.z) * dirX;
    double along(double px, double pz) =>
        (px - door.hinge.x) * dirX + (pz - door.hinge.z) * dirZ;
    final sFrom = side(fromX, fromZ);
    final sTo = side(toX, toZ);
    final bool sameSide =
        (sFrom > eps && sTo > eps) || (sFrom < -eps && sTo < -eps);
    if (sameSide) return false;
    if (sFrom.abs() <= eps && sTo.abs() <= eps) {
      // 沿门洞线走：两端都在门洞宽度（外扩）内才算穿过/位于门洞。
      final a0 = along(fromX, fromZ);
      final a1 = along(toX, toZ);
      bool inOpening(double a) => a >= -r && a <= door.width + r;
      return inOpening(a0) && inOpening(a1);
    }
    final t = sFrom / (sFrom - sTo);
    final px = fromX + (toX - fromX) * t;
    final pz = fromZ + (toZ - fromZ) * t;
    final a = along(px, pz);
    return a >= -r && a <= door.width + r;
  }

  static VisitLocation? _effectiveLocation(WalkIntent intent) =>
      intent.location ??
      (intent.cellId != null ? VisitLocation.indoor : null);

  Future<Result<void>?> _authorize({
    required String residentId,
    required String spaceId,
    required WalkIntent intent,
  }) async {
    // 公共街区与自己的家：允许。
    if (spaceId == 'street') return null;
    if (spaceId == residentId || await presence.homeSpaceOf(residentId) == spaceId) {
      return null;
    }
    final visit = await presence.activeVisitInSpace(
      visitorId: residentId,
      spaceId: spaceId,
    );
    if (visit == null) {
      return err(FailureCode.forbidden, 'door_locked');
    }
    final wantsIndoor =
        intent.location == VisitLocation.indoor || intent.cellId != null;
    if (wantsIndoor && visit.location != VisitLocation.indoor) {
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    return null;
  }

  Failure? _validate(WalkIntent intent) {
    if (!intent.dx.isFinite || !intent.dz.isFinite) {
      return const Failure(FailureCode.invalidArgument, 'non-finite move');
    }
    if (intent.magnitude > 1 + 1e-9) {
      return const Failure(
        FailureCode.invalidArgument,
        'move vector longer than 1',
      );
    }
    if (!intent.speed.isFinite ||
        intent.speed < 0 ||
        intent.speed > WalkBounds.maxSpeed) {
      return const Failure(FailureCode.invalidArgument, 'bad speed');
    }
    final cellId = intent.cellId;
    if (cellId != null &&
        (cellId.isEmpty ||
            cellId.length > WalkBounds.maxCellIdLength ||
            cellId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) {
      return const Failure(FailureCode.invalidArgument, 'bad cell id');
    }
    final seq = intent.seq;
    if (seq != null && seq < 0) {
      return const Failure(FailureCode.invalidArgument, 'bad seq');
    }
    return null;
  }

  static ({double x, double z}) _clamp(
    String spaceId,
    VisitLocation? location,
    double x,
    double z,
    RoomBounds? bounds,
  ) {
    if (spaceId == 'street') {
      return (
        x: x.clamp(WalkBounds.streetMinX, WalkBounds.streetMaxX).toDouble(),
        z: z.clamp(WalkBounds.streetMinZ, WalkBounds.streetMaxZ).toDouble(),
      );
    }
    if (bounds != null) {
      return (
        x: x.clamp(bounds.minX, bounds.maxX).toDouble(),
        z: z.clamp(bounds.minZ, bounds.maxZ).toDouble(),
      );
    }
    // 室内意图在提交时已强制得到 canonical manifest bounds；没有 bounds 时不再
    // 落回任何旧室内盒（否则会复活 9×6/9×9 假设）。
    if (location == VisitLocation.indoor && bounds == null) {
      throw StateError('indoor walk requires canonical manifest bounds');
    }
    return (
      x: x.clamp(-WalkBounds.plotHalf, WalkBounds.plotHalf).toDouble(),
      z: z.clamp(-WalkBounds.plotHalf, WalkBounds.plotHalf).toDouble(),
    );
  }

  static double _yaw(WalkIntent intent) => math.atan2(intent.dx, intent.dz);

  void _evictOldest() {
    String? oldestId;
    DateTime? oldest;
    for (final entry in _walkers.entries) {
      if (oldest == null || entry.value.lastAccepted.isBefore(oldest)) {
        oldest = entry.value.lastAccepted;
        oldestId = entry.key;
      }
    }
    if (oldestId != null) _walkers.remove(oldestId);
  }
}
