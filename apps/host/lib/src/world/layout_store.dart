/// FR-35 世界结构：每个用户/AI 拥有独立别墅 + 小院，所有人在同一条街区。
///
/// 街区外景静态共享，别墅/小院实例按需加载，家具布局存服务端版本号。
/// 不做整条街的实时物理同步，只同步 presence、拜访、门锁、家具版本。
///
/// 版本号用乐观并发（CAS）：调用方带上读到的 [SpaceLayout.version]，
/// 服务端不匹配即返回 conflict，客户端据此重新拉取布局。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'interior_manifest.dart';

/// 布局格式。1=旧客户端房间结构（冻结兼容，不参与 W1 室内寻路）；2=canonical
/// manifest v3 的 12 区结构（名称与 bounds 由宿主生成，顺序无关）。
enum SpaceLayoutFormat {
  legacy(1),
  manifest(2);

  const SpaceLayoutFormat(this.wire);
  final int wire;

  static SpaceLayoutFormat? tryParse(Object? raw) {
    for (final format in values) {
      if (format.wire == raw) return format;
    }
    return null;
  }
}

/// 房间风格预设，对应 `docs/plugins/02-assets.md` §2 的五个方向（C-13）。
enum RoomStyle {
  seaside('seaside'),
  forest('forest'),
  modern('modern'),
  cyber('cyber'),
  chineseCourtyard('chinese_courtyard');

  const RoomStyle(this.wire);

  /// 线协议值。
  final String wire;

  static RoomStyle? tryParse(String raw) {
    for (final style in values) {
      if (style.wire == raw) return style;
    }
    return null;
  }
}

/// 单件家具摆放。[assetId] 只引用宿主本地素材目录，绝不包含可执行内容。
class FurniturePlacement {
  const FurniturePlacement({
    required this.itemId,
    required this.assetId,
    this.x = 0,
    this.y = 0,
    this.z = 0,
    this.rotation = 0,
  });

  final String itemId;
  final String assetId;
  final double x;
  final double y;
  final double z;
  final double rotation;

  Map<String, Object?> toJson() => {
    'itemId': itemId,
    'assetId': assetId,
    'x': x,
    'y': y,
    'z': z,
    'rotation': rotation,
  };
}

/// 房间可行走盒（v1.6 室内行走），坐标与门/室内布局同轴。
class RoomBounds {
  const RoomBounds({
    required this.minX,
    required this.maxX,
    required this.minZ,
    required this.maxZ,
  });

  final double minX;
  final double maxX;
  final double minZ;
  final double maxZ;

  bool get isValid =>
      minX.isFinite &&
      maxX.isFinite &&
      minZ.isFinite &&
      maxZ.isFinite &&
      minX < maxX &&
      minZ < maxZ;

  Map<String, Object?> toJson() => {
    'minX': minX,
    'maxX': maxX,
    'minZ': minZ,
    'maxZ': maxZ,
  };
}

/// 一个房间的布局：家具摆放列表，顺序稳定即渲染顺序。
/// [bounds] 是 v1.6 可选字段；缺省时行走权威回退到别墅整盒，旧数据不改语义。
class RoomLayout {
  const RoomLayout({
    required this.roomId,
    required this.name,
    required this.furniture,
    this.bounds,
  });

  final String roomId;
  final String name;
  final List<FurniturePlacement> furniture;
  final RoomBounds? bounds;

  Map<String, Object?> toJson() => {
    'roomId': roomId,
    'name': name,
    'furniture': [for (final item in furniture) item.toJson()],
    if (bounds != null) 'bounds': bounds!.toJson(),
  };
}

/// space_layout：一份房间布局 + 版本号（FR-35）。
class SpaceLayout {
  const SpaceLayout({
    required this.spaceId,
    required this.version,
    required this.style,
    required this.mainColor,
    required this.rooms,
    required this.updatedAt,
    this.format = SpaceLayoutFormat.legacy,
    this.manifestVersion,
    this.manifestSha256,
  });

  /// 空间标识（别墅主人账号 id）。
  final String spaceId;
  final int version;
  final RoomStyle style;
  final String? mainColor;
  final List<RoomLayout> rooms;
  final DateTime updatedAt;

  /// W1 布局格式；旧行默认 legacy。manifest 字段只对 format=2 有意义。
  final SpaceLayoutFormat format;
  final int? manifestVersion;
  final String? manifestSha256;

