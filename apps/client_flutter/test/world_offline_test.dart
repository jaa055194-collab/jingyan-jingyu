import 'dart:convert';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/features/world/world_offline.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

final _now = DateTime.utc(2026, 11, 30);
const _down = HostRequestException(Failure(FailureCode.unavailable, 'down'));
const _conflict = HostRequestException(
  Failure(FailureCode.conflict, 'conflict'),
);
const _notFound = HostRequestException(
  Failure(FailureCode.notFound, 'not found'),
);

class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => snapshot;

  @override
  Future<void> write(Map<String, Object?> value) async {
    writes += 1;
    snapshot = value;
  }
}

class _FailingWritePersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async => snapshot;

  @override
  Future<void> write(Map<String, Object?> value) async {
    throw StateError('vault write failed');
  }
}

typedef _SaveCall = ({
  String spaceId,
  int expectedVersion,
  String style,
  String? mainColor,
  List<WorldRoomLayout> rooms,
});

class _FakeWorldApi extends WorldApi {
  _FakeWorldApi()
    : super(HostConnection(Uri.parse('http://fixture.invalid'), 'x'));

  final Map<String, Object> layouts = {};
  final Map<String, Object> presenceAnswers = {};
  final List<_SaveCall> saves = [];
  Object? saveAnswer;
  WorldSpaceLayout Function(_SaveCall call)? onSave;
  int layoutCalls = 0;
  int presenceCalls = 0;
  final presenceReads = <String>[];
  String? journeyHost;
  Map<String, Object?>? journeyGraph;
  int currentJourneyCalls = 0;
  final journey = WorldJourney(
    journeyId: 'j1',
    residentId: 'alice',
    hostOwnerId: 'bob',
    location: 'yard',
    status: 'en_route',
    updatedAt: _now,
  );

  @override
  Future<WorldSpaceLayout> layout(String spaceId) async {
    layoutCalls += 1;
    final answer = layouts[spaceId] ?? _notFound;
    if (answer is WorldSpaceLayout) return answer;
    throw answer;
  }

  @override
  Future<List<WorldPresenceRecord>> presence(String spaceId) async {
    presenceCalls += 1;
    presenceReads.add(spaceId);
    final answer = presenceAnswers[spaceId] ?? _notFound;
    if (answer is List<WorldPresenceRecord>) return answer;
    throw answer;
  }

  @override
  Future<WorldJourney> startJourney({
    required String hostOwnerId,
    required String location,
    required Map<String, Object?> graph,
    String? invitationToken,
  }) async {
    journeyHost = hostOwnerId;
    journeyGraph = graph;
    return journey;
  }

  @override
  Future<WorldJourney?> currentJourney() async {
    currentJourneyCalls += 1;
    return journey;
  }

  final walkSelfCalls =
      <
        ({
          String spaceId,
          double dx,
          double dz,
          int? seq,
          String? cellId,
          String? location,
        })
      >[];
  WorldHomeEntry? enterHomeReply;
  WorldDoorState? doorReply;

  @override
  Future<WorldWalkSnapshot> walkSelf({
    required String spaceId,
    required double dx,
    required double dz,
    double? speed,
    int? seq,
    String? cellId,
    String? location,
  }) async {
    walkSelfCalls.add((
      spaceId: spaceId,
      dx: dx,
      dz: dz,
      seq: seq,
      cellId: cellId,
      location: location,
    ));
    return WorldWalkSnapshot(
      seq: seq ?? 0,
      record: WorldPresenceRecord(
        residentId: 'alice',
        spaceId: spaceId,
        x: 1,
        y: 0,
        z: 2,
        motion: 'idle',
        updatedAt: _now,
        location: location,
        cellId: cellId,
      ),
    );
  }

  @override
  Future<WorldHomeEntry> enterHome({
    required String spaceId,
    String? doorId,
  }) async {
    return enterHomeReply ??
        WorldHomeEntry(
          layout: _layout(spaceId),
          positions: const [],
          doors: [
            WorldDoorState(
              doorId: doorId ?? 'front',
              state: 'closed',
              revision: 1,
            ),
          ],
        );
  }

