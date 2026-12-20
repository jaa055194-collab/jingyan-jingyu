/// R3/W5 固定交互动作与稳定原因码（宿主 + 协议共享同一份线值）。
///
/// 只做固定动作库的原子状态裁决：灯开关、坐/起、拿/放；不做实时物理仿真，
/// 也不接受客户端提交的权威坐标（落点由宿主按 canonical manifest 几何推导/复验）。
library;

/// 固定交互动作枚举（`POST /world/spaces/{spaceId}/interactions` 的 `action`）。
abstract final class WorldInteractAction {
  static const String lightToggle = 'light.toggle';
  static const String seatSit = 'seat.sit';
  static const String seatStand = 'seat.stand';
  static const String itemPick = 'item.pick';
  static const String itemPlace = 'item.place';

  static const Set<String> all = {
    lightToggle,
    seatSit,
    seatStand,
    itemPick,
    itemPlace,
  };

  /// 访客（有效 indoor 拜访、未拉黑）只允许灯/座椅；拿放仅主人/自住 AI。
  static const Set<String> visitorAllowed = {
    lightToggle,
    seatSit,
    seatStand,
  };
}

/// 交互失败稳定原因码（HTTP `reason`；与 PR2 客户端文案表共享同一枚举）。
abstract final class WorldInteractReason {
  static const String roomNotFound = 'room_not_found';
  static const String objectNotFound = 'object_not_found';
  static const String hostAbsent = 'host_absent';
  static const String actionNotSupported = 'action_not_supported';
  static const String seatOccupied = 'seat_occupied';
  static const String itemHeld = 'item_held';
  static const String objectInUse = 'object_in_use';
  static const String staleObjectRevision = 'stale_object_revision';
  static const String staleLayout = 'stale_layout';
  static const String wrongRoom = 'wrong_room';
  static const String tooFar = 'too_far';
  static const String outOfRoom = 'out_of_room';
  static const String furnitureCollision = 'furniture_collision';
  static const String doorZoneBlocked = 'door_zone_blocked';
  static const String objectOverlap = 'object_overlap';
  static const String noLanding = 'no_landing';
  static const String alreadySeated = 'already_seated';
  static const String notSeated = 'not_seated';
  static const String notHolding = 'not_holding';
  static const String claimExpired = 'claim_expired';
  static const String commandReused = 'command_reused';

  /// 权限拒绝原因（403）。
  static const String indoorRequiresInvitation = 'indoor_requires_invitation';
  static const String blocked = 'blocked';
  static const String forbidden = 'forbidden';
}

/// 交互物广播事件 kind（`world.event.kind`；对象事件 `actorId` 脱敏为 spaceId）。
abstract final class InteractEventWire {
  static const String seatOccupied = 'seat.occupied';
  static const String seatReleased = 'seat.released';
  static const String objectChanged = 'object.changed';
}

/// 交互物快照/回执里的对象状态线值。
abstract final class WorldObjectState {
  static const String available = 'available';
  static const String occupied = 'occupied';
  static const String on = 'on';
  static const String off = 'off';
  static const String placed = 'placed';
  static const String held = 'held';

  static const Set<String> all = {
    available,
    occupied,
    on,
    off,
    placed,
    held,
  };
}

/// 交互物种类（快照 `objects[].kind`）。
abstract final class WorldObjectKind {
  static const String light = 'light';
  static const String seat = 'seat';
  static const String item = 'item';

  static const Set<String> all = {light, seat, item};
}

/// 固定动作的租约/时限参数（GPT 意见 A3：活跃交互 2s 续租、6s 失效；
/// 显式关闭且控制代次匹配立即释放；拜访重连窗 30s）。
abstract final class WorldInteractDefaults {
  /// 人类 claim 租约：6s 失效（客户端每 ≤2s `heartbeat` 续租）。
  static const Duration claimLeaseTtl = Duration(seconds: 6);

  /// 建议心跳间隔（客户端每 2s 续租）。
  static const Duration heartbeatInterval = Duration(seconds: 2);

  /// 拜访重连窗：最后一条有效访客连接断开后保留 visitId 与容量名额 30s。
  static const Duration visitReconnectWindow = Duration(seconds: 30);

  /// 命令回执 TTL：10 分钟；重启恢复清空。
  static const Duration receiptTtl = Duration(minutes: 10);

  /// 已释放 claim 历史保留：10 分钟（有界清理）。
  static const Duration releasedClaimRetention = Duration(minutes: 10);

  /// 单次 heartbeat 最多显式续租的 claim 数。
  static const int maxHeartbeatClaims = 16;

  /// 同一资源同时最多 active claim（唯一索引兜底）。
  static const int maxActiveClaimsPerSpace = 256;
}
