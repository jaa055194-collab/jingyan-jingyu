/// AI 世界状态快照的中立端口与 DTO（lib 根中立层，避免 ai→world 跨模块边）。
///
/// 架构约束：`tool/architecture/check_imports.py` 禁止 `src/` 下新增跨模块 import。
/// ai 模块要读世界状态（presence/layout/visits），world 模块要提供实现——两侧都只
/// 依赖本中立层（与 `world_frame_sink.dart`、`message_event_publisher.dart` 同构）。
/// 本文件只含**纯数据 DTO + 端口接口**，不 import 任何 world/ai 实现类型。
///
/// 证据四级（NFR-08）：fact/derived/intent/unknown(+approximate)；快照字段一律
/// world-type-free（只含基本类型与本层 DTO），故可安全放在中立层。
library;

import 'package:jingyu_core/jingyu_core.dart';

/// 证据等级。
enum WorldEvidence {
  fact('fact'),
  derived('derived'),
  intent('intent'),
  unknown('unknown'),
  approximate('approximate');

  const WorldEvidence(this.wire);
  final String wire;
}

/// 快照数量上限（体积有界由注入段 ≤1024 字符另行保证）。
abstract final class WorldSnapshotLimits {
  /// W1 canonical 室内清单固定 12 区；快照必须完整列出，不再把后 4 区截断。
  static const int maxRooms = 12;
  static const int maxFurniturePerRoom = 8;
  static const int maxOccupants = 8;
  static const int maxUnknownEntries = 8;
}

/// R3/W4 私密动作集合与公开标签（中立共享常量；世界映射表与生活展示同口径）。
const Set<String> privateLifeActivities = <String>{
  'sleeping',
  'waking',
  'washing',
  'bathing',
  'writingDiary',
};

const Map<String, String> lifeActivityPublicLabels = <String, String>{
  'sleeping': '休息',
  'waking': '休息',
  'washing': '私人时间',
  'bathing': '私人时间',
  'writingDiary': '私人时间',
};

/// 非特权/公开展示用活动标签：私密动作只返回通用标签，不泄露真实动作。
String publicLifeActivityLabel(String activity, {String? actualLabel}) {
  if (privateLifeActivities.contains(activity)) {
    return lifeActivityPublicLabels[activity] ?? '私人时间';
  }
  return actualLabel ?? activity;
}

/// 一件家具（fact；assetId 是不透明素材引用，语义缺失进 unknown）。
class WorldSnapshotFurniture {
  const WorldSnapshotFurniture({required this.itemId, required this.assetId});
  final String itemId;
  final String assetId;
  Map<String, Object?> toJson() => {'itemId': itemId, 'assetId': assetId};
}

/// 一个房间（fact）。
class WorldSnapshotRoom {
  const WorldSnapshotRoom({
    required this.roomId,
    required this.name,
    required this.furniture,
    this.truncatedFurniture = 0,
  });

  final String roomId;
  final String name;
  final List<WorldSnapshotFurniture> furniture;
  final int truncatedFurniture;

  Map<String, Object?> toJson() => {
        'roomId': roomId,
        'name': name,
        'furniture': [for (final item in furniture) item.toJson()],
        if (truncatedFurniture > 0) 'truncatedFurniture': truncatedFurniture,
      };
}

/// 一名在场者（fact；role 为宿主侧派生分类）。
class WorldSnapshotOccupant {
  const WorldSnapshotOccupant({
    required this.residentId,
    required this.role,
    required this.motion,
    this.roomId,
    this.status,
    this.onlineApproximate = false,
  });

  final String residentId;
  final String role;
  final String motion;
  final String? roomId;
  final String? status;
  final bool onlineApproximate;

  Map<String, Object?> toJson() => {
        'residentId': residentId,
        'role': role,
        'motion': motion,
        if (roomId != null) 'roomId': roomId,
        if (status != null) 'status': status,
        if (onlineApproximate) 'onlineApproximate': true,
      };
}

/// 宿主动作实例的只读事实投影（中立 DTO，world-type-free）。
///
/// 出发前/途中/到位后同一问题只读同一投影：目标与计划活动一致；当前活动只在
/// 真正 `acting`/`completed` 后非空且证据为 fact；私密动作对非特权视图脱敏。
class WorldSnapshotAction {
  const WorldSnapshotAction({
    required this.actionId,
    required this.state,
    required this.phase,
    required this.currentRoomId,
    required this.targetRoomId,
    required this.plannedActivity,
    required this.currentActivity,
    required this.arrived,
    required this.performing,
    required this.redacted,
    required this.publicLabel,
    required this.evidence,
    required this.statement,
  });