  @override
  Future<WorldDoorState> interactDoor({
    required String spaceId,
    required String doorId,
    bool? open,
    bool? locked,
    int? expectedRevision,
    String? commandId,
  }) async {
    return doorReply ??
        WorldDoorState(
          doorId: doorId,
          state: locked != null
              ? (locked ? 'locked' : 'closed')
              : (open ?? true)
              ? 'open'
              : 'closed',
          revision: 2,
          pendingClose: true,
        );
  }

  @override
  Future<WorldWalkSnapshot> roomChange({
    required String spaceId,
    required String roomId,
    required int seq,
  }) => walkSelf(
    spaceId: spaceId,
    dx: 0,
    dz: 0,
    cellId: roomId,
    location: 'indoor',
    seq: seq,
  );

  final subscribeHomeCalls = <(String, int?, String?)>[];

  @override
  Future<WorldSubscriptionReceipt> subscribeHome({
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async {
    subscribeHomeCalls.add((spaceId, afterSeq, epoch));
    return WorldSubscriptionReceipt.fromJson({
      'spaceId': spaceId,
      'epoch': epoch ?? 'ep1',
      'seq': (afterSeq ?? 0) + 1,
      'tServer': 1200,
      'full': true,
      'reset': false,
      'replayed': 0,
      'gap': false,
      'frozen': false,
    });
  }

  @override
  Future<WorldSpaceLayout> saveLayout({
    required String spaceId,
    required int expectedVersion,
    required String style,
    String? mainColor,
    required List<WorldRoomLayout> rooms,
  }) async {
    final call = (
      spaceId: spaceId,
      expectedVersion: expectedVersion,
      style: style,
      mainColor: mainColor,
      rooms: rooms,
    );
    saves.add(call);
    final onSave = this.onSave;
    if (onSave != null) return onSave(call);
    final answer = saveAnswer;
    if (answer is WorldSpaceLayout) return answer;
    if (answer != null) throw answer;
    throw StateError('no save answer');
  }
}

WorldRoomLayout _room({
  String id = 'r1',
  String name = '客厅',
  String itemPrefix = 'item',
}) => WorldRoomLayout(
  roomId: id,
  name: name,
  furniture: [
    WorldFurniturePlacement(
      itemId: '$itemPrefix-0',
      assetId: 'preset:sofa',
      x: 1,
      y: 0,
      z: 2,
      rotation: 0.5,
    ),
  ],
);

WorldSpaceLayout _layout(
  String id, {
  int version = 1,
  String style = 'forest',
  String? mainColor,
  List<WorldRoomLayout>? rooms,
}) => WorldSpaceLayout(
  spaceId: id,
  version: version,
  style: style,
  mainColor: mainColor,
  rooms: rooms ?? [_room()],
  updatedAt: _now,
);

WorldPresenceRecord _rec(String residentId, String spaceId, {double x = 0}) =>
    WorldPresenceRecord(
      residentId: residentId,
      spaceId: spaceId,
      x: x,
      y: 0,
      z: -2,
      motion: 'idle',
      updatedAt: _now,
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

Map<String, Object?> _recordJson(WorldPresenceRecord record) => {
  'residentId': record.residentId,
  'spaceId': record.spaceId,
  'position': {'x': record.x, 'y': record.y, 'z': record.z},
  'motion': record.motion,
  'updatedAt': record.updatedAt.toIso8601String(),
};

const _ownAis = [
  ShellOwnedAi(accountId: 'ai1', displayName: '小鲸', disabled: false),
  ShellOwnedAi(accountId: 'ai2', displayName: '停用', disabled: true),
];

OfflineWorldDataSource _source({
  required ClientPersistence storage,
  _FakeWorldApi? api,
  bool Function()? isOnline,
  List<ShellOwnedAi> ownAis = _ownAis,
  Future<List<FriendContact>> Function()? readFriends,
}) => OfflineWorldDataSource(
  storage: storage,
  selfId: 'alice',
  ownAis: ownAis,
  api: api == null ? null : () => api,
  isOnline: isOnline ?? () => true,
  readFriends: readFriends ?? () async => const [],
);

const _friendBob = FriendContact(
  accountId: 'bob',
  displayName: '阿青',
  state: FriendState.friends,
);

void main() {
  test('online loadStreet caches only the owner and own AI layouts', () async {
    final storage = _MemoryPersistence();
    final api = _FakeWorldApi()
      ..layouts['alice'] = _layout('alice')
      ..layouts['ai1'] = _layout('ai1')
      ..layouts['bob'] = _layout('bob')
      ..presenceAnswers['alice'] = [
        _rec('alice', 'alice'),
        _rec('ai1', 'alice', x: 2),
        _rec('bob', 'alice', x: 9),
      ];
    final source = _source(
      storage: storage,
      api: api,
      readFriends: () async => const [_friendBob],
    );

    final street = await source.loadStreet();
    expect(street.spaceIds, ['alice', 'ai1', 'bob']);
    expect(street.offline, isFalse);
    expect(street.pendingVillaSync, isFalse);

    await source.presence(['alice', 'bob']);

    final section = storage.snapshot!['world.cache.v1'] as Map;
    final layouts = section['layouts'] as Map;
    expect(layouts.keys, containsAll(['alice', 'ai1']));
    expect(layouts.keys, isNot(contains('bob')));
    final presence = section['presence'] as Map;
    expect(presence.keys, ['alice']);
    final raw = jsonEncode(storage.snapshot);
    expect(raw, isNot(contains('bob')));
    expect(raw, isNot(contains('阿青')));
  });

  test('offline loadStreet uses the cache and freezes presence', () async {
    final storage = _MemoryPersistence();
    final api = _FakeWorldApi()
      ..layouts['alice'] = _layout('alice', version: 3)
      ..layouts['ai1'] = _layout('ai1')
      ..presenceAnswers['alice'] = [
        _rec('alice', 'alice'),
        _rec('ai1', 'alice', x: 2),
        _rec('bob', 'alice', x: 9),
      ];
    final online = _source(storage: storage, api: api, isOnline: () => true);
    await online.loadStreet();
    await online.presence(['alice']);

    final offline = _source(storage: storage, isOnline: () => false);
    final street = await offline.loadStreet();
    expect(street.offline, isTrue);
    expect(street.cachedAt, isNotNull);
    expect(street.spaceIds, ['alice', 'ai1']);
    expect(street.spaces.first.layout.version, 3);

    final first = await offline.presence(['alice']);
    final second = await offline.presence(['alice']);
    expect([for (final r in first) r.residentId], ['alice', 'ai1']);
    expect([for (final r in second) r.x], [for (final r in first) r.x]);
    expect(first.every((r) => r.residentId != 'bob'), isTrue);
  });

  test(
    'offline loadStreet with an empty cache opens a local default own home',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi();
      final source = _source(storage: storage, api: api, isOnline: () => false);

      final street = await source.loadStreet();

      expect(street.offline, isTrue);
      expect(street.pendingVillaSync, isFalse);
      expect(street.spaces, hasLength(1));
      expect(street.spaces.single.relation, Street3DRelation.self);
      expect(street.spaces.single.layout.spaceId, 'alice');
      expect(street.spaces.single.layout.rooms, isNotEmpty);
      expect(street.spaces.single.label, contains('本机'));
      expect(storage.writes, 0);
      expect(api.layoutCalls, 0);
      expect(api.saves, isEmpty);
    },
  );

  test(
    'an online read that fails everywhere falls back to cache or rethrows',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi()
        ..layouts['alice'] = _layout('alice')
        ..layouts['ai1'] = _layout('ai1');
      final online = _source(storage: storage, api: api);
      await online.loadStreet();

      api.layouts
        ..['alice'] = _down
        ..['ai1'] = _down;
      final fallback = _source(storage: storage, api: api);
      final street = await fallback.loadStreet();
      expect(street.offline, isTrue);
      expect(street.spaceIds, ['alice', 'ai1']);

      api.layouts
        ..['alice'] = _down
        ..['ai1'] = _down;
      await expectLater(
        _source(storage: _MemoryPersistence(), api: api).loadStreet(),
        throwsA(same(_down)),
      );
    },
  );

  test(
    'a partial online read keeps failed villas; a 404 clears them',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi()
        ..layouts['alice'] = _layout('alice')
        ..layouts['ai1'] = _layout('ai1');
      // Seed the encrypted cache with the owner and its AI.
      await _source(storage: storage, api: api).loadStreet();

      // A transient AI read failure returns a partial street. The AI keeps its
      // cached villa instead of disappearing from the next offline street.
      api.layouts['ai1'] = _down;
      final partial = await _source(storage: storage, api: api).loadStreet();
      expect(partial.spaceIds, ['alice']);
      expect(partial.failedSpaces, 1);
      expect(partial.failedSpaceIds, contains('ai1'));
      final offline = await _source(
        storage: storage,
        isOnline: () => false,
      ).loadStreet();
      expect(offline.spaceIds, ['alice', 'ai1']);

      // A later successful read with a 404 for the AI proves there is no villa:
      // the stale cached row is dropped.
      api.layouts.remove('ai1');
      final full = await _source(storage: storage, api: api).loadStreet();
      expect(full.spaceIds, ['alice']);
      expect(full.failedSpaces, 0);
      final after = await _source(
        storage: storage,
        isOnline: () => false,
      ).loadStreet();
      expect(after.spaceIds, ['alice']);
    },
  );

