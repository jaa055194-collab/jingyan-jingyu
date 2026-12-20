/// v2.1 §5.6 客户端 world 推送消费控制器。
///
/// 由 runtime 的事件流分发喂入 `world.snapshot`/`world.event` 载荷；本控制器
/// 只做**纯数据收敛**，不触网、不渲染：
/// * 每空间 latest-wins（seq 单调）；`epoch` 变化（宿主重启）整空间重置；
/// * 事件按 `eventId` 有界去重，去重表按 `epoch` 分桶（事件是表现提示，状态以
///   快照收敛）；
/// * 撤权终止帧（`revoked: true`）立即把该空间从 latest 移除，并原样广播该帧供
///   监听者清场；
/// * 解析失败一律丢弃该帧（严格口径，绝不把半成品放进场景）。
///
/// 3D 页订阅 [snapshots] 把居民喂进既有 presence 桥接；推送不可用时页面继续
/// 走 HTTP 轮询降级路径（见 street3d_screen）。
library;

import 'dart:async';
import 'dart:collection';

import '../../net/world_api.dart';

/// 一条 world 离散事件（表现提示）。
class WorldEvent {
  const WorldEvent({
    required this.spaceId,
    required this.seq,
    required this.eventId,
    required this.kind,
    required this.actorId,
    this.targetId,
    this.visitId,
    this.doorId,
    this.reason,
    this.epoch,
    this.objectId,
    this.objectRevision,
    this.claimId,
  });

  final String spaceId;
  final int seq;
  final String eventId;
  final String kind;
  final String actorId;
  final String? targetId;
  final String? visitId;
  final String? doorId;
  final String? reason;

  /// R3/W5 对象事件（`seat.occupied`/`seat.released`/`object.changed`）的可选
  /// 对象字段；不含占用者身份。旧宿主缺省为 null。
  final String? objectId;
  final int? objectRevision;
  final String? claimId;

  /// R3/W2 可选：宿主进程 epoch（1–64 字符）。新宿主的事件都带它，`eventId`
  /// 内含 epoch 因而跨重启唯一；旧宿主不带时为 null（legacy 去重桶）。
  final String? epoch;

  factory WorldEvent.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid world event');
    final spaceId = value['spaceId'];
    final seq = value['seq'];
    final eventId = value['eventId'];
    final kind = value['kind'];
    final actorId = value['actorId'];
    final epochRaw = value['epoch'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        seq is! int ||
        eventId is! String ||
        eventId.isEmpty ||
        kind is! String ||
        kind.isEmpty ||
        actorId is! String ||
        actorId.isEmpty ||
        (epochRaw != null &&
            (epochRaw is! String ||
                epochRaw.isEmpty ||
                epochRaw.length > 64))) {
      throw const FormatException('Invalid world event');
    }
    String? str(String key) {
      final raw = value[key];
      if (raw == null) return null;
      if (raw is! String) throw const FormatException('Invalid world event');
      return raw;
    }

    final objectId = value['objectId'];
    final objectRevision = value['objectRevision'];
    final claimId = value['claimId'];
    if ((objectId != null &&
            (objectId is! String || objectId.isEmpty || objectId.length > 64)) ||
        (objectRevision != null &&
            (objectRevision is! int || objectRevision < 0)) ||
        (claimId != null &&
            (claimId is! String || claimId.isEmpty || claimId.length > 64))) {
      throw const FormatException('Invalid world event');
    }
    return WorldEvent(
      spaceId: spaceId,
      seq: seq,
      eventId: eventId,
      kind: kind,
      actorId: actorId,
      targetId: str('targetId'),
      visitId: str('visitId'),
      doorId: str('doorId'),
      reason: str('reason'),
      epoch: epochRaw as String?,
      objectId: objectId as String?,
      objectRevision: objectRevision as int?,
      claimId: claimId as String?,
    );
  }
}