  final String? actionId;
  final String state;
  final String phase;
  final String? currentRoomId;
  final String? targetRoomId;
  final String? plannedActivity;
  final String? currentActivity;
  final bool arrived;
  final bool performing;
  final bool redacted;
  final String? publicLabel;
  final Map<String, String> evidence;
  final String statement;

  Map<String, Object?> toJson() => {
        'actionId': actionId,
        'state': state,
        'phase': phase,
        if (currentRoomId != null) 'currentRoomId': currentRoomId,
        if (targetRoomId != null) 'targetRoomId': targetRoomId,
        if (plannedActivity != null) 'plannedActivity': plannedActivity,
        if (currentActivity != null) 'currentActivity': currentActivity,
        'arrived': arrived,
        'performing': performing,
        'redacted': redacted,
        if (publicLabel != null) 'publicLabel': publicLabel,
        'evidence': evidence,
        'statement': statement,
      };
}

/// AI 可读世界快照（只读投影，world-type-free）。
class WorldSnapshot {
  const WorldSnapshot({
    required this.asOf,
    required this.selfResidentId,
    required this.selfSpaceId,
    required this.selfMotion,
    required this.rooms,
    required this.occupants,
    required this.visitActiveCount,
    required this.visitCapacity,
    required this.reachableRooms,
    this.selfRoomId,
    this.activity,
    this.journeyStatus,
    this.journeyDestinationRoomId,
    this.layoutVersion,
    this.lastTimeInRoom,
    this.intent,
    this.action,
    this.unknown = const <Map<String, Object?>>[],
  });

  final String asOf;
  final String selfResidentId;
  final String selfSpaceId;
  final String selfMotion;
  final String? selfRoomId;
  final String? activity;
  final String? journeyStatus;
  final String? journeyDestinationRoomId;
  final int? layoutVersion;
  final String? lastTimeInRoom;
  final List<WorldSnapshotRoom> rooms;
  final List<WorldSnapshotOccupant> occupants;
  final int visitActiveCount;
  final int visitCapacity;
  final List<String> reachableRooms;
  final Map<String, Object?>? intent;
  final WorldSnapshotAction? action;
  final List<Map<String, Object?>> unknown;

  Map<String, Object?> toJson() => {
        'kind': 'world_snapshot',
        'asOf': asOf,
        'self': {
          'residentId': selfResidentId,
          'spaceId': selfSpaceId,
          'motion': selfMotion,
          if (selfRoomId != null) 'roomId': selfRoomId,
          if (activity != null) 'activity': activity,
          if (journeyStatus != null)
            'journey': {
              'status': journeyStatus,
              if (journeyDestinationRoomId != null)
                'destinationRoomId': journeyDestinationRoomId,
            },
        },
        'home': {
          'spaceId': selfSpaceId,
          if (layoutVersion != null) 'layoutVersion': layoutVersion,
          'rooms': [for (final room in rooms) room.toJson()],
        },
        'occupants': [for (final occupant in occupants) occupant.toJson()],
        'visits': {
          'activeCount': visitActiveCount,
          'capacity': visitCapacity,
        },
        'reachable': {'rooms': reachableRooms},
        if (intent != null) 'intent': intent,
        if (action != null) 'action': action!.toJson(),
        'unknown': unknown,
        'evidence': {
          'self': WorldEvidence.fact.wire,
          'home': WorldEvidence.fact.wire,
          'occupants': WorldEvidence.fact.wire,
          'reachable': WorldEvidence.derived.wire,
          'intent': WorldEvidence.intent.wire,
          'action': WorldEvidence.fact.wire,
          'unknown': WorldEvidence.unknown.wire,
        },
      };
}

/// 世界快照端口（world 模块实现并经 HostServices 提供；ai 模块只依赖本接口）。
abstract interface class WorldSnapshotPort {
  /// 构造某 AI（住主人别墅，一期口径）的只读世界快照。
  Future<Result<WorldSnapshot>> snapshotFor({
    required String ownerId,
    required String selfResidentId,
    String? activity,
    Map<String, Object?>? intent,
    Map<String, String> roles,
    Set<String> onlineApproximateResidents,
    String? lastTimeInRoom,
  });
}
