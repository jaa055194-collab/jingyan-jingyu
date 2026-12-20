/// R3/W5 可交互物目录：只从 `InteriorManifest.canonical` 派生，绝不伪造清单外
/// 几何/对象。
///
/// * 灯：每房一盏虚拟吸顶灯 `light:<roomId>:ceiling`（12 个，默认 on；manifest
///   无灯具资产，预制光照由客户端呈现）。
/// * 家具：`furn:<furnitureId>`，按 asset 白名单区分为：
///   - 可坐（seat）：`dining_chair_02` / `modern_arm_chair_01` /
///     `mid_century_lounge_chair` / `metal_stool_01` / `Ottoman_01`；
///   - 可搬（movable）：上述椅凳 + 桌 `coffee_table_round_01` / `side_table_01` /
///     `modern_coffee_table_01` / `round_wooden_table_01` / `wooden_table_02` +
///     植物 `potted_plant_01` / `potted_plant_02`；
///   - 其余（柜/架/抱枕/花瓶/床等）不在交互目录内：`furn:<id>` 解析为
///     `object_not_found`，不提供虚假的坐/搬能力。
///
/// 同一椅子既可坐又可搬，资源互斥由 `world_interaction_leases` 保证（坐着不能搬、
/// 被搬走/持有中不能坐）。
library;

import 'interact_actions.dart';
import 'interior_manifest.dart';

/// 一个交互物目录项（静态事实；当前状态/位置由物件动态行叠加）。
class InteractableObject {
  const InteractableObject({
    required this.objectId,
    required this.kind,
    required this.roomId,
    required this.defaultState,
    required this.x,
    required this.z,
    required this.halfW,
    required this.halfD,
    this.asset,
    this.furnitureId,
    this.isSeat = false,
    this.isMovable = false,
  });

  /// 稳定对象 id：`light:<roomId>:ceiling` 或 `furn:<furnitureId>`。
  final String objectId;

  /// `light` / `seat` / `item`（快照 `objects[].kind`）。
  final String kind;

  final String roomId;
  final String? asset;

  /// 家具 id（灯为 null）。
  final String? furnitureId;

  final bool isSeat;
  final bool isMovable;

  /// 首次出现（无动态行）时的状态：灯 on、可坐 available、其余可搬 placed。
  final String defaultState;

  /// 默认落位中心（manifest 家具 AABB 中心或房间中心；灯取房间锚点）。
  final double x;
  final double z;

  /// 家具占地半宽/半深（灯为 0）。
  final double halfW;
  final double halfD;

  bool get isLight => kind == WorldObjectKind.light;

  Map<String, Object?> defaultPoseJson() => {
    'roomId': roomId,
    'x': x,
    'z': z,
    'yaw': 0.0,
  };
}

/// 由 canonical manifest 派生的对象目录（全空间同构；每空间状态独立落库）。
class InteractableCatalog {
  InteractableCatalog({InteriorManifest? manifest})
    : manifest = manifest ?? InteriorManifest.canonical {
    final list = <InteractableObject>[];
    // 先灯（按 manifest 房间顺序），再家具（按 manifest 家具顺序），稳定可复现。
    for (final roomId in this.manifest.roomIds) {
      final room = this.manifest.rooms[roomId]!;
      list.add(
        InteractableObject(
          objectId: lightIdFor(roomId),
          kind: WorldObjectKind.light,
          roomId: roomId,
          defaultState: WorldObjectState.on,
          x: room.anchor.x,
          z: room.anchor.z,
          halfW: 0,
          halfD: 0,
        ),
      );
    }
    for (final item in this.manifest.furniture) {
      final isSeat = seatAssets.contains(item.asset);
      final isMovable = movableAssets.contains(item.asset);
      if (!isSeat && !isMovable) continue;
      list.add(
        InteractableObject(
          objectId: furnitureObjectId(item.id),
          kind: isSeat ? WorldObjectKind.seat : WorldObjectKind.item,
          roomId: item.room,
          asset: item.asset,
          furnitureId: item.id,
          isSeat: isSeat,
          isMovable: isMovable,
          defaultState: isSeat
              ? WorldObjectState.available
              : WorldObjectState.placed,
          x: (item.minX + item.maxX) / 2,
          z: (item.minZ + item.maxZ) / 2,
          halfW: (item.maxX - item.minX) / 2,
          halfD: (item.maxZ - item.minZ) / 2,
        ),
      );
    }
    for (final object in list) {
      _byId[object.objectId] = object;
    }
    _objects = List<InteractableObject>.unmodifiable(list);
  }

  final InteriorManifest manifest;
  final Map<String, InteractableObject> _byId = <String, InteractableObject>{};
  late final List<InteractableObject> _objects;

  /// 可坐家具资产白名单（manifest 现有椅/扶手椅/躺椅/凳/脚凳；无沙发资产）。
  static const Set<String> seatAssets = {
    'dining_chair_02',
    'modern_arm_chair_01',
    'mid_century_lounge_chair',
    'metal_stool_01',
    'Ottoman_01',
  };

  /// 可搬家具资产白名单（椅凳 + 桌 + 植物；柜/架/抱枕/花瓶/床不可搬）。
  static const Set<String> movableAssets = {
    ...seatAssets,
    'coffee_table_round_01',
    'side_table_01',
    'modern_coffee_table_01',
    'round_wooden_table_01',
    'wooden_table_02',
    'potted_plant_01',
    'potted_plant_02',
  };

  /// 对象 id 线格式：ASCII `[A-Za-z0-9_.:-]{1,64}`。
  static final RegExp objectIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');

  static String lightIdFor(String roomId) => 'light:$roomId:ceiling';
  static String furnitureObjectId(String furnitureId) => 'furn:$furnitureId';

  /// 全部目录对象（灯 12 + 白名单家具），稳定顺序。
  List<InteractableObject> get objects => _objects;

  int get length => _objects.length;

  InteractableObject? lookup(String objectId) => _byId[objectId];

  static bool isValidObjectId(String objectId) =>
      objectId.isNotEmpty &&
      objectId.length <= 64 &&
      objectIdPattern.hasMatch(objectId);
}

/// 进程内共享目录（canonical manifest 只派生一次；纯只读无状态）。
abstract final class WorldInteractCatalog {
  static final InteractableCatalog canonical = InteractableCatalog();
}
