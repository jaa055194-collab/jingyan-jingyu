import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

final _at = DateTime.utc(2026, 11, 30, 8);

class _MemoryPersistence implements ClientPersistence {
  _MemoryPersistence([this.snapshot]);

  Map<String, Object?>? snapshot;
  var reads = 0;
  var writes = 0;

  @override
  Future<Map<String, Object?>?> read() async {
    reads += 1;
    return snapshot;
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    writes += 1;
    snapshot = value;
  }
}

const _ownAis = [
  ShellOwnedAi(accountId: 'ai1', displayName: '小鲸', disabled: false),
  ShellOwnedAi(accountId: 'ai2', displayName: '停用', disabled: true),
];

WorldSpaceLayout _layout(
  String id, {
  String style = 'forest',
  int version = 1,
}) => WorldSpaceLayout(
  spaceId: id,
  version: version,
  style: style,
  mainColor: '#6B8E5A',
  rooms: [
    WorldRoomLayout(
      roomId: '$id-living',
      name: '客厅',
      furniture: [
        WorldFurniturePlacement(
          itemId: '$id-sofa',
          assetId: 'preset:sofa',
          x: 0,
          y: 0,
          z: 0,
          rotation: 90,
        ),
      ],
    ),
    WorldRoomLayout(
      roomId: '$id-study',
      name: '书房',
      furniture: [
        WorldFurniturePlacement(
          itemId: '$id-desk',
          assetId: 'preset:desk',
          x: 1.5,
          y: 2,
          z: 0,
          rotation: 0,
        ),
      ],
    ),
  ],
  updatedAt: _at,
);

WorldPresenceRecord _resident(String id, String spaceId, {double x = 0}) =>
    WorldPresenceRecord(
      residentId: id,
      spaceId: spaceId,
      x: x,
      y: 0,
      z: -2,
      motion: 'idle',
      updatedAt: _at,
    );

Map<String, Object?> _layoutJson(WorldSpaceLayout layout) => {
  'spaceId': layout.spaceId,
  'version': layout.version,
  'style': layout.style,
  'mainColor': layout.mainColor,
  'rooms': [
    for (final room in layout.rooms)
      {
        'roomId': room.roomId,
        'name': room.name,
        'furniture': [
          for (final item in room.furniture)
            {
              'itemId': item.itemId,
              'assetId': item.assetId,
              'x': item.x,
              'y': item.y,
              'z': item.z,
              'rotation': item.rotation,
            },
        ],
      },
  ],
  'updatedAt': layout.updatedAt.toIso8601String(),
};

Map<String, Object?> _residentJson(WorldPresenceRecord record) => {
  'residentId': record.residentId,
  'spaceId': record.spaceId,
  'position': {'x': record.x, 'y': record.y, 'z': record.z},
  'motion': record.motion,
  'updatedAt': record.updatedAt.toIso8601String(),
};

Map<String, Object?> _cache({
  required Map<String, WorldSpaceLayout> layouts,
  Map<String, List<WorldPresenceRecord>> presence = const {},
  WorldSpaceLayout? pending,
}) => {
  'world.cache.v1': {
    'version': 1,
    'at': _at.toIso8601String(),
    'layouts': {
      for (final entry in layouts.entries) entry.key: _layoutJson(entry.value),
    },
    'presence': {
      for (final entry in presence.entries)
        entry.key: [for (final row in entry.value) _residentJson(row)],
    },
    if (pending != null) 'pendingVilla': _layoutJson(pending),
  },
};

OfflineHomeRepository _repository(ClientPersistence storage) =>
    OfflineHomeRepository(storage: storage, selfId: 'alice', ownAis: _ownAis);

