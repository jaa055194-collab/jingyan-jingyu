/// v2.1 §9.5/E6 自家房间移动的目标解析（world 模块；不 import ai 模块，避免新跨模块边）。
///
/// 一期亲和依据**持久化布局的房间名**（家具 assetId 不透明、语义缺失，见快照
/// `asset_semantics_missing`），不猜物品、不编造房间。匹配不到返回 null（不移动）。
library;

import 'layout_store.dart';

/// 活动名（`LifeActivity.name` 字符串）→ 房间名关键字候选（按序取首个命中）。
/// 仅中文房间名关键字的确定性映射；不是 LLM 判断。
const Map<String, List<String>> roomActivityAffinity = <String, List<String>>{
  'sleeping': <String>['主卧', '次卧', '卧室', '休息舱'],
  'waking': <String>['主卧', '次卧', '卧室', '休息舱'],
  'washing': <String>['客卫', '浴室', '卫生间'],
  'bathing': <String>['浴室', '卫生间', '客卫'],
  'cooking': <String>['厨房'],
  'eating': <String>['厨房', '餐厅', '客厅'],
  'reading': <String>['书房', '工作间', '卧室'],
  'writing': <String>['书房', '工作间', '卧室'],
  'writingDiary': <String>['书房', '卧室'],
  'wateringPlants': <String>['庭院', '门廊', '阳台', '花园', '小院'],
  'tidying': <String>['客厅', '卧室', '正房'],
  'daydreaming': <String>['客厅', '正房', '休息舱'],
  'lookingOutside': <String>['客厅', '卧室', '门廊'],
  'listeningToMusic': <String>['客厅', '卧室', '正房'],
  'waitingForYou': <String>['玄关', '客厅', '正房'],
};

/// 解析活动的目标房间：优先 [preferredRoomId]（必须真实存在于布局），否则按
/// [activity] 的亲和关键字取首个匹配房间；都没有返回 null（不移动、不编造）。
///
/// 纯确定性、无 IO、无模型。房间名匹配用 contains（如「主卧套间」命中「主卧」）。
String? resolveRoomForActivity(
  String activity,
  List<RoomLayout> rooms, {
  String? preferredRoomId,
}) {
  if (preferredRoomId != null && preferredRoomId.isNotEmpty) {
    for (final room in rooms) {
      if (room.roomId == preferredRoomId) return preferredRoomId;
    }
    return null; // 显式指定了不存在的房间：不移动，不落到亲和猜测。
  }
  final keywords = roomActivityAffinity[activity] ?? const <String>[];
  for (final keyword in keywords) {
    for (final room in rooms) {
      if (room.name.contains(keyword)) return room.roomId;
    }
  }
  return null;
}