  test(
    'saveOwnVilla generates deterministic legal layouts for five styles',
    () async {
      const styles = [
        'seaside',
        'forest',
        'modern',
        'cyber',
        'chinese_courtyard',
      ];
      for (final style in styles) {
        final storage = _MemoryPersistence();
        final source = _source(storage: storage, isOnline: () => false);
        final first = await source.saveOwnVilla(
          style: style,
          mainColor: '#4F8FBF',
        );
        expect(first.spaceId, 'alice');
        expect(first.style, style);
        expect(first.mainColor, '#4F8FBF');
        expect(first.version, 1);
        expect(first.rooms, isNotEmpty);
        final roomIds = <String>{};
        for (final room in first.rooms) {
          expect(room.roomId, isNotEmpty);
          expect(room.roomId.length, lessThanOrEqualTo(64));
          expect(roomIds.add(room.roomId), isTrue);
          expect(room.name, isNotEmpty);
          final itemIds = <String>{};
          for (final item in room.furniture) {
            expect(itemIds.add(item.itemId), isTrue);
            expect(item.assetId, startsWith('preset:'));
            expect(
              item.x.isFinite && item.y.isFinite && item.z.isFinite,
              isTrue,
            );
            expect(item.rotation.isFinite, isTrue);
          }
        }
        expect(source.pendingVillaSync, isTrue);
        expect(source.cachedOwnVilla?.style, style);
        expect(source.cachedAt, isNotNull);
        final section = storage.snapshot!['world.cache.v1'] as Map;
        expect((section['pendingVilla'] as Map)['style'], style);

        final second = await source.saveOwnVilla(
          style: style,
          mainColor: '#4F8FBF',
        );
        expect(second.rooms.length, first.rooms.length);
        for (var i = 0; i < first.rooms.length; i++) {
          expect(second.rooms[i].roomId, first.rooms[i].roomId);
          expect(second.rooms[i].name, first.rooms[i].name);
          expect(
            second.rooms[i].furniture.length,
            first.rooms[i].furniture.length,
          );
        }
      }
      final source = _source(
        storage: _MemoryPersistence(),
        isOnline: () => false,
      );
      await expectLater(
        source.saveOwnVilla(style: 'unknown'),
        throwsFormatException,
      );
    },
  );

