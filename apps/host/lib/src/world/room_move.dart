/// R3/W1 自家房间移动的目标解析（world 模块；不 import ai 模块）。
///
/// W1 删除旧「中文房名关键字 contains」猜测：活动只映射到 canonical manifest 的稳定
/// roomId；显式 preferredRoomId 必须真实存在于当前布局与 canonical 房间集合。未知活动、
/// 旧布局房间或未知房间一律返回 null（不移动、不编造、不回退旧房序）。
library;

import 'activity_mapping.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';

/// `LifeActivity.name` -> canonical 房间 id（R3/W4 起唯一来源是
/// [worldActivityMappings]；保留本常量供既有调用与测试使用，不另维护第二份表）。
final Map<String, String> roomActivityDestinations =
    Map<String, String>.unmodifiable(<String, String>{
      for (final entry in worldActivityMappings.entries)
        entry.key: entry.value.roomId,
    });

/// 解析活动的目标房间。纯确定性、无 IO、无模型。
String? resolveRoomForActivity(
  String activity,
  List<RoomLayout> rooms, {
  String? preferredRoomId,
  InteriorManifest? manifest,
}) {
  final canonical = manifest ?? InteriorManifest.canonical;
  final ids = <String>{for (final room in rooms) room.roomId};
  if (preferredRoomId != null && preferredRoomId.isNotEmpty) {
    if (!ids.contains(preferredRoomId) || !canonical.rooms.containsKey(preferredRoomId)) {
      return null; // 显式房间不存在：不移动，不落到任何猜测。
    }
    return preferredRoomId;
  }
  final destination = roomActivityDestinations[activity];
  if (destination == null || !ids.contains(destination) || !canonical.rooms.containsKey(destination)) {
    return null;
  }
  return destination;
}