/// world 推送收敛控制器（runtime 持有，3D 页订阅）。
class WorldSyncController {
  final Map<String, WorldSnapshot> _latest = <String, WorldSnapshot>{};
  final Map<String, String> _epoch = <String, String>{};
  final StreamController<WorldSnapshot> _snapshots =
      StreamController<WorldSnapshot>.broadcast();
  final StreamController<WorldEvent> _events =
      StreamController<WorldEvent>.broadcast();
  final LinkedHashMap<String, bool> _seenEvents = LinkedHashMap<String, bool>();

  /// R3/W2：事件去重表当前所属的 epoch（null 表示尚未见到带 epoch 的事件）。
  String? _eventEpoch;

  static const int maxSeenEvents = 256;

  Stream<WorldSnapshot> get snapshots => _snapshots.stream;
  Stream<WorldEvent> get events => _events.stream;

  /// 某空间最近一次快照（无则 null）。撤权后该空间不再保留快照。
  WorldSnapshot? latest(String spaceId) => _latest[spaceId];

  Iterable<String> get watchedSpaces => _latest.keys;

  void acceptSnapshot(Map<String, Object?> payload) {
    final WorldSnapshot snap;
    try {
      snap = WorldSnapshot.fromJson(payload);
    } on FormatException {
      return;
    }
    final prevEpoch = _epoch[snap.spaceId];
    if (prevEpoch != null && prevEpoch != snap.epoch) {
      // 宿主重启：丢弃旧空间状态，按新 epoch 全量重建（不补造中间轨迹）。
      // 事件去重表也按 epoch 分桶：旧进程的 eventId 不再约束新进程的事件。
      _latest.remove(snap.spaceId);
      _seenEvents.clear();
      _eventEpoch = snap.epoch;
    }
    if (snap.revoked) {
      // 撤权终止帧：内景立即清空，不作为正常场景保留在 latest（latest() 与
      // watchedSpaces 都不再包含该空间），并清掉该空间的 epoch 跟踪，使之后的
      // 新订阅/新 epoch 快照按全新状态接受。终止帧仍广播到 [snapshots]，让
      // 监听者能立刻清场（此时 latest(spaceId) 已是 null）；监听者若只读
      // latest 也会看到空间消失。
      _latest.remove(snap.spaceId);
      _epoch.remove(snap.spaceId);
      if (!_snapshots.isClosed) _snapshots.add(snap);
      return;
    }
    _epoch[snap.spaceId] = snap.epoch;
    final prev = _latest[snap.spaceId];
    if (prev != null && prev.epoch == snap.epoch && snap.seq <= prev.seq) {
      return; // latest-wins：旧/重复帧丢弃
    }
    _latest[snap.spaceId] = snap;
    if (!_snapshots.isClosed) _snapshots.add(snap);
  }

  void acceptEvent(Map<String, Object?> payload) {
    final WorldEvent event;
    try {
      event = WorldEvent.fromJson(payload);
    } on FormatException {
      return;
    }
    // epoch 变化（宿主重启）后事件身份重新计数：清空旧桶的去重表再记录。
    // 不带 epoch 的旧宿主事件不触发切换，沿用当前去重表。
    if (event.epoch != null && event.epoch != _eventEpoch) {
      _seenEvents.clear();
      _eventEpoch = event.epoch;
    }
    if (_seenEvents.containsKey(event.eventId)) return;
    _seenEvents[event.eventId] = true;
    if (_seenEvents.length > maxSeenEvents) {
      _seenEvents.remove(_seenEvents.keys.first);
    }
    if (!_events.isClosed) _events.add(event);
  }

  /// 账号/会话切换时清空（不跨会话保留他人位置）。
  void reset() {
    _latest.clear();
    _epoch.clear();
    _seenEvents.clear();
    _eventEpoch = null;
  }

  Future<void> dispose() async {
    await _snapshots.close();
    await _events.close();
  }
}