  test(
    'saveOwnVilla keeps pending offline and flush syncs with expectedVersion 0',
    () async {
      final storage = _MemoryPersistence();
      var online = false;
      final api = _FakeWorldApi();
      final source = _source(
        storage: storage,
        api: api,
        isOnline: () => online,
      );
      final local = await source.saveOwnVilla(style: 'forest');
      expect(source.pendingVillaSync, isTrue);
      expect(api.saves, isEmpty);

      online = true;
      api.onSave = (call) => _layout(
        'alice',
        version: 1,
        style: call.style,
        mainColor: call.mainColor,
        rooms: call.rooms,
      );
      await source.flush();
      expect(api.saves, hasLength(1));
      expect(api.saves.single.expectedVersion, 0);
      expect(api.saves.single.style, 'forest');
      expect(source.pendingVillaSync, isFalse);
      expect(source.failedNotice, isNull);
      final section = storage.snapshot!['world.cache.v1'] as Map;
      expect(section.containsKey('pendingVilla'), isFalse);
      expect((section['layouts'] as Map)['alice'], isNotNull);
      expect(source.cachedOwnVilla?.version, 1);
      expect(local.rooms.length, greaterThan(0));
    },
  );

  test('flush treats a 409 with identical content as already synced', () async {
    final storage = _MemoryPersistence();
    var online = false;
    final api = _FakeWorldApi();
    final source = _source(storage: storage, api: api, isOnline: () => online);
    final local = await source.saveOwnVilla(style: 'forest');
    online = true;
    api.onSave = (_) => throw _conflict;
    api.layouts['alice'] = _layout(
      'alice',
      version: 3,
      style: local.style,
      mainColor: local.mainColor,
      rooms: local.rooms,
    );

    await source.flush();
    expect(api.saves, hasLength(1));
    expect(source.pendingVillaSync, isFalse);
    expect(source.failedNotice, isNull);
    expect(source.cachedOwnVilla?.version, 3);
  });

