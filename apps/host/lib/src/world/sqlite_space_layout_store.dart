/// FR-35 布局存储的 SQLite 实现。与 `InMemorySpaceLayoutStore` 共用同一组契约测试。
///
/// 版本号仍用乐观并发（CAS）：读取当前版本与写入在同一事务内完成，避免竞态覆盖。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';

class SqliteSpaceLayoutStore implements SpaceLayoutStore {
  SqliteSpaceLayoutStore({
    required this.database,
    this.clock = const SystemClock(),
    this.manifest,
  });

  final Database database;
  final Clock clock;
  final InteriorManifest? manifest;

  @override
  Future<Result<SpaceLayout>> get(String spaceId) async {
    final String id;
    try {
      id = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    final rows = await database.query(
      'SELECT version, style, main_color, updated_at, layout_format, '
      'manifest_version, manifest_sha256 FROM world_space_layouts WHERE space_id = ?',
      [id],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'layout not found');
    final row = rows.single;
    final version = row['version'];
    final styleRaw = row['style'];
    final updatedRaw = row['updated_at'];
    final mainColor = row['main_color'];
    final format = SpaceLayoutFormat.tryParse(row['layout_format']);
    final manifestVersion = row['manifest_version'];
    final manifestSha256 = row['manifest_sha256'];
    if (version is! int || styleRaw is! String || updatedRaw is! String || format == null) {
      return err(FailureCode.internal, 'corrupt layout row');
    }
    if ((manifestVersion != null && manifestVersion is! int) ||
        (manifestSha256 != null && manifestSha256 is! String)) {
      return err(FailureCode.internal, 'corrupt layout manifest identity');
    }
    final style = RoomStyle.tryParse(styleRaw);
    final updated = DateTime.tryParse(updatedRaw);
    if (style == null ||
        updated == null ||
        !updated.isUtc ||
        (mainColor != null && mainColor is! String)) {
      return err(FailureCode.internal, 'corrupt layout row');
    }
    final roomRows = await database.query(
      'SELECT room_id, name, min_x, max_x, min_z, max_z '
      'FROM world_space_rooms WHERE space_id = ? ORDER BY sort_order',
      [id],
    );
    final rooms = <RoomLayout>[];
    for (final roomRow in roomRows) {
      final roomId = roomRow['room_id'];
      final name = roomRow['name'];
      if (roomId is! String || name is! String) {
        return err(FailureCode.internal, 'corrupt room row');
      }
      final minX = roomRow['min_x'];
      final maxX = roomRow['max_x'];
      final minZ = roomRow['min_z'];
      final maxZ = roomRow['max_z'];
      final hasBounds =
          minX != null ||
          maxX != null ||
          minZ != null ||
          maxZ != null;
      final bounds = hasBounds
          ? RoomBounds(
              minX: (minX as num).toDouble(),
              maxX: (maxX as num).toDouble(),
              minZ: (minZ as num).toDouble(),
              maxZ: (maxZ as num).toDouble(),
            )
          : null;
      if (bounds != null && !bounds.isValid) {
        return err(FailureCode.internal, 'corrupt room bounds');
      }
      final furnitureRows = await database.query(
        'SELECT item_id, asset_id, x, y, z, rotation FROM world_room_furniture '
        'WHERE space_id = ? AND room_id = ? ORDER BY item_id',
        [id, roomId],
      );
      final furniture = <FurniturePlacement>[];
      for (final itemRow in furnitureRows) {
        final itemId = itemRow['item_id'];
        final assetId = itemRow['asset_id'];
        final x = itemRow['x'];
        final y = itemRow['y'];
        final z = itemRow['z'];
        final rotation = itemRow['rotation'];
        if (itemId is! String ||
            assetId is! String ||
            x is! num ||
            y is! num ||
            z is! num ||
            rotation is! num) {
          return err(FailureCode.internal, 'corrupt furniture row');
        }
        furniture.add(
          FurniturePlacement(
            itemId: itemId,
            assetId: assetId,
            x: x.toDouble(),
            y: y.toDouble(),
            z: z.toDouble(),
            rotation: rotation.toDouble(),
          ),
        );
      }
      rooms.add(
        RoomLayout(
          roomId: roomId,
          name: name,
          furniture: List<FurniturePlacement>.unmodifiable(furniture),
          bounds: bounds,
        ),
      );
    }
    return Ok(
      SpaceLayout(
        spaceId: id,
        version: version,
        style: style,
        mainColor: mainColor as String?,
        rooms: List<RoomLayout>.unmodifiable(rooms),
        updatedAt: updated,
        format: format,
        manifestVersion: manifestVersion as int?,
        manifestSha256: manifestSha256 as String?,
      ),
    );
  }

  Failure? _validate(
    int expectedVersion,
    String? mainColor,
    List<RoomLayout> rooms,
  ) {
    if (expectedVersion < 0) {
      return const Failure(
        FailureCode.invalidArgument,
        'expectedVersion must be >= 0',
      );
    }
    if (mainColor != null && (mainColor.isEmpty || mainColor.length > 32)) {
      return const Failure(FailureCode.invalidArgument, 'bad mainColor');
    }
    if (rooms.isEmpty) {
      return const Failure(
        FailureCode.invalidArgument,
        'layout needs at least one room',
      );
    }
    final bounds = validateLayoutBounds(rooms);
    if (bounds != null) return bounds;
    final roomIds = <String>{};
    for (final room in rooms) {
      if (room.roomId.isEmpty || room.roomId.length > 64) {
        return const Failure(FailureCode.invalidArgument, 'bad room id');
      }
      if (!roomIds.add(room.roomId)) {
        return const Failure(FailureCode.invalidArgument, 'duplicate room id');
      }
      if (room.name.length > 128) {
        return const Failure(FailureCode.invalidArgument, 'bad room name');
      }
      final itemIds = <String>{};
      for (final item in room.furniture) {
        if (item.itemId.isEmpty || item.itemId.length > 64) {
          return const Failure(
            FailureCode.invalidArgument,
            'bad furniture item id',
          );
        }
        if (!itemIds.add(item.itemId)) {
          return const Failure(
            FailureCode.invalidArgument,
            'duplicate furniture item id',
          );
        }
        if (item.assetId.isEmpty || item.assetId.length > 128) {
          return const Failure(
            FailureCode.invalidArgument,
            'bad furniture asset id',
          );
        }
        if (!item.x.isFinite ||
            !item.y.isFinite ||
            !item.z.isFinite ||
            !item.rotation.isFinite) {
          return const Failure(
            FailureCode.invalidArgument,
            'non-finite furniture pose',
          );
        }
      }
    }
    return null;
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
    final invalid = _validate(expectedVersion, mainColor, rooms);
    if (invalid != null) return Err<SpaceLayout>(invalid);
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
      if (manifestFailure != null) return Err<SpaceLayout>(manifestFailure);
    }
    final storedRooms = format == SpaceLayoutFormat.manifest
        ? canonicalizeManifestRooms(rooms, manifest: manifest)
        : rooms;
    final now = clock.now().toUtc();
    return database.transaction((tx) async {
      final head = await tx.query(
        'SELECT version FROM world_space_layouts WHERE space_id = ?',
        [id],
      );
      final currentVersion = head.isEmpty ? 0 : head.single['version'] as int;
      if (expectedVersion != currentVersion) {
        return err(FailureCode.conflict, 'layout version mismatch');
      }
      final nextVersion = currentVersion + 1;
      await tx.execute(
        'INSERT INTO world_space_layouts(space_id, version, style, main_color, updated_at, '
        'layout_format, manifest_version, manifest_sha256) '
        'VALUES(?,?,?,?,?,?,?,?) '
        'ON CONFLICT(space_id) DO UPDATE SET '
        'version=excluded.version, style=excluded.style, '
        'main_color=excluded.main_color, updated_at=excluded.updated_at, '
        'layout_format=excluded.layout_format, '
        'manifest_version=excluded.manifest_version, '
        'manifest_sha256=excluded.manifest_sha256',
        [
          id,
          nextVersion,
          style.wire,
          mainColor,
          now.toIso8601String(),
          format.wire,
          manifestVersion,
          manifestSha256,
        ],
      );
      await tx.execute('DELETE FROM world_space_rooms WHERE space_id = ?', [
        id,
      ]);
      await tx.execute('DELETE FROM world_room_furniture WHERE space_id = ?', [
        id,
      ]);
      for (var i = 0; i < storedRooms.length; i++) {
        final room = storedRooms[i];
        await tx.execute(
          'INSERT INTO world_space_rooms('
          'space_id, room_id, name, sort_order, min_x, max_x, min_z, max_z'
          ') VALUES(?,?,?,?,?,?,?,?)',
          [
            id,
            room.roomId,
            room.name,
            i,
            room.bounds?.minX,
            room.bounds?.maxX,
            room.bounds?.minZ,
            room.bounds?.maxZ,
          ],
        );
        for (final item in room.furniture) {
          await tx.execute(
            'INSERT INTO world_room_furniture('
            'space_id, room_id, item_id, asset_id, x, y, z, rotation'
            ') VALUES(?,?,?,?,?,?,?,?)',
            [
              id,
              room.roomId,
              item.itemId,
              item.assetId,
              item.x,
              item.y,
              item.z,
              item.rotation,
            ],
          );
        }
      }
      return Ok(
        SpaceLayout(
          spaceId: id,
          version: nextVersion,
          style: style,
          mainColor: mainColor,
          rooms: List<RoomLayout>.unmodifiable([
            for (final room in storedRooms)
              RoomLayout(
                roomId: room.roomId,
                name: room.name,
                furniture: List<FurniturePlacement>.unmodifiable(
                  room.furniture,
                ),
                bounds: room.bounds,
              ),
          ]),
          updatedAt: now,
          format: format,
          manifestVersion: manifestVersion,
          manifestSha256: manifestSha256,
        ),
      );
    });
  }
}
