/// 布局有界校验（v2.1 §10.2.14）：房间/家具数量上限对内存与 SQLite 一致。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/sqlite_space_layout_store.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:test/test.dart';

RoomLayout _room(String id, {int furniture = 1}) => RoomLayout(
  roomId: id,
  name: 'Room $id',
  furniture: [
    for (var i = 0; i < furniture; i++)
      FurniturePlacement(
        itemId: '${id}_item_$i',
        assetId: 'asset_$i',
        x: i.toDouble(),
        y: 0,
        z: 0,
        rotation: 0,
      ),
  ],
);

void main() {
  late Directory directory;
  late SqliteDatabase database;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('world-layout-');
    database = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [...allMigrations, ...worldMigrations],
    );
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<void> expectRejected(
    SpaceLayoutStore store, {
    required List<RoomLayout> rooms,
    required String reason,
  }) async {
    final result = await store.save(
      spaceId: 'villa_a',
      expectedVersion: 0,
      style: RoomStyle.seaside,
      rooms: rooms,
    );
    expect(result.isErr, isTrue, reason: reason);
    expect(result.failureOrNull?.code, FailureCode.invalidArgument, reason: reason);
  }

  test('内存实现：房间数超上限被拒', () async {
    final store = InMemorySpaceLayoutStore();
    await expectRejected(
      store,
      rooms: [
        for (var i = 0; i <= LayoutLimits.maxRooms; i++) _room('room_$i'),
      ],
      reason: 'too many rooms',
    );
  });

  test('内存实现：单房间家具超上限被拒', () async {
    final store = InMemorySpaceLayoutStore();
    await expectRejected(
      store,
      rooms: [_room('living', furniture: LayoutLimits.maxFurniturePerRoom + 1)],
      reason: 'too much furniture in one room',
    );
  });

  test('内存实现：家具总数超上限被拒，恰好在上限内可保存', () async {
    final store = InMemorySpaceLayoutStore();
    // 每房间不超过 maxFurniturePerRoom；用 8 个房间凑满总数上限。
    final roomsAtLimit = LayoutLimits.maxFurnitureTotal ~/
        LayoutLimits.maxFurniturePerRoom;
    final atLimit = [
      for (var i = 0; i < roomsAtLimit; i++)
        _room('room_$i', furniture: LayoutLimits.maxFurniturePerRoom),
    ];
    expect(atLimit.length, lessThanOrEqualTo(LayoutLimits.maxRooms));
    final saved = await store.save(
      spaceId: 'villa_a',
      expectedVersion: 0,
      style: RoomStyle.seaside,
      rooms: atLimit,
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);

    // 新的存储实例：隔离已保存的版本号，只验证数量上限。
    await expectRejected(
      InMemorySpaceLayoutStore(),
      rooms: [
        for (var i = 0; i <= roomsAtLimit; i++)
          _room('room_$i', furniture: LayoutLimits.maxFurniturePerRoom),
      ],
      reason: 'too much furniture',
    );
  });

  test('SQLite 实现：与内存实现同一组上限', () async {
    final store = SqliteSpaceLayoutStore(database: database);
    await expectRejected(
      store,
      rooms: [
        for (var i = 0; i <= LayoutLimits.maxRooms; i++) _room('room_$i'),
      ],
      reason: 'too many rooms',
    );
    await expectRejected(
      store,
      rooms: [_room('living', furniture: LayoutLimits.maxFurniturePerRoom + 1)],
      reason: 'too much furniture in one room',
    );
    final saved = await store.save(
      spaceId: 'villa_a',
      expectedVersion: 0,
      style: RoomStyle.seaside,
      rooms: [_room('living')],
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
  });
}