  test(
    'flush retries once with the latest version after a real conflict',
    () async {
      final storage = _MemoryPersistence();
      var online = false;
      final api = _FakeWorldApi();
      final source = _source(
        storage: storage,
        api: api,
        isOnline: () => online,
      );
      await source.saveOwnVilla(style: 'forest');
      online = true;
      var puts = 0;
      api.onSave = (call) {
        puts += 1;
        if (puts == 1) throw _conflict;
        return _layout(
          'alice',
          version: 6,
          style: call.style,
          mainColor: call.mainColor,
          rooms: call.rooms,
        );
      };
      api.layouts['alice'] = _layout(
        'alice',
        version: 5,
        style: 'cyber',
        rooms: [_room(id: 'other', name: '工作间')],
      );

      await source.flush();
      expect(api.saves, hasLength(2));
      expect(api.saves[0].expectedVersion, 0);
      expect(api.saves[1].expectedVersion, 5);
      expect(source.pendingVillaSync, isFalse);
      expect(source.cachedOwnVilla?.version, 6);
    },
  );

  test('a second conflict keeps pending and reports a failed notice', () async {
    final storage = _MemoryPersistence();
    var online = false;
    final api = _FakeWorldApi();
    final source = _source(storage: storage, api: api, isOnline: () => online);
    await source.saveOwnVilla(style: 'forest');
    online = true;
    api.onSave = (_) => throw _conflict;
    api.layouts['alice'] = _layout(
      'alice',
      version: 5,
      style: 'cyber',
      rooms: [_room(id: 'other', name: '工作间')],
    );

    await source.flush();
    expect(api.saves, hasLength(2));
    expect(source.pendingVillaSync, isTrue);
    expect(source.failedNotice, contains('冲突'));
  });

  test('a transient flush failure stops silently and keeps pending', () async {
    final storage = _MemoryPersistence();
    var online = false;
    final api = _FakeWorldApi();
    final source = _source(storage: storage, api: api, isOnline: () => online);
    await source.saveOwnVilla(style: 'forest');
    online = true;
    api.onSave = (_) => throw _down;

    await source.flush();
    expect(api.saves, hasLength(1));
    expect(source.pendingVillaSync, isTrue);
    expect(source.failedNotice, isNull);
  });

  test(
    'a 404 during flush is permanent and keeps pending with a notice',
    () async {
      final storage = _MemoryPersistence();
      var online = false;
      final api = _FakeWorldApi();
      final source = _source(
        storage: storage,
        api: api,
        isOnline: () => online,
      );
      await source.saveOwnVilla(style: 'forest');
      online = true;
      api.onSave = (_) => throw _notFound;

      await source.flush();
      expect(source.pendingVillaSync, isTrue);
      expect(source.failedNotice, isNotNull);
    },
  );

