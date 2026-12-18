/// R3/W3 室内移动共享规则：walk 权威与 `/world/actions` 的 `enter/room` 共用
/// 同一套「来源房间 + 换房门洞」判定，避免两个入口口径漂移。
///
/// 语义：
/// * 来源房间：仅当居民确实位于本空间且 `location=indoor` 时判定——既有
///   canonical `cellId` 优先，否则按当前位置落在哪个 canonical 房间盒；街区/
///   别家/宅外/旧记录返回 null（首次进入室内，不做换房校验）。
/// * 换房：目标房间必须存在于 canonical 清单（否则 `notFound`）；两房之间必须
///   有 canonical 门/洞（否则 `invalidArgument: room_not_adjacent`）；`arch`
///   常开可通行；铰链门要求权威状态为 `open`（否则 `forbidden: door_closed`，
///   调用方记 `walk.denied`）。`doors == null` 表示门状态未知（独立单测/旧装配）
///   → 铰链门放行；`WorldModule` 总是注入共享权威仓库。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'doors.dart';
import 'interior_manifest.dart';
import 'presence.dart';

/// 当前室内来源房间；无法判定（不在本空间/非 indoor/位置不在任何房间）返回 null。
String? indoorOriginRoom(
  InteriorManifest manifest,
  PresenceRecord record,
  String spaceId,
) {
  if (record.spaceId != spaceId) return null;
  if (record.location != VisitLocation.indoor) return null;
  final cell = record.cellId;
  if (cell != null && manifest.rooms.containsKey(cell)) return cell;
  return manifest.roomContaining(record.position.x, record.position.z)?.id;
}

/// 权威门可通行性：无门仓库 → 未知按可通行；否则仅 `open` 的铰链门可通行。
bool indoorDoorPassable(
  DoorRegistry? doors,
  String spaceId,
  String doorId,
) {
  if (doors == null) return true;
  return doors.read(spaceId: spaceId, doorId: doorId).status ==
      DoorStatus.open;
}

/// 换房校验：未知目标房间 `notFound`；非相邻 `invalidArgument`；关闭的铰链门
/// `forbidden: door_closed`（调用方记 `walk.denied` 审计）。
Failure? validateIndoorRoomChange({
  required String spaceId,
  required String fromRoom,
  required String toRoom,
  required InteriorManifest manifest,
  DoorRegistry? doors,
}) {
  if (!manifest.rooms.containsKey(toRoom)) {
    return const Failure(FailureCode.notFound, 'room not found');
  }
  if (fromRoom == toRoom) return null;
  InteriorDoor? connecting;
  for (final door in manifest.doors.values) {
    if (door.connects.contains(fromRoom) && door.connects.contains(toRoom)) {
      connecting = door;
      break;
    }
  }
  if (connecting == null) {
    return const Failure(FailureCode.invalidArgument, 'room_not_adjacent');
  }
  if (connecting.isArch) return null;
  if (!indoorDoorPassable(doors, spaceId, connecting.id)) {
    return const Failure(FailureCode.forbidden, 'door_closed');
  }
  return null;
}
