/// v1.6 室内门权威：owner 自己家可开/关；他人室内门需要有效 indoor 拜访。
///
/// 首片是**进程内**门状态：宿主重启回到 closed，不伪造开门历史；门事件仍写
/// 审计（door.changed / door.denied），不静默。所有同空间动作串行提交，避免
/// 两个页面同时开门产生丢失更新。门状态 repeated action 幂等。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';

enum DoorStatus {
  open('open'),
  closed('closed'),
  locked('locked');

  const DoorStatus(this.wire);
  final String wire;
}

class DoorState {
  const DoorState({
    required this.spaceId,
    required this.doorId,
    required this.status,
    required this.revision,
    required this.updatedAt,
  });

  final String spaceId;
  final String doorId;
  final DoorStatus status;
  final int revision;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => {
    'doorId': doorId,
    'state': status.wire,
    'revision': revision,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

class DoorOutcome {
  const DoorOutcome(this.state, this.changed);
  final DoorState state;
  final bool changed;
}

/// 有界门状态注册表；首片不建表（内存态），但接口与 SQLite presence 共用。
final class DoorRegistry {
  DoorRegistry({this.clock = const SystemClock()});

  final Clock clock;
  final Map<String, DoorState> _byKey = {};
  Future<void>? _tail;

  static const int maxDoorsPerSpace = 64;
  static const int maxSpaces = 1024;

  /// 缺省门状态永远 closed，不泄露房间是否存在。
  DoorState read({required String spaceId, required String doorId}) =>
      _byKey[_key(spaceId, doorId)] ??
      DoorState(
        spaceId: spaceId,
        doorId: doorId,
        status: DoorStatus.closed,
        revision: 0,
        updatedAt: clock.now().toUtc(),
      );

  List<DoorState> list(String spaceId) {
    final list = _byKey.values
        .where((state) => state.spaceId == spaceId)
        .toList()
      ..sort((a, b) => a.doorId.compareTo(b.doorId));
    return List.unmodifiable(list);
  }

  /// 按目标状态设置/切换；[open] 缺省为切换当前状态。
  Future<DoorOutcome> set({
    required String spaceId,
    required String doorId,
    bool? open,
  }) => _run(() async {
    final current = read(spaceId: spaceId, doorId: doorId);
    final next = open == null
        ? (current.status == DoorStatus.open
              ? DoorStatus.closed
              : DoorStatus.open)
        : open
        ? DoorStatus.open
        : DoorStatus.closed;
    if (next == current.status) {
      return DoorOutcome(current, false);
    }
    if (current.revision == 0 && _byKey.length >= maxSpaces) {
      // 有界内存：绝不因门请求无界增长；超过上限保留已登记空间。
      return DoorOutcome(current, false);
    }
    if (list(spaceId).length >= maxDoorsPerSpace && current.revision == 0) {
      return DoorOutcome(current, false);
    }
    final changed = DoorState(
      spaceId: spaceId,
      doorId: doorId,
      status: next,
      revision: current.revision + 1,
      updatedAt: clock.now().toUtc(),
    );
    _byKey[_key(spaceId, doorId)] = changed;
    return DoorOutcome(changed, true);
  });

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

  static String _key(String spaceId, String doorId) => '$spaceId/$doorId';
}