  Map<String, Object?> toJson() => {
    'spaceId': spaceId,
    'version': version,
    'format': format.wire,
    if (manifestVersion != null) 'manifestVersion': manifestVersion,
    if (manifestSha256 != null) 'manifestSha256': manifestSha256,
    'style': style.wire,
    'mainColor': mainColor,
    'rooms': [for (final room in rooms) room.toJson()],
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// 布局有界校验（v2.1 §10.2.14）：房间/家具数量上限，避免超大布局打爆宿主
/// 内存、SQLite 行数与页面重建成本。上限对内存与 SQLite 两个实现一致。
abstract final class LayoutLimits {
  /// 单别野最多房间数。
  static const int maxRooms = 32;

  /// 单房间最多家具数。
  static const int maxFurniturePerRoom = 128;

  /// 单别野家具总数上限。
  static const int maxFurnitureTotal = 1024;
}

/// 布局存储契约。持久化实现（SQLite）必须通过同一组契约测试。
abstract interface class SpaceLayoutStore {
  /// 读取当前布局；未知空间返回 notFound。
  Future<Result<SpaceLayout>> get(String spaceId);

  /// 保存布局。[expectedVersion] 为读到的版本号，首次创建传 0。
  /// 版本不匹配返回 conflict 且不覆盖；成功返回版本 +1 的新布局。
  Future<Result<SpaceLayout>> save({
    required String spaceId,
    required int expectedVersion,
    required RoomStyle style,
    String? mainColor,
    required List<RoomLayout> rooms,
    SpaceLayoutFormat format = SpaceLayoutFormat.legacy,
    int? manifestVersion,
    String? manifestSha256,
  });
}

/// 有界校验：房间/家具数量上限。返回 null 表示通过。
///
/// 字段级校验（id 长度、重复、有限坐标）仍由各存储实现负责；这里只兜住
/// 「数量」这一层，内存与 SQLite 两个实现共用。
Failure? validateLayoutBounds(List<RoomLayout> rooms) {
  if (rooms.length > LayoutLimits.maxRooms) {
    return const Failure(FailureCode.invalidArgument, 'too many rooms');
  }
  var total = 0;
  for (final room in rooms) {
    if (room.furniture.length > LayoutLimits.maxFurniturePerRoom) {
      return const Failure(
        FailureCode.invalidArgument,
        'too much furniture in one room',
      );
    }
    total += room.furniture.length;
    if (total > LayoutLimits.maxFurnitureTotal) {
      return const Failure(FailureCode.invalidArgument, 'too much furniture');
    }
    if (room.bounds case final bounds? when !bounds.isValid) {
      return const Failure(FailureCode.invalidArgument, 'invalid room bounds');
    }
  }
  return null;
}

/// W1 manifest-backed 布局校验：必须是同一清单版本/摘要，且房间集合恰好覆盖 12 区。
/// 不按旧房序、中文房名或上传 bounds 猜映射；失败时调用方保留 legacy 数据不动。
Failure? validateManifestBackedLayout(
  List<RoomLayout> rooms, {
  required SpaceLayoutFormat format,
  required int? manifestVersion,
  required String? manifestSha256,
  InteriorManifest? manifest,
}) {
  final canonical = manifest ?? InteriorManifest.canonical;
  if (format != SpaceLayoutFormat.manifest) {
    return const Failure(FailureCode.invalidArgument, 'manifest layout required');
  }
  if (manifestVersion != canonical.version) {
    return const Failure(FailureCode.conflict, 'interior manifest version mismatch');
  }
  if (manifestSha256 != canonical.sha256Hex) {
    return const Failure(FailureCode.conflict, 'interior manifest checksum mismatch');
  }
  final ids = rooms.map((room) => room.roomId).toSet();
  if (rooms.length != canonical.rooms.length || !ids.containsAll(canonical.rooms.keys)) {
    return const Failure(FailureCode.invalidArgument, 'layout must cover 12 canonical rooms');
  }
  return null;
}

/// 把上传的 manifest 房间规范化为宿主权威名称/bounds（顺序固定为清单顺序）。
List<RoomLayout> canonicalizeManifestRooms(
  List<RoomLayout> rooms, {
  InteriorManifest? manifest,
}) {
  final canonical = manifest ?? InteriorManifest.canonical;
  final byId = <String, RoomLayout>{for (final room in rooms) room.roomId: room};
  return <RoomLayout>[
    for (final id in canonical.roomIds)
      RoomLayout(
        roomId: id,
        name: canonical.rooms[id]!.name,
        furniture: List<FurniturePlacement>.unmodifiable(byId[id]!.furniture),
        bounds: RoomBounds(
          minX: canonical.rooms[id]!.minX,
          maxX: canonical.rooms[id]!.maxX,
          minZ: canonical.rooms[id]!.minZ,
          maxZ: canonical.rooms[id]!.maxZ,
        ),
      ),
  ];
}

/// 内存实现。
class InMemorySpaceLayoutStore implements SpaceLayoutStore {
  InMemorySpaceLayoutStore({this.clock = const SystemClock(), this.manifest});

  final Clock clock;
  final InteriorManifest? manifest;
  final Map<String, SpaceLayout> _byId = <String, SpaceLayout>{};

  @override
  Future<Result<SpaceLayout>> get(String spaceId) async {
    final String id;
    try {
      id = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    final layout = _byId[id];
    if (layout == null) return err(FailureCode.notFound, 'layout not found');
    return Ok(layout);
  }

  @override
  Future<Result<SpaceLayout>> save({
    required String spaceId,
    required int expectedVersion,
    required RoomStyle style,
    String? mainColor,
    required List<RoomLayout> rooms,
    SpaceLayoutFormat format = SpaceLayoutFormat.legacy,
    int? manifestVersion,
    String? manifestSha256,
  }) async {
    final String id;
    try {
      id = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    if (expectedVersion < 0) {
      return err(FailureCode.invalidArgument, 'expectedVersion must be >= 0');
    }
    final color = mainColor;
    if (color != null && (color.isEmpty || color.length > 32)) {
      return err(FailureCode.invalidArgument, 'bad mainColor');
    }
    if (rooms.isEmpty) {
      return err(FailureCode.invalidArgument, 'layout needs at least one room');
    }
    final bounds = validateLayoutBounds(rooms);
    if (bounds != null) return Err(bounds);
    final roomIds = <String>{};
    for (final room in rooms) {
      if (room.roomId.isEmpty || room.roomId.length > 64) {
        return err(FailureCode.invalidArgument, 'bad room id');
      }
      if (!roomIds.add(room.roomId)) {
        return err(FailureCode.invalidArgument, 'duplicate room id');
      }
      if (room.name.length > 128) {
        return err(FailureCode.invalidArgument, 'bad room name');
      }
      final itemIds = <String>{};
      for (final item in room.furniture) {
        if (item.itemId.isEmpty || item.itemId.length > 64) {
          return err(FailureCode.invalidArgument, 'bad furniture item id');
        }
        if (!itemIds.add(item.itemId)) {
          return err(
            FailureCode.invalidArgument,
            'duplicate furniture item id',
          );
        }
        if (item.assetId.isEmpty || item.assetId.length > 128) {
          return err(FailureCode.invalidArgument, 'bad furniture asset id');
        }
        if (!item.x.isFinite ||
            !item.y.isFinite ||
            !item.z.isFinite ||
            !item.rotation.isFinite) {
          return err(FailureCode.invalidArgument, 'non-finite furniture pose');
        }
      }
    }

    final current = _byId[id];
    final currentVersion = current?.version ?? 0;
    if (expectedVersion != currentVersion) {
      return err(FailureCode.conflict, 'layout version mismatch');
    }
    if (format == SpaceLayoutFormat.legacy &&
        (manifestVersion != null || manifestSha256 != null)) {
      return err(FailureCode.invalidArgument, 'legacy layout has no manifest identity');
    }
    if (format == SpaceLayoutFormat.manifest) {
      final manifestFailure = validateManifestBackedLayout(
        rooms,
        format: format,
        manifestVersion: manifestVersion,
        manifestSha256: manifestSha256,
        manifest: manifest,
      );
      if (manifestFailure != null) return Err(manifestFailure);
    }
    final storedRooms = format == SpaceLayoutFormat.manifest
        ? canonicalizeManifestRooms(rooms, manifest: manifest)
        : rooms;
    final saved = SpaceLayout(
      spaceId: id,
      version: currentVersion + 1,
      style: style,
      mainColor: color,
      rooms: List<RoomLayout>.unmodifiable([
        for (final room in storedRooms)
          RoomLayout(
            roomId: room.roomId,
            name: room.name,
            furniture: List<FurniturePlacement>.unmodifiable(room.furniture),
            bounds: room.bounds,
          ),
      ]),
      updatedAt: clock.now().toUtc(),
      format: format,
      manifestVersion: manifestVersion,
      manifestSha256: manifestSha256,
    );
    _byId[id] = saved;
    return Ok(saved);
  }
}
