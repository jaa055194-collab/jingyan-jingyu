/// R3/W3 门控制权威：占用延迟关门 + 自动结算。
///
/// `WorldModule` 的门路由与 `WorldSyncService` 的门动作/tick 共用本服务，保证
/// 两条入口语义一致：
/// * 开门：清除 `pendingClose`（若存在）并置 open；重复开幂等。
/// * 关门：若 canonical 门洞占用区内还有居民（presence 记录在门洞阈值带 + 玩家
///   半径内），门保持 open、`pendingClose=true`（对象 revision+1），返回
///   `deferred=true` 与 `occupiedBy`；否则立即落 closed。
/// * 自动结算：每个 tick 检查所有 `pendingClose` 门，占用区清空即落 closed
///   （revision+1），由调用方发 `door.changed` + 新快照；仍被占用则继续等待。
/// * 非 canonical 门 id（旧测试 / 非清单门）没有占用区 → 不做延迟，直接开关。
///
/// 门洞占用只看**该空间内**的 presence 记录（原始位置；不是 HTTP 可见性视图）：
/// * 只统计 `location == indoor` 的室内居民（小院/公共/旧记录不算门洞占用）；
/// * 记录带 canonical `cellId` 时还要求该房间与本门相连（`door.connects`），
///   避免恰好落在几何带内但属于其它房间的记录被算作占用；
/// * presence 读取失败（Err）必须 **fail-safe**：关门请求保持 open 并置
///   `pendingClose` 延迟结算，`settlePending` 跳过该门，绝不把「读不到」当作
///   「无人」而直接关门。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';

import 'door_occupancy.dart';
import 'doors.dart';
import 'interior_manifest.dart';
import 'presence.dart';

/// 一次门设置的结果。[occupiedBy] 仅在 `deferred` 且占用可判定时非空；
/// [occupancyUnknown] 表示占用读取失败（fail-safe 保持 open + pendingClose）；
/// [conflict] 表示 CAS 失败（state 为当前权威状态）。
final class DoorControlResult {
  const DoorControlResult({
    required this.state,
    required this.changed,
    this.deferred = false,
    this.occupiedBy = const <String>[],
    this.occupancyUnknown = false,
    this.conflict = false,
  });

  final DoorState state;
  final bool changed;

  /// 关门请求因门洞占用（或占用不可判定）被延迟（门仍 open，state.pendingClose=true）。
  final bool deferred;

  /// 占用门洞的居民 id（稳定排序；仅内部/诊断，路由只回 deferred 不暴露）。
  final List<String> occupiedBy;

  /// 占用读取失败：按 fail-safe 延迟关门（不把 Err 当无人）。
  final bool occupancyUnknown;
  final bool conflict;
}

/// 一次 tick 自动关门的结果（供同步服务发事件 + 审计 + 刷新快照）。
final class DoorAutoClose {
  const DoorAutoClose({
    required this.spaceId,
    required this.doorId,
    required this.state,
    this.requestedBy,
  });

  final String spaceId;
  final String doorId;
  final DoorState state;

  /// 最初发起关门请求的账号（来自 pending 记录；缺省可用空间 id 兜底）。
  final String? requestedBy;
}

final class DoorControlService {
  DoorControlService({
    required this.doors,
    required this.presence,
    InteriorManifest? manifest,
  }) : manifest = manifest ?? InteriorManifest.canonical;

  final DoorRegistry doors;
  final PresenceService presence;
  final InteriorManifest manifest;

  // 串行化整条「读当前 → 占用判定 → 写门」链路：toggle 的目标状态必须在上一次
  // 提交之后求值，否则两个并发切换会合并成一次真实变化（丢失更新）。模块内门
  // 路由、/world/actions 与 tick 共用本服务实例，因此共享这把锁。
  Future<void>? _tail;

