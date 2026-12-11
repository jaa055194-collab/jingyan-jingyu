/// v2.1 §9.5/E6 AI 世界决策（`AiWorldDecision`）严格解码。
///
/// LLM 只决定「去哪（kind + roomId/spaceId）+ 做什么（LifeActivity）+ 多久」；
/// 绝不输出坐标、路径、门状态或权限结论。解码沿用既有纪律：
/// **非法项整条丢弃，不修复**（参照 `life_plan.dart` 的 plan items 解析）。
/// 本文件只 import ai 模块类型（`life_engine.dart`），不触碰 world 模块。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../life/life_engine.dart' show LifeActivity;

/// 目的地类型白名单。
abstract final class AiWorldDestinationKind {
  static const String room = 'room';
  static const String yard = 'yard';
  static const String street = 'street';
  static const String friendYard = 'friend_yard';
  static const String friendIndoor = 'friend_indoor';

  static const Set<String> all = {room, yard, street, friendYard, friendIndoor};
}

/// 单条决策（已校验）。
final class AiWorldDecisionItem {
  const AiWorldDecisionItem({
    required this.startMinute,
    required this.endMinute,
    required this.activity,
    required this.destinationKind,
    this.spaceId,
    this.roomId,
    this.durationMinutes,
    this.note,
  });

  final int startMinute;
  final int endMinute;
  final LifeActivity activity;
  final String destinationKind;
  final String? spaceId;
  final String? roomId;
  final int? durationMinutes;
  final String? note;
}

/// 一次决策（可多 item；一期只取第一条可执行项）。
final class AiWorldDecision {
  const AiWorldDecision({required this.items, this.visitIntent});

  final List<AiWorldDecisionItem> items;
  final Map<String, Object?>? visitIntent;
}

/// 决策上限。
abstract final class AiWorldDecisionLimits {
  static const int maxItems = 24;
  static const int maxNoteLength = 60;
  static const int maxRoomIdLength = 64;
  static const int maxSpaceIdLength = 64;
  static const int maxVisitIntentKeys = 8;
}

/// 严格解码：JSON 对象 → 决策；非法项丢弃，不修复、不猜。
Result<AiWorldDecision> decodeAiWorldDecision(Object? raw) {
  if (raw is! Map) {
    return err(FailureCode.invalidArgument, 'decision must be an object');
  }
  final itemsRaw = raw['items'];
  if (itemsRaw is! List) {
    return err(FailureCode.invalidArgument, 'decision items must be a list');
  }
  final items = <AiWorldDecisionItem>[];
  for (final entry in itemsRaw) {
    if (items.length >= AiWorldDecisionLimits.maxItems) break;
    final parsed = _decodeItem(entry);
    if (parsed != null) items.add(parsed);
  }

  Map<String, Object?>? visitIntent;
  final visitRaw = raw['visitIntent'];
  if (visitRaw is Map) {
    final map = <String, Object?>{};
    for (final e in visitRaw.entries) {
      final key = e.key;
      if (key is! String ||
          map.length >= AiWorldDecisionLimits.maxVisitIntentKeys) {
        continue;
      }
      map[key] = e.value;
    }
    final host = map['hostOwnerId'];
    final location = map['location'];
    if (host is String &&
        host.length <= AiWorldDecisionLimits.maxSpaceIdLength &&
        location is String &&
        (location == 'yard' || location == 'indoor')) {
      visitIntent = {
        'hostOwnerId': host,
        'location': location,
        if (map['reason'] is String) 'reason': map['reason'],
      };
    }
  }

  if (items.isEmpty && visitIntent == null) {
    return err(FailureCode.invalidArgument, 'decision has no valid items');
  }
  return Ok(AiWorldDecision(items: items, visitIntent: visitIntent));
}

AiWorldDecisionItem? _decodeItem(Object? entry) {
  if (entry is! Map) return null;
  // 坐标/路径/门状态字段出现 → 整条拒绝（LLM 不决定物理与权限）。
  for (final banned in const [
    'x', 'y', 'z', 'position', 'path', 'waypoints', 'graph', 'door', 'doorState',
  ]) {
    if (entry.containsKey(banned)) return null;
  }
  final start = _parseMinute(entry['start']);
  final end = _parseMinute(entry['end']);
  if (start == null || end == null || start < 0 || end > 24 * 60 || end <= start) {
    return null;
  }
  final activityRaw = entry['activity'];
  if (activityRaw is! String) return null;
  final LifeActivity activity;
  try {
    activity = LifeActivity.values.byName(activityRaw);
  } catch (_) {
    return null;
  }
  final destination = entry['destination'];
  if (destination is! Map) return null;
  final kind = destination['kind'];
  if (kind is! String || !AiWorldDestinationKind.all.contains(kind)) {
    return null;
  }
  final spaceId = destination['spaceId'];
  final roomId = destination['roomId'];
  if (spaceId != null &&
      (spaceId is! String ||
          spaceId.length > AiWorldDecisionLimits.maxSpaceIdLength)) {
    return null;
  }
  if (roomId != null &&
      (roomId is! String ||
          roomId.length > AiWorldDecisionLimits.maxRoomIdLength)) {
    return null;
  }
  if (kind == AiWorldDestinationKind.room && roomId is! String) {
    return null;
  }
  final durationRaw = entry['durationMinutes'];
  int? duration;
  if (durationRaw != null) {
    if (durationRaw is! int || durationRaw <= 0 || durationRaw > 24 * 60) {
      return null;
    }
    duration = durationRaw;
  }
  final noteRaw = entry['note'];
  String? note;
  if (noteRaw != null) {
    if (noteRaw is! String ||
        noteRaw.isEmpty ||
        noteRaw.length > AiWorldDecisionLimits.maxNoteLength) {
      return null;
    }
    note = noteRaw;
  }
  return AiWorldDecisionItem(
    startMinute: start,
    endMinute: end,
    activity: activity,
    destinationKind: kind,
    spaceId: spaceId as String?,
    roomId: roomId as String?,
    durationMinutes: duration,
    note: note,
  );
}

/// 解析 `HH:MM` 为当日分钟；非法返回 null。
int? _parseMinute(Object? raw) {
  if (raw is! String) return null;
  final parts = raw.split(':');
  if (parts.length != 2) return null;
  final hour = int.tryParse(parts[0]);
  final minute = int.tryParse(parts[1]);
  if (hour == null || minute == null) return null;
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
  return hour * 60 + minute;
}