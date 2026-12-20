/// v1.6 室内门权威：owner 自己家可开/关；他人室内门需要有效 indoor 拜访。
///
/// R3/W3 起门状态是**持久化对象**（SQLite 实现见 `sqlite_doors.dart`，内存
/// [DoorRegistry] 仍是既有测试与未装配 SQLite 时的默认实现）：
/// * 每个 `(spaceId, doorId)` 有持久、单调递增的 `revision`（对象版本，任何
///   状态或 pending 标记变化都 +1；首次缺省为 0 = 从未落库的 closed）。
/// * 关门时若门洞阈值区（见 `door_occupancy.dart`）内有居民，门保持 open 并记录
///   `pendingClose`，由 tick 在下一拍清空后自动关闭（`DoorControlService`）。
/// * 所有同空间动作串行提交，避免两个页面同时开门产生丢失更新；门状态 repeated
///   action 幂等（状态与 pending 均未变时 revision 不变）。
/// * 门事件仍写审计（door.changed / door.denied），不静默。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';

enum DoorStatus {
  open('open'),
  closed('closed'),
  locked('locked');

  const DoorStatus(this.wire);
  final String wire;

  static DoorStatus? tryParse(String wire) {
    for (final status in values) {
      if (status.wire == wire) return status;
    }
    return null;
  }
}

class DoorState {
  const DoorState({
    required this.spaceId,
    required this.doorId,
    required this.status,
    required this.revision,
    required this.updatedAt,
    this.pendingClose = false,
    this.pendingRequestedBy,
    this.pendingSince,
  });

  final String spaceId;
  final String doorId;
  final DoorStatus status;

  /// 持久单调对象版本：任何状态/`pendingClose` 变化都 +1；缺省未落库门为 0。
  final int revision;
  final DateTime updatedAt;

  /// 关门请求因门洞占用被延迟：门仍为 open，tick 清空后自动落 closed。
  final bool pendingClose;
  final String? pendingRequestedBy;
  final DateTime? pendingSince;

  Map<String, Object?> toJson() => {
    'doorId': doorId,
    'state': status.wire,
    'revision': revision,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (pendingClose) 'pendingClose': true,
  };
}

/// 一次门写入的结果。[changed] 仅当状态或 pending 标记真实变化（revision+1）。
/// [conflict] 表示带 `expectedRevision` 的 CAS 失败（调用方应返回 409）。
class DoorOutcome {
  const DoorOutcome(this.state, this.changed, {this.conflict = false});
  final DoorState state;
  final bool changed;
  final bool conflict;
}

/// 有界门状态对象仓库；接口与 SQLite 实现（`SqliteDoorRegistry`）共用。
///
/// 内存实现是既有测试与未装配 SQLite 时的默认实现。`revision` 语义与 SQLite
/// 实现一致；`expectedRevision` 为可选 CAS（不匹配返回 [DoorOutcome.conflict]，
/// 不写任何状态）。
class DoorRegistry {
  DoorRegistry({this.clock = const SystemClock()});

  final Clock clock;
  final Map<String, DoorState> _byKey = {};
  Future<void>? _tail;

  static const int maxDoorsPerSpace = 64;
  static const int maxSpaces = 1024;

  /// 缺省门状态永远 closed，不泄露房间是否存在。
  DoorState read({required String spaceId, required String doorId}) =>
      _byKey[keyOf(spaceId, doorId)] ?? _unset(spaceId, doorId);

  List<DoorState> list(String spaceId) {
    final list =
        _byKey.values.where((state) => state.spaceId == spaceId).toList()
          ..sort((a, b) => a.doorId.compareTo(b.doorId));
    return List.unmodifiable(list);
  }

  /// 全部已登记门（有界；SQLite 实现从持久化行加载到缓存）。
  List<DoorState> all() => List<DoorState>.unmodifiable(_byKey.values);

  /// 有 pending 关门的门（tick 自动关门候选）。
  List<DoorState> pendingDoors() => List<DoorState>.unmodifiable(
    _byKey.values.where((state) => state.pendingClose),
  );

  /// 宿主启动时加载持久化状态；内存实现无操作，SQLite 实现读取 `world_doors`。
  Future<void> loadPersisted() async {}