  Future<T> _run<T>(Future<T> Function() action) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      if (previous != null) await previous;
      try {
        return await action();
      } finally {
        done.complete();
        if (identical(_tail, done.future)) _tail = null;
      }
    }();
  }

  /// [doorId] 的占用区；非 canonical 门返回 null。
  DoorThreshold? thresholdFor(String doorId) =>
      DoorOccupancyGeometry.thresholdFor(doorId, manifest: manifest);

  /// 当前位于 [doorId] 占用区内的**室内**居民 id（按 residentId 稳定排序，只读
  /// 该空间）。非 canonical 门无占用区 → `Ok([])`；presence 读取失败（返回 Err
  /// 或抛异常）→ `Err`（调用方必须 fail-safe，不得当作无人关门）。
  Future<Result<List<String>>> occupantsInZoneResult({
    required String spaceId,
    required String doorId,
  }) async {
    final threshold = thresholdFor(doorId);
    if (threshold == null) return const Ok<List<String>>(<String>[]);
    final Result<List<PresenceRecord>> positions;
    try {
      positions = await presence.positions(spaceId);
    } catch (_) {
      return err(FailureCode.unavailable, 'positions unavailable');
    }
    if (positions.isErr) return Err(positions.failureOrNull!);
    final door = manifest.doors[doorId];
    final ids = <String>[
      for (final record in positions.value)
        if (record.location == VisitLocation.indoor &&
            (door == null ||
                record.cellId == null ||
                !manifest.rooms.containsKey(record.cellId) ||
                door.connects.contains(record.cellId)) &&
            threshold.contains(record.position.x, record.position.z))
          record.residentId,
    ]..sort();
    return Ok(List<String>.unmodifiable(ids));
  }

  /// 占用居民诊断视图（读取失败时返回空列表；关门/自动结算内部使用
  /// [occupantsInZoneResult] 以区分「无人」与「读不到」并 fail-safe）。
  Future<List<String>> occupantsInZone({
    required String spaceId,
    required String doorId,
  }) async {
    final result = await occupantsInZoneResult(
      spaceId: spaceId,
      doorId: doorId,
    );
    return result.isOk ? result.value : const <String>[];
  }

  /// 设置/切换门状态（开关/延迟关/清除 pending/锁定）。[expectedRevision] 可选 CAS。
  ///
  /// R3/W5：[locked] 非空时走权威锁定/解锁（`true`→locked、`false`→closed），
  /// 不做占用延迟关门；locked 门不会被缺省 toggle 或 `open:true` 打开。
  Future<DoorControlResult> set({
    required String spaceId,
    required String doorId,
    bool? open,
    bool? locked,
    int? expectedRevision,
    String? actorId,
  }) => _run(() async {
    final current = doors.read(spaceId: spaceId, doorId: doorId);
    if (expectedRevision != null && expectedRevision != current.revision) {
      return DoorControlResult(state: current, changed: false, conflict: true);
    }
    if (locked != null) {
      final outcome = await doors.set(
        spaceId: spaceId,
        doorId: doorId,
        locked: locked,
        expectedRevision: expectedRevision,
        pendingClose: false,
        pendingRequestedBy: null,
      );
      return DoorControlResult(
        state: outcome.state,
        changed: outcome.changed,
        conflict: outcome.conflict,
      );
    }
    // 缺省 toggle：open 状态的延迟关门按「关」处理。
    final wantOpen = open ?? current.status != DoorStatus.open;
    if (wantOpen) {
      // locked 门不可被打开：保持 locked（无真实变化，不写事件）。
      if (current.status == DoorStatus.locked) {
        return DoorControlResult(state: current, changed: false);
      }
      final outcome = await doors.set(
        spaceId: spaceId,
        doorId: doorId,
        open: true,
        expectedRevision: expectedRevision,
        pendingClose: false,
      );
      return DoorControlResult(
        state: outcome.state,
        changed: outcome.changed,
        conflict: outcome.conflict,
      );
    }
    // 关门请求：已 closed 直接幂等返回（不留 pending）；locked 保持 locked。
    if (current.status != DoorStatus.open) {
      return DoorControlResult(state: current, changed: false);
    }
    final occupied = await occupantsInZoneResult(
      spaceId: spaceId,
      doorId: doorId,
    );
    final unknown = occupied.isErr;
    final occupiedBy = occupied.isOk ? occupied.value : const <String>[];
    // 有人占用 或 占用读取失败（fail-safe）：门保持 open + pendingClose，由后续
    // tick 在能确认无人时再自动关闭；绝不把读不到当成无人直接关门。
    if (unknown || occupiedBy.isNotEmpty) {
      final outcome = await doors.set(
        spaceId: spaceId,
        doorId: doorId,
        open: true,
        expectedRevision: expectedRevision,
        pendingClose: true,
        pendingRequestedBy: actorId,
      );
      return DoorControlResult(
        state: outcome.state,
        changed: outcome.changed,
        deferred: true,
        occupiedBy: occupiedBy,
        occupancyUnknown: unknown,
        conflict: outcome.conflict,
      );
    }
    final outcome = await doors.set(
      spaceId: spaceId,
      doorId: doorId,
      open: false,
      expectedRevision: expectedRevision,
      pendingClose: false,
      pendingRequestedBy: null,
    );
    return DoorControlResult(
      state: outcome.state,
      changed: outcome.changed,
      conflict: outcome.conflict,
    );
  });

  /// tick 自动结算：对所有 `pendingClose` 门，占用区清空即落 closed。
  /// 返回本次自动关门的门列表（稳定按 spaceId/doorId 排序）；仍被占用则跳过。
  Future<List<DoorAutoClose>> settlePending() async {
    final pending = doors.pendingDoors().toList()
      ..sort((a, b) {
        final bySpace = a.spaceId.compareTo(b.spaceId);
        return bySpace != 0 ? bySpace : a.doorId.compareTo(b.doorId);
      });
    final results = <DoorAutoClose>[];
    for (final state in pending) {
      final occupied = await occupantsInZoneResult(
        spaceId: state.spaceId,
        doorId: state.doorId,
      );
      // 读取失败：fail-safe 保持 open + pendingClose，下一 tick 重试。
      if (occupied.isErr || occupied.value.isNotEmpty) continue;
      // CAS 到 pending 时的 revision：期间若有人重新开门/再次操作则放弃本次
      // 自动关门（下一 tick 以最新对象状态重新评估）。
      final outcome = await doors.set(
        spaceId: state.spaceId,
        doorId: state.doorId,
        open: false,
        expectedRevision: state.revision,
        pendingClose: false,
        pendingRequestedBy: null,
      );
      if (outcome.conflict || !outcome.changed) continue;
      results.add(
        DoorAutoClose(
          spaceId: state.spaceId,
          doorId: state.doorId,
          state: outcome.state,
          requestedBy: state.pendingRequestedBy,
        ),
      );
    }
    return results;
  }
}