  test(
    'cache bounds layouts to 12 spaces and presence to 8 residents',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi()..layouts['alice'] = _layout('alice');
      final ais = [
        for (var i = 0; i < 14; i++)
          ShellOwnedAi(accountId: 'ai$i', displayName: 'AI$i', disabled: false),
      ];
      for (var i = 0; i < 14; i++) {
        api.layouts['ai$i'] = _layout('ai$i');
      }
      api.presenceAnswers['alice'] = [
        _rec('alice', 'alice'),
        for (var i = 0; i < 14; i++) _rec('ai$i', 'alice', x: i.toDouble()),
      ];
      final source = _source(storage: storage, api: api, ownAis: ais);
      final street = await source.loadStreet();
      expect(street.spaces.length, lessThanOrEqualTo(12));
      await source.presence(['alice']);
      final section = storage.snapshot!['world.cache.v1'] as Map;
      expect((section['layouts'] as Map).length, lessThanOrEqualTo(12));
      final cachedPresence = (section['presence'] as Map)['alice'] as List;
      expect(cachedPresence.length, 8);
    },
  );

  test(
    'cache tolerates bad rows but rejects a corrupt pending villa',
    () async {
      final storage = _MemoryPersistence();
      storage.snapshot = {
        'world.cache.v1': {
          'version': 1,
          'at': _now.toIso8601String(),
          'layouts': {
            'alice': _layoutJson(_layout('alice')),
            'ai1': {'broken': true},
            'bob': _layoutJson(_layout('bob')),
          },
          'presence': {
            'alice': [
              _recordJson(_rec('alice', 'alice')),
              {'broken': true},
              _recordJson(_rec('bob', 'alice')),
            ],
          },
        },
      };
      final source = _source(storage: storage, isOnline: () => false);
      final street = await source.loadStreet();
      expect(street.spaceIds, ['alice']);
      final records = await source.presence(['alice']);
      expect([for (final r in records) r.residentId], ['alice']);

      storage.snapshot = {
        'world.cache.v1': {
          'version': 1,
          'at': _now.toIso8601String(),
          'layouts': <String, Object?>{},
          'pendingVilla': {'spaceId': 'alice'},
        },
      };
      await expectLater(
        _source(storage: storage, isOnline: () => false).loadStreet(),
        throwsFormatException,
      );
    },
  );

  test('a pending villa overlays the cached street after a restart', () async {
    final storage = _MemoryPersistence();
    final saved = await _source(
      storage: storage,
      isOnline: () => false,
    ).saveOwnVilla(style: 'cyber', mainColor: '#8A7BB8');
    expect(saved.style, 'cyber');

    final restarted = _source(storage: storage, isOnline: () => false);
    final street = await restarted.loadStreet();
    expect(street.offline, isTrue);
    expect(street.pendingVillaSync, isTrue);
    expect(street.spaces, hasLength(1));
    expect(street.spaces.single.layout.style, 'cyber');
    expect(street.spaces.single.layout.mainColor, '#8A7BB8');
    expect(restarted.cachedOwnVilla?.style, 'cyber');
  });

  test(
    'presence online passes visitors through but never caches them',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi()
        ..layouts['alice'] = _layout('alice')
        ..presenceAnswers['alice'] = [
          _rec('alice', 'alice'),
          _rec('visitor', 'alice', x: 7),
        ];
      final source = _source(storage: storage, api: api);
      final records = await source.presence(['alice']);
      expect([for (final r in records) r.residentId], ['alice', 'visitor']);
      final raw = jsonEncode(storage.snapshot);
      expect(raw, isNot(contains('visitor')));
    },
  );

  test('display versions grow across draft edits and sync receipts', () async {
    final storage = _MemoryPersistence();
    var online = true;
    final api = _FakeWorldApi()
      ..layouts['alice'] = _layout('alice', version: 2);
    final source = _source(storage: storage, api: api, isOnline: () => online);
    final first = await source.loadStreet();
    final beforeEdit = first.spaces.single.displayVersion!;
    expect(beforeEdit, greaterThanOrEqualTo(2));

    online = false;
    await source.saveOwnVilla(style: 'forest');
    final draft = await source.loadStreet();
    final afterEdit = draft.spaces.single.displayVersion!;
    expect(draft.spaces.single.layout.version, 3);
    expect(afterEdit, greaterThan(beforeEdit));

    online = true;
    api.onSave = (call) => _layout(
      'alice',
      version: 3,
      style: call.style,
      mainColor: call.mainColor,
      rooms: call.rooms,
    );
    await source.flush();
    final synced = await source.loadStreet();
    final afterSync = synced.spaces.single.displayVersion!;
    expect(afterSync, greaterThan(afterEdit));
    expect(afterSync, greaterThan(synced.spaces.single.layout.version));
  });

  test('empty offline presence synthesises self and own AIs as idle', () async {
    const ownAis = [
      ShellOwnedAi(accountId: 'ai1', displayName: '小鲸', disabled: false),
      ShellOwnedAi(accountId: 'ai2', displayName: '停用', disabled: true),
      ShellOwnedAi(accountId: 'ai3', displayName: '小海', disabled: false),
    ];
    final storage = _MemoryPersistence();
    final api = _FakeWorldApi()
      ..layouts['alice'] = _layout('alice')
      ..layouts['ai1'] = _layout('ai1');
    final online = _source(storage: storage, api: api, ownAis: ownAis);
    await online.loadStreet();

    final offline = _source(
      storage: storage,
      isOnline: () => false,
      ownAis: ownAis,
    );
    final street = await offline.loadStreet();
    expect(street.spaceIds, ['alice', 'ai1']);
    final records = await offline.presence(street.spaceIds);
    expect([for (final r in records) r.residentId], ['alice', 'ai1', 'ai3']);
    expect(records.every((r) => r.motion == 'idle'), isTrue);
    expect(records.first.spaceId, 'alice');
    expect(records[1].spaceId, 'ai1');
    // ai3 has no villa of its own, so it stays in the owner's yard.
    expect(records[2].spaceId, 'alice');
  });

  test(
    'online wrapper polls street presence without caching that space',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi()
        ..presenceAnswers['alice'] = <WorldPresenceRecord>[]
        ..presenceAnswers['street'] = [_rec('ai1', 'street', x: 6)];
      final source = _source(storage: storage, api: api);

      final records = await source.presence(['alice']);

      expect(api.presenceReads, ['alice', 'street']);
      expect(records.single.spaceId, 'street');
      expect(records.single.residentId, 'ai1');
      expect(
        jsonEncode(storage.snapshot),
        isNot(contains('"spaceId":"street"')),
      );
    },
  );

  test(
    'online wrapper delegates visits while offline wrapper denies them',
    () async {
      final storage = _MemoryPersistence();
      final api = _FakeWorldApi();
      final online = _source(storage: storage, api: api);
      expect(online, isA<Street3DVisitSource>());
      final visits = online as Street3DVisitSource;
      expect(visits.visitAvailable, isTrue);
      final graph = <String, Object?>{
        'nodes': <Object?>[],
        'edges': <Object?>[],
      };

      final started = await visits.startVisit(hostOwnerId: 'bob', graph: graph);
      expect(started.journeyId, 'j1');
      expect(api.journeyHost, 'bob');
      expect(api.journeyGraph, same(graph));
      expect(await visits.currentVisit(), same(api.journey));

      final offline = _source(
        storage: storage,
        api: api,
        isOnline: () => false,
      ) as Street3DVisitSource;
      expect(offline.visitAvailable, isFalse);
      await expectLater(
        offline.startVisit(hostOwnerId: 'bob', graph: graph),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unavailable,
          ),
        ),
      );
    },
  );

  test(
    'cache write failures stay best-effort but a draft save fails',
    () async {
      final storage = _FailingWritePersistence();
      final api = _FakeWorldApi()..layouts['alice'] = _layout('alice');
      final source = _source(storage: storage, api: api);
      final street = await source.loadStreet();
      expect(street.spaceIds, ['alice']);
      expect(street.offline, isFalse);
      await expectLater(
        source.saveOwnVilla(style: 'forest'),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('online wrapper exposes door/indoor-walk authority and home sync; offline denies', () async {
    final storage = _MemoryPersistence();
    final api = _FakeWorldApi();
    final homeSync = HomeSyncController();
    final source = OfflineWorldDataSource(
      storage: storage,
      selfId: 'alice',
      ownAis: _ownAis,
      api: () => api,
      isOnline: () => true,
      readFriends: () async => const [],
      homeSync: homeSync,
    );
    expect(source, isA<Street3DWalkSource>());
    expect(source, isA<Street3DDoorSource>());
    expect(source, isA<Street3DIndoorWalkSource>());
    expect(source, isA<Street3DHomeSyncSource>());
    expect(source, isA<Street3DWorldSyncSource>());
    expect(source, isA<Street3DHomeResubscribeSource>());
    expect(source.homeSync, same(homeSync));
    expect(source.homeResubscribeAvailable, isTrue);

    final walk = source as Street3DWalkSource;
    final door = source as Street3DDoorSource;
    final indoor = source as Street3DIndoorWalkSource;
    expect(walk.walkAvailable, isTrue);
    expect(door.doorAvailable, isTrue);
    expect(indoor.indoorWalkAvailable, isTrue);

    final streetSnap = await walk.walk(dx: 1, dz: 0, seq: 1);
    expect(streetSnap.record.spaceId, 'street');
    expect(api.walkSelfCalls.last, (
      spaceId: 'street',
      dx: 1.0,
      dz: 0.0,
      seq: 1,
      cellId: null,
      location: null,
    ));

    final indoorSnap = await indoor.indoorWalk(
      spaceId: 'alice',
      cellId: 'living',
      dx: 0.5,
      dz: -0.5,
      seq: 2,
    );
    expect(api.walkSelfCalls.last, (
      spaceId: 'alice',
      dx: 0.5,
      dz: -0.5,
      seq: 2,
      cellId: 'living',
      location: 'indoor',
    ));
    expect(indoorSnap.record.cellId, 'living');
    expect(indoorSnap.record.location, 'indoor');

    final entry = await door.enterHome(spaceId: 'alice', doorId: 'front');
    expect(entry.layout.spaceId, 'alice');
    expect(entry.doors.single.revision, 1);

    final state = await door.doorInteract(
      spaceId: 'alice',
      doorId: 'front',
      open: false,
    );
    expect(state.state, 'closed');
    expect(state.revision, 2);
    expect(state.pendingClose, isTrue);

    await door.roomChange(spaceId: 'alice', roomId: 'bedroom', seq: 3);
    expect(api.walkSelfCalls.last, (
      spaceId: 'alice',
      dx: 0.0,
      dz: 0.0,
      seq: 3,
      cellId: 'bedroom',
      location: 'indoor',
    ));

    // Reconnect recovery: resubscribes the same home with afterSeq/epoch.
    final receipt = await source.resubscribeHome(
      spaceId: 'alice',
      afterSeq: 5,
      epoch: 'ep-1',
    );
    expect(api.subscribeHomeCalls, [('alice', 5, 'ep-1')]);
    expect(receipt.spaceId, 'alice');
    expect(receipt.seq, 6);

    // Offline: capabilities report false and every call is refused locally;
    // the page then keeps its local-only player/home instead of pretending.
    final offline = OfflineWorldDataSource(
      storage: storage,
      selfId: 'alice',
      ownAis: _ownAis,
      api: () => api,
      isOnline: () => false,
      readFriends: () async => const [],
      homeSync: homeSync,
    );
    expect((offline as Street3DWalkSource).walkAvailable, isFalse);
    expect((offline as Street3DDoorSource).doorAvailable, isFalse);
    expect((offline as Street3DIndoorWalkSource).indoorWalkAvailable, isFalse);
    expect(
      (offline as Street3DHomeResubscribeSource).homeResubscribeAvailable,
      isFalse,
    );
    final unavailable = throwsA(
      isA<HostRequestException>().having(
        (error) => error.failure.code,
        'code',
        FailureCode.unavailable,
      ),
    );
    final callsBefore = api.walkSelfCalls.length;
    await expectLater(offline.walk(dx: 1, dz: 0, seq: 1), unavailable);
    await expectLater(
      (offline as Street3DIndoorWalkSource).indoorWalk(
        spaceId: 'alice',
        cellId: 'living',
        dx: 0,
        dz: 0,
        seq: 2,
      ),
      unavailable,
    );
    await expectLater(
      (offline as Street3DDoorSource).enterHome(spaceId: 'alice'),
      unavailable,
    );
    await expectLater(
      (offline as Street3DHomeResubscribeSource).resubscribeHome(
        spaceId: 'alice',
        afterSeq: 5,
      ),
      unavailable,
    );
    expect(api.walkSelfCalls.length, callsBefore);
    expect(api.subscribeHomeCalls, hasLength(1));
  });
}
