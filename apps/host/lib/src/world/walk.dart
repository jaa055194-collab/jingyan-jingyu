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
/// * 宿主离线时 presence 冻结：tick 不累加、不补造位移；恢复后从当前位置续算。
library;

import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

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
  });

  WalkIntent intent;
  String spaceId;
  DateTime lastAccepted;
  int seq;
  bool idlePublished = false;
  String? lastPublishedSpaceId;
  final RoomBounds? bounds;
}

/// 行走权威服务。由 `WorldModule` 持有唯一 250ms tick。
final class WalkAuthorityService {
  WalkAuthorityService({
    required this.presence,
    this.layouts,
    this.clock = const SystemClock(),
  });

  final PresenceService presence;

  /// 可选布局源，供 v1.6 cellId 校验与按房间盒 clamp；缺省时回退整栋别墅盒。
  final SpaceLayoutStore? layouts;
  final Clock clock;

  final Map<String, _Walker> _walkers = <String, _Walker>{};
  int _sequence = 0;

  int get walkerCount => _walkers.length;

  /// 受理一次移动意图。拒绝一律返回固定失败码并留 `walk.denied` 事件（除
  /// 限频外；限频本身是节流，不写审计）。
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

    final now = clock.now().toUtc();
    final existing = _walkers[resident];
    if (existing != null &&
        now.difference(existing.lastAccepted) < WalkBounds.minIntentInterval) {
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

    _sequence += 1;
    final seq = intent.seq ?? _sequence;
    if (existing == null && _walkers.length >= WalkBounds.maxWalkers) {
      _evictOldest();
    }
    final room = await _roomFor(space, intent.cellId, intent.location);
    if (room.isErr) return Err(room.failureOrNull!);
    _walkers[resident] = _Walker(
      intent: intent,
      spaceId: space,
      lastAccepted: now,
      seq: seq,
      bounds: room.value,
    );

    final record = await presence.record(resident);
    if (record.isErr) return Err(record.failureOrNull!);
    return Ok(WalkSnapshot(seq: seq, record: record.value));
  }

  /// 由 WorldModule 的 250ms tick 调用；单飞守卫在调用方。
  Future<void> tick() async {
    if (_walkers.isEmpty) return;
    final now = clock.now().toUtc();
    final stale = <String>[];
    for (final entry in _walkers.entries.toList(growable: false)) {
      final residentId = entry.key;
      final walker = entry.value;
      if (now.difference(walker.lastAccepted) > WalkBounds.intentTtl) {
        stale.add(residentId);
        continue;
      }
      final current = await presence.record(residentId);
      if (current.isErr) {
        // 居民被删除/未登记：丢掉意图，不再重试。
        _walkers.remove(residentId);
        continue;
      }
      final record = current.value;
      if (record.spaceId != walker.spaceId &&
          walker.lastPublishedSpaceId != null &&
          record.spaceId != walker.lastPublishedSpaceId) {
        // 行程接管（例如到达拜访）：行走意图作废，避免两个权威打架。
        _walkers.remove(residentId);
        continue;
      }
      final step = walker.intent.speed * WalkBounds.tickInterval.inMilliseconds /
          1000;
      final moving = walker.intent.magnitude >= WalkBounds.minMoveMagnitude;
      final target = _clamp(
        walker.spaceId,
        _effectiveLocation(walker.intent) ?? record.location,
        record.position.x + (moving ? walker.intent.dx * step : 0),
        record.position.z + (moving ? walker.intent.dz * step : 0),
        walker.bounds,
      );
      final yaw = moving ? _yaw(walker.intent) : record.yaw;
      final moved = await presence.move(
        residentId: residentId,
        spaceId: walker.spaceId,
        position: Position(target.x, record.position.y, target.z),
        motion: moving ? PresenceMotion.walk : PresenceMotion.idle,
        location: _effectiveLocation(walker.intent),
        cellId: walker.intent.cellId,
        yaw: yaw,
      );
      // 离线/写失败：冻结该居民（不累加、不补造），下一 tick 再试。
      if (moved.isErr) continue;
      walker.idlePublished = !moving;
      walker.lastPublishedSpaceId = walker.spaceId;
    }
    for (final residentId in stale) {
      final walker = _walkers.remove(residentId);
      if (walker == null || walker.idlePublished) continue;
      final current = await presence.record(residentId);
      if (current.isErr) continue;
      await presence.move(
        residentId: residentId,
        spaceId: current.value.spaceId,
        position: current.value.position,
        motion: PresenceMotion.idle,
        location: _effectiveLocation(walker.intent),
        cellId: walker.intent.cellId,
      );
    }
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