  DoorState _unset(String spaceId, String doorId) => DoorState(
    spaceId: spaceId,
    doorId: doorId,
    status: DoorStatus.closed,
    revision: 0,
    updatedAt: clock.now().toUtc(),
  );

  /// 按目标状态设置/切换；[open] 缺省为切换当前状态（仅 open/closed 之间）。
  ///
  /// * [expectedRevision]：CAS 对象版本（缺省不做 CAS）。
  /// * [pendingClose]：延迟关门标记；门变 open 时缺省保留原标记，变 closed 时
  ///   总是清除。
  /// * [locked]（R3/W5）：`true` → `locked`；`false` → 解锁回 `closed`。与
  ///   [open] 互斥（同时给出由调用方拒绝，此处锁定优先）。**locked 是持久权威
  ///   状态**：缺省 open 切换与 `open:true` 都不能把 locked 门打开（状态不变）；
  ///   `open:false` 也保持 locked（仍不可通行）。
  Future<DoorOutcome> set({
    required String spaceId,
    required String doorId,
    bool? open,
    bool? locked,
    int? expectedRevision,
    bool? pendingClose,
    String? pendingRequestedBy,
  }) => serialized(() async {
    final current = read(spaceId: spaceId, doorId: doorId);
    if (expectedRevision != null && expectedRevision != current.revision) {
      return DoorOutcome(current, false, conflict: true);
    }
    final DoorStatus nextStatus;
    if (locked != null) {
      nextStatus = locked ? DoorStatus.locked : DoorStatus.closed;
    } else if (open == null) {
      nextStatus = switch (current.status) {
        DoorStatus.open => DoorStatus.closed,
        // locked 不可被 toggle 打开（保持 locked，幂等无变化）。
        DoorStatus.locked => DoorStatus.locked,
        DoorStatus.closed => DoorStatus.open,
      };
    } else if (open) {
      // open:true 不能打开 locked 门；其余置 open。
      nextStatus = current.status == DoorStatus.locked
          ? DoorStatus.locked
          : DoorStatus.open;
    } else {
      // 关门：locked 门保持 locked（仍不可通行）；其余置 closed。
      nextStatus = current.status == DoorStatus.locked
          ? DoorStatus.locked
          : DoorStatus.closed;
    }
    final nextPending = nextStatus == DoorStatus.open
        ? (pendingClose ?? current.pendingClose)
        : false;
    final pendingChanged = nextPending != current.pendingClose;
    if (nextStatus == current.status && !pendingChanged) {
      return DoorOutcome(current, false);
    }
    if (current.revision == 0) {
      // 有界存储：绝不因门请求无界增长；超过上限保留已登记空间/门。
      final spaces = <String>{for (final state in all()) state.spaceId};
      if (!spaces.contains(spaceId) && spaces.length >= maxSpaces) {
        return DoorOutcome(current, false);
      }
      if (list(spaceId).length >= maxDoorsPerSpace) {
        return DoorOutcome(current, false);
      }
    }
    final now = clock.now().toUtc();
    final nextRequestedBy = nextPending
        ? (pendingChanged
              ? pendingRequestedBy
              : (pendingRequestedBy ?? current.pendingRequestedBy))
        : null;
    final changed = DoorState(
      spaceId: spaceId,
      doorId: doorId,
      status: nextStatus,
      revision: current.revision + 1,
      updatedAt: now,
      pendingClose: nextPending,
      pendingRequestedBy: nextRequestedBy,
      pendingSince: nextPending
          ? (pendingChanged ? now : current.pendingSince)
          : null,
    );
    await persist(changed);
    return DoorOutcome(changed, true);
  });

  /// 落库钩子：内存实现写进程内表；SQLite 实现写 `world_doors` 并更新缓存。
  Future<void> persist(DoorState state) async {
    _byKey[keyOf(state.spaceId, state.doorId)] = state;
  }

  /// 串行化所有门写入（同空间/跨空间统一排队，避免丢失更新）。
  Future<T> serialized<T>(Future<T> Function() action) {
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

  static String keyOf(String spaceId, String doorId) => '$spaceId/$doorId';
}
