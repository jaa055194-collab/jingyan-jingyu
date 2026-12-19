/// v2.1 §9.5/E6 世界上下文构建器：把 [WorldSnapshot] 压成有界提示段（≤1024 字符）。
///
/// 只 import 中立层 DTO（`world_snapshot_port.dart`），不触碰 world 模块。
/// 三档措辞纪律：fact 可直述；derived 加“按布局/据宿主”；intent 只能说“打算/正要去”；
/// unknown/approximate 必须回避（“不知道/没看到”）；只引用快照列出的房间/家具/人物。
library;

import '../../../world_snapshot_port.dart';

/// 世界上下文段上限（字符）。
const int worldContextMaxChars = 1024;

/// 从快照构建有界、带证据纪律的提示段。
String buildWorldContext(
  WorldSnapshot snapshot, {
  int maxChars = worldContextMaxChars,
}) {
  final discipline = '措辞纪律：事实可直接说；派生加“按布局/据宿主”；'
      '意向只能说“打算/正要去”；未知与近似不得当事实。'
      '只引用上面列出的房间、家具与人物；没列出的具体细节不要编造。';
  final buffer = StringBuffer()..writeln('【世界快照 asOf=${snapshot.asOf}】');
  final selfRoom = snapshot.selfRoomId == null ? '' : '，房间 ${snapshot.selfRoomId}';
  buffer.writeln(
    '事实：你现在在空间 ${snapshot.selfSpaceId}$selfRoom，动作 ${snapshot.selfMotion}。',
  );
  if (snapshot.action != null) {
    final action = snapshot.action!;
    // 同一只读投影同时回答出发前/途中/到位后：目标与计划活动一致，当前活动
    // 只在真正开始/完成后才可作为事实陈述；意图不得写成已经发生。
    buffer.writeln('动作只读投影（${action.phase}）：${action.statement}');
    if (action.currentActivity != null) {
      buffer.writeln('事实：当前活动 ${action.currentActivity}。');
    } else if (action.plannedActivity != null) {
      final target = action.targetRoomId == null
          ? ''
          : '，目的地房间 ${action.targetRoomId}';
      buffer.writeln('意向（不是事实）：计划活动 ${action.plannedActivity}$target。');
    }
    final evidence = action.evidence.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('，');
    if (evidence.isNotEmpty) {
      buffer.writeln('动作证据：$evidence。');
    }
  } else {
    if (snapshot.activity != null) {
      buffer.writeln('事实：当前活动 ${snapshot.activity}。');
    }
    if (snapshot.journeyStatus != null) {
      final dest = snapshot.journeyDestinationRoomId == null
          ? ''
          : '（目的地房间 ${snapshot.journeyDestinationRoomId}）';
      buffer.writeln('事实：行程 ${snapshot.journeyStatus}$dest。');
    }
  }
  if (snapshot.rooms.isNotEmpty) {
    final names = snapshot.rooms
        .map((room) => '${room.name}(${room.roomId})')
        .join('、');
    buffer.writeln('事实：家里有房间 $names。');
    final withFurniture = snapshot.rooms
        .where((room) => room.furniture.isNotEmpty)
        .map((room) =>
            '${room.roomId}: ${room.furniture.map((item) => item.itemId).join(',')}')
        .join('；');
    if (withFurniture.isNotEmpty) {
      buffer.writeln('事实：家具清单（assetId 仅引用，不是物品名）$withFurniture。');
    }
  }
  if (snapshot.occupants.isNotEmpty) {
    final people = snapshot.occupants.map((occupant) {
      final room = occupant.roomId == null ? '' : '@${occupant.roomId}';
      final approx = occupant.onlineApproximate ? '(在线为近似值)' : '';
      return '${occupant.residentId}[${occupant.role}]$room$approx';
    }).join('、');
    buffer.writeln('事实：在场者 $people。');
  }
  buffer.writeln(
    '派生：可去房间 ${snapshot.reachableRooms.join('、')}（宿主按布局计算，不是你的断言）。',
  );
  if (snapshot.intent != null) {
    buffer.writeln('意向（不是事实）：计划 ${_intentText(snapshot.intent!)}。');
  }
  if (snapshot.unknown.isNotEmpty) {
    final fields = snapshot.unknown.map((entry) => entry['field']).join('、');
    buffer.writeln('未知（必须说“不知道/没看到”，不得补全）：$fields。');
  }
  buffer.writeln(discipline);
  final text = buffer.toString();
  if (text.length <= maxChars) return text;
  // 有界：超限时截断正文但保留措辞纪律尾部（安全规则不能被截掉）。
  final head = text.substring(0, maxChars - discipline.length - 2);
  return '$head\n$discipline';
}

String _intentText(Map<String, Object?> intent) {
  final activity = intent['activity'];
  final roomId = intent['roomId'];
  final parts = <String>[
    if (activity is String) activity,
    if (roomId is String) '房间 $roomId',
  ];
  return parts.isEmpty ? '（无细节）' : parts.join('，');
}