void main() {
  test(
    'enter reads only the cached own home and frozen self plus own AI',
    () async {
      final storage = _MemoryPersistence(
        _cache(
          layouts: {
            'alice': _layout('alice'),
            'ai1': _layout('ai1'),
            // Deliberately malformed/poisoned cache fixture: the existing cache
            // boundary must drop this before the home scene can consume it.
            'bob': _layout('bob'),
          },
          presence: {
            'alice': [
              _resident('alice', 'alice'),
              _resident('ai1', 'alice', x: 2),
              _resident('ai2', 'alice', x: 3),
              _resident('bob', 'alice', x: 4),
            ],
            'bob': [_resident('bob', 'bob')],
          },
        ),
      );

      final home = await _repository(storage).enter();

      expect(home.layout.spaceId, 'alice');
      expect(home.layout.rooms, hasLength(2));
      expect(
        home.layout.rooms.singleWhere((r) => r.name == '书房').furniture,
        hasLength(1),
      );
      expect(home.localDefault, isFalse);
      expect(home.displayLabel, '我的家');
      expect(home.pendingSync, isFalse);
      expect(home.cachedAt, _at);
      expect(
        [for (final resident in home.residents) resident.record.residentId],
        ['alice', 'ai1'],
      );
      expect(home.residents.map((r) => r.role), [
        Street3DRole.self,
        Street3DRole.ownAi,
      ]);
      expect(home.residents.every((r) => r.record.spaceId == 'alice'), isTrue);
      expect(storage.writes, 0, reason: 'entering a home is read-only');
    },
  );

  test('enter keeps host-valid Unicode rooms and drops unbridgeable IDs', () async {
    final layout = WorldSpaceLayout(
      spaceId: 'alice',
      version: 1,
      style: 'modern',
      mainColor: null,
      rooms: const [
        WorldRoomLayout(
          roomId: '客厅 一',
          name: '客厅',
          furniture: [
            WorldFurniturePlacement(
              itemId: '沙发-一',
              assetId: 'asset:sofa',
              x: 0,
              y: 0,
              z: 0,
              rotation: 0,
            ),
          ],
        ),
        WorldRoomLayout(roomId: 'bad\u0001', name: '坏房间', furniture: []),
      ],
      updatedAt: _at,
    );
    final home = await _repository(
      _MemoryPersistence(_cache(layouts: {'alice': layout})),
    ).enter();

    expect(home.layout.rooms, hasLength(1));
    expect(home.layout.rooms.single.roomId, '客厅 一');
    expect(home.layout.rooms.single.furniture.single.itemId, '沙发-一');
  });

  test(
    'enter rejects another home, including an own-AI space, before any read',
    () async {
      final storage = _MemoryPersistence();
      final repository = _repository(storage);

      for (final id in ['bob', 'ai1']) {
        await expectLater(
          repository.enter(spaceId: id),
          throwsA(
            isA<OfflineHomeAccessDeniedException>().having(
              (error) => error.requestedSpaceId,
              'requestedSpaceId',
              id,
            ),
          ),
        );
      }
      expect(storage.reads, 0);
      expect(storage.writes, 0);
    },
  );

  test('an empty cache opens a furnished local default without saving or pending sync', () async {
    final storage = _MemoryPersistence();

    final home = await _repository(storage).enter();

    expect(home.layout.spaceId, 'alice');
    expect(home.layout.rooms, isNotEmpty);
    expect(
      home.layout.rooms.any((room) => room.furniture.isNotEmpty),
      isTrue,
      reason:
          'the default is an actual furnished interior, not an exterior zoom',
    );
    expect(home.localDefault, isTrue);
    expect(home.displayLabel, '本机默认自宅（未保存）');
    expect(home.pendingSync, isFalse);
    expect(home.cachedAt, isNull);
    expect(home.syncNotice, isNull);
    expect(
      [for (final resident in home.residents) resident.record.residentId],
      ['alice', 'ai1'],
    );
    expect(storage.snapshot, isNull);
    expect(storage.writes, 0);
  });

  test('a cache with only an own-AI villa still opens the owner default, not that villa', () async {
    final storage = _MemoryPersistence(
      _cache(layouts: {'ai1': _layout('ai1', style: 'cyber')}),
    );

    final home = await _repository(storage).enter();

    expect(home.localDefault, isTrue);
    expect(home.layout.spaceId, 'alice');
    expect(home.layout.style, 'modern');
    expect(home.pendingSync, isFalse);
    expect(storage.writes, 0);
  });

  test(
    'a pending owner layout wins without turning a default into a sync record',
    () async {
      final pending = _layout('alice', style: 'cyber', version: 4);
      final storage = _MemoryPersistence(
        _cache(
          layouts: {'alice': _layout('alice', version: 3)},
          pending: pending,
        ),
      );

      final home = await _repository(storage).enter();

      expect(home.localDefault, isFalse);
      expect(home.layout.style, 'cyber');
      expect(home.layout.version, 4);
      expect(home.pendingSync, isTrue);
      expect(storage.writes, 0);
    },
  );
}
