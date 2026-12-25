/// v2.1 §9.5/E6 世界上下文构建器：把 [WorldSnapshot] 压成有界提示段。
///
/// PR-2C-3：上限按 **最终提示会占用的 UTF-8 字节** 计算（[worldContextMaxBytes]），
/// 不再按字符 `substring` 截断。超限时按优先级**整行取舍**：事实/在场者/未知与
/// 措辞纪律（P0/P1）优先，房间/派生/意向其次，家具清单与动作证据最后；绝不切
/// 半行、不切坏多字节字符或 emoji。
///
/// 只 import 中立层 DTO（`world_snapshot_port.dart`），不触碰 world 模块。
/// 三档措辞纪律：fact 可直述；derived 加“按布局/据宿主”；intent 只能说“打算/正要去”；
/// unknown/approximate 必须回避（“不知道/没看到”）；只引用快照列出的房间/家具/人物。
library;

import 'dart:convert';

import '../../../world_snapshot_port.dart';

/// 世界上下文段上限（UTF-8 字节，PR-2C-3 统一真实字节口径）。
const int worldContextMaxBytes = 1024;

/// 从快照构建有界、带证据纪律的提示段。
///
/// 固定保留头部与措辞纪律尾部；其余每一行是整项，按优先级尝试装入
/// [maxBytes]（UTF-8 字节，包含换行分隔符）。放不下的整行丢弃，不截断文本。
String buildWorldContext(
  WorldSnapshot snapshot, {
  int maxBytes = worldContextMaxBytes,
}) {
  const discipline = '措辞纪律：事实可直接说；派生加“按布局/据宿主”；'
      '意向只能说“打算/正要去”；未知与近似不得当事实。'
      '只引用上面列出的房间、家具与人物；没列出的具体细节不要编造。';
  final header = '【世界快照 asOf=${snapshot.asOf}】';
  final lines = <_WorldLine>[];

  // P1：当前合法事实（自身位置、当前动作/活动/行程、在场者、未知项）。
  final selfRoom = snapshot.selfRoomId == null ? '' : '，房间 ${snapshot.selfRoomId}';
  lines.add(
    _WorldLine(
      _WorldPriority.p1,
      '事实：你现在在空间 ${snapshot.selfSpaceId}$selfRoom，动作 ${snapshot.selfMotion}。',
    ),
  );
  if (snapshot.action != null) {
    final action = snapshot.action!;
    // 同一只读投影同时回答出发前/途中/到位后：目标与计划活动一致，当前活动
    // 只在真正开始/完成后才可作为事实陈述；意图不得写成已经发生。
    lines.add(
      _WorldLine(
        _WorldPriority.p1,
        '动作只读投影（${action.phase}）：${action.statement}',
      ),
    );
    if (action.currentActivity != null) {
      lines.add(
        _WorldLine(_WorldPriority.p1, '事实：当前活动 ${action.currentActivity}。'),
      );
    } else if (action.plannedActivity != null) {
      final target = action.targetRoomId == null
          ? ''
          : '，目的地房间 ${action.targetRoomId}';
      lines.add(
        _WorldLine(
          _WorldPriority.p2,
          '意向（不是事实）：计划活动 ${action.plannedActivity}$target。',
        ),
      );
    }
    final evidence = action.evidence.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('，');
    if (evidence.isNotEmpty) {
      lines.add(
        _WorldLine(_WorldPriority.p3, '动作证据：$evidence。'),
      );
    }
  } else {
    if (snapshot.activity != null) {
      lines.add(
        _WorldLine(_WorldPriority.p1, '事实：当前活动 ${snapshot.activity}。'),
      );
    }
    if (snapshot.journeyStatus != null) {
      final dest = snapshot.journeyDestinationRoomId == null
          ? ''
          : '（目的地房间 ${snapshot.journeyDestinationRoomId}）';
      lines.add(
        _WorldLine(_WorldPriority.p1, '事实：行程 ${snapshot.journeyStatus}$dest。'),
      );
    }
  }
  if (snapshot.rooms.isNotEmpty) {
    final names = snapshot.rooms
        .map((room) => '${room.name}(${room.roomId})')
        .join('、');
    lines.add(
      _WorldLine(_WorldPriority.p2, '事实：家里有房间 $names。'),
    );
    final withFurniture = snapshot.rooms
        .where((room) => room.furniture.isNotEmpty)
        .map(
          (room) =>
              '${room.roomId}: ${room.furniture.map((item) => item.itemId).join(',')}',
        )
        .join('；');
    if (withFurniture.isNotEmpty) {
      lines.add(
        _WorldLine(
          _WorldPriority.p3,
          '事实：家具清单（assetId 仅引用，不是物品名）$withFurniture。',
        ),
      );
    }
  }
  if (snapshot.occupants.isNotEmpty) {
    final people = snapshot.occupants.map((occupant) {
      final room = occupant.roomId == null ? '' : '@${occupant.roomId}';
      final approx = occupant.onlineApproximate ? '(在线为近似值)' : '';
      return '${occupant.residentId}[${occupant.role}]$room$approx';
    }).join('、');
    lines.add(_WorldLine(_WorldPriority.p1, '事实：在场者 $people。'));
  }
  lines.add(
    _WorldLine(
      _WorldPriority.p2,
      '派生：可去房间 ${snapshot.reachableRooms.join('、')}（宿主按布局计算，不是你的断言）。',
    ),
  );
  if (snapshot.intent != null) {
    lines.add(
      _WorldLine(
        _WorldPriority.p2,
        '意向（不是事实）：计划 ${_intentText(snapshot.intent!)}。',
      ),
    );
  }
  if (snapshot.unknown.isNotEmpty) {
    final fields = snapshot.unknown.map((entry) => entry['field']).join('、');
    lines.add(
      _WorldLine(
        _WorldPriority.p1,
        '未知（必须说“不知道/没看到”，不得补全）：$fields。',
      ),
    );
  }

  String render(Set<int> selected) {
    final buffer = StringBuffer()
      ..writeln(header);
    for (var i = 0; i < lines.length; i++) {
      if (selected.contains(i)) buffer.writeln(lines[i].text);
    }
    buffer.writeln(discipline);
    return buffer.toString();
  }

  // 头部 + 措辞纪律是安全底线，任何预算下都保留；然后按 P1→P2→P3 整行尝试。
  final selected = <int>{};
  for (final priority in _WorldPriority.values) {
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].priority != priority) continue;
      selected.add(i);
      if (utf8.encode(render(selected)).length > maxBytes) {
        selected.remove(i);
      }
    }
  }
  return render(selected);
}

enum _WorldPriority { p1, p2, p3 }

final class _WorldLine {
  const _WorldLine(this.priority, this.text);
  final _WorldPriority priority;
  final String text;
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
