/// v2.1 §5.6 客户端 world 推送消费控制器。
///
/// 由 runtime 的事件流分发喂入 `world.snapshot`/`world.event` 载荷；本控制器
/// 只做**纯数据收敛**，不触网、不渲染：
/// * 每空间 latest-wins（seq 单调）；`epoch` 变化（宿主重启）整空间重置；
/// * 事件按 `eventId` 有界去重（事件是表现提示，状态以快照收敛）；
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

  factory WorldEvent.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid world event');
    final spaceId = value['spaceId'];
    final seq = value['seq'];
    final eventId = value['eventId'];
    final kind = value['kind'];
    final actorId = value['actorId'];
    if (spaceId is! String ||
        spaceId.isEmpty ||
        seq is! int ||
        eventId is! String ||
        eventId.isEmpty ||
        kind is! String ||
        kind.isEmpty ||
        actorId is! String ||
        actorId.isEmpty) {
      throw const FormatException('Invalid world event');
    }
    String? str(String key) {
      final raw = value[key];
      if (raw == null) return null;
      if (raw is! String) throw const FormatException('Invalid world event');
      return raw;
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

  static const int maxSeenEvents = 256;

  Stream<WorldSnapshot> get snapshots => _snapshots.stream;
  Stream<WorldEvent> get events => _events.stream;

  /// 某空间最近一次快照（无则 null）。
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
      _latest.remove(snap.spaceId);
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
  }

  Future<void> dispose() async {
    await _snapshots.close();
    await _events.close();
  }
}