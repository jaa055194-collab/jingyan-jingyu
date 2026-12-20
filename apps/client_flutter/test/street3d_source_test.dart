import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/street3d_protocol.dart';
import 'package:client_flutter/features/world/street3d_source.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

final _now = DateTime.utc(2026, 11, 26);
const _missing = HostRequestException(
  Failure(FailureCode.notFound, 'layout not found'),
);
const _down = HostRequestException(Failure(FailureCode.unavailable, 'down'));

WorldSpaceLayout _layout(String id) => WorldSpaceLayout(
  spaceId: id,
  version: 2,
  style: 'forest',
  mainColor: null,
  rooms: const [],
  updatedAt: _now,
);

WorldPresenceRecord _rec(String id, String spaceId) => WorldPresenceRecord(
  residentId: id,
  spaceId: spaceId,
  x: 0,
  y: 0,
  z: -2,
  motion: 'idle',
  updatedAt: _now,
);

// Each map value is the answer for that space: a layout or presence list, or
// the error to throw. Spaces that are not listed answer notFound.
HostStreet3DDataSource _source({
  Map<String, Object> layouts = const {},
  Map<String, Object> presence = const {},
  List<FriendContact> friends = const [],
  Object? friendsError,
  List<ShellOwnedAi> ownAis = const [],
  List<String>? reads,
  List<String>? presenceReads,
}) => HostStreet3DDataSource(
  selfId: 'alice',
  ownAis: ownAis,
  readLayout: (id) async {
    reads?.add(id);
    final answer = layouts[id] ?? _missing;
    if (answer is WorldSpaceLayout) return answer;
    throw answer;
  },
  readPresence: (id) async {
    presenceReads?.add(id);
    final answer = presence[id] ?? _missing;
    if (answer is List<WorldPresenceRecord>) return answer;
    throw answer;
  },
  readFriends: () async {
    final error = friendsError;
    if (error != null) throw error;
    return friends;
  },
);

/// Records the R3/W5 calls HostStreet3DDataSource forwards to its WorldApi.
class _RecordingWorldApi extends WorldApi {
  _RecordingWorldApi()
    : super(HostConnection(Uri.parse('http://127.0.0.1:1'), 'fixture'));

  final interactCalls = <Map<String, Object?>>[];
  final heartbeatCalls = <(String, List<String>?)>[];
  final recoveryCalls = <String>[];
  final journeyCalls = <Map<String, Object?>>[];

  @override
  Future<WorldInteractReceipt> interact({
    required String spaceId,
    required String commandId,
    required String action,
    required String objectId,
    String? slotId,
    int? expectedObjectRevision,
    int? layoutVersion,
    WorldInteractTarget? target,
    bool sendSlotId = false,
  }) async {
    interactCalls.add({
      'spaceId': spaceId,
      'commandId': commandId,
      'action': action,
      'objectId': objectId,
      'slotId': slotId,
      'expectedObjectRevision': expectedObjectRevision,
      'layoutVersion': layoutVersion,
      'target': target?.toJson(),
      'sendSlotId': sendSlotId,
    });
    return WorldInteractReceipt(
      commandId: commandId,
      action: action,
      objectId: objectId,
      completed: true,
      state: action == 'light.toggle' ? 'on' : 'occupied',
      objectRevision: 3,
      layoutVersion: layoutVersion ?? 1,
    );
  }

  @override
  Future<WorldInteractHeartbeat> interactHeartbeat({
    required String spaceId,
    List<String>? claimIds,
  }) async {
    heartbeatCalls.add((spaceId, claimIds));
    return const WorldInteractHeartbeat(
      claims: <WorldInteractClaim>[],
      layoutVersion: 2,
    );
  }

  @override
  Future<WorldSpaceRecovery> recovery(String spaceId) async {
    recoveryCalls.add(spaceId);
    return WorldSpaceRecovery(
      spaceId: spaceId,
      epoch: 'ep1',
      generation: 2,
      recoveredAt: _now,
      restarted: true,
      self: const WorldRecoverySelf(
        residentId: 'alice',
        spaceId: 'bob',
        x: 10.5,
        y: 0,
        z: -6,
        motion: 'idle',
        roomId: 'foyer',
        cellId: 'foyer',
        location: 'indoor',
      ),
      endedVisitIds: const [],
      journeys: const [],
      layoutVersion: 2,
    );
  }

  @override
  Future<WorldJourney> startJourney({
    required String hostOwnerId,
    required String location,
    required Map<String, Object?> graph,
    String? invitationToken,
  }) async {
    journeyCalls.add({
      'hostOwnerId': hostOwnerId,
      'location': location,
      'invitationToken': invitationToken,
    });
    return WorldJourney(
      journeyId: 'j1',
      residentId: 'alice',
      hostOwnerId: hostOwnerId,
      location: location,
      status: 'en_route',
      updatedAt: _now,
    );
  }
}

HostStreet3DDataSource _interactSource(_RecordingWorldApi api) =>
    HostStreet3DDataSource(
      selfId: 'alice',
      readLayout: (id) async => _layout(id),
      readPresence: (id) async => const <WorldPresenceRecord>[],
      worldApi: api,
    );

void main() {
  test(
    'the street holds the account, its AIs and its friends that have a villa',
    () async {
      final street = await _source(
        ownAis: const [
          ShellOwnedAi(accountId: 'ai1', displayName: '小鲸', disabled: false),
          ShellOwnedAi(accountId: 'ai2', displayName: '停用', disabled: true),
        ],
        friends: const [
          FriendContact(
            accountId: 'bob',
            displayName: '阿青',
            state: FriendState.friends,
          ),
          FriendContact(
            accountId: 'carol',
            displayName: '待通过',
            state: FriendState.outgoingPending,
          ),
        ],
        layouts: {
          'alice': _layout('alice'),
          'ai2': _layout('ai2'),
          'bob': _layout('bob'),
          'carol': _layout('carol'),
        },
      ).loadStreet();
      // ai1 has saved no layout yet, ai2 is disabled and carol is not a friend.
      expect(street.spaceIds, ['alice', 'bob']);
      expect([for (final s in street.spaces) s.slot], [0, 1]);
      expect([for (final s in street.spaces) s.label], ['我的别墅', '阿青']);
      expect(
        [for (final s in street.spaces) s.relation],
        [Street3DRelation.self, Street3DRelation.friend],
      );
      expect(street.people.keys, ['alice', 'ai1', 'bob']);
      expect(street.failedSpaces, 0);
      expect(street.friendsFailed, isFalse);
    },
  );

  test('a friend list that fails still shows the own villa', () async {
    final street = await _source(
      friendsError: _down,
      layouts: {'alice': _layout('alice')},
    ).loadStreet();
    expect(street.spaceIds, ['alice']);
    expect(street.friendsFailed, isTrue);
  });

  test(
    'villas that fail are counted; a street with nothing to show is an error',
    () async {
      final partly = await _source(
        friends: const [
          FriendContact(
            accountId: 'bob',
            displayName: '阿青',
            state: FriendState.friends,
          ),
        ],
        layouts: {'alice': _layout('alice'), 'bob': _down},
      ).loadStreet();
      expect(partly.spaceIds, ['alice']);
      expect(partly.failedSpaces, 1);
      expect(partly.failedSpaceIds, {'bob'});
      await expectLater(
        _source(layouts: {'alice': _down}).loadStreet(),
        throwsA(same(_down)),
      );
    },
  );

  test('no saved layout anywhere is an empty street, not an error', () async {
    final street = await _source().loadStreet();
    expect(street.spaces, isEmpty);
    expect(street.failedSpaces, 0);
    expect(street.failedSpaceIds, isEmpty);
  });

  test('an owner with no villa leaves its place to the next; a failed one keeps it', () async {
    String friend(int i) => 'f${i.toString().padLeft(2, '0')}';
    final reads = <String>[];
    final street = await _source(
      friends: [
        for (var i = 1; i <= 13; i++)
          FriendContact(
            accountId: friend(i),
            displayName: '朋友$i',
            state: FriendState.friends,
          ),
      ],
      layouts: {
        'alice': _layout('alice'),
        for (var i = 2; i <= 13; i++)
          friend(i): i == 3 ? _down : _layout(friend(i)),
      },
      reads: reads,
    ).loadStreet();
    // f01 has no villa, so f12 is read in a second batch. f03 could not be
    // read but keeps its place, so the street is full without f13.
    expect(reads, ['alice', for (var i = 1; i <= 12; i++) friend(i)]);
    expect(street.spaceIds, [
      'alice',
      friend(2),
      for (var i = 4; i <= 12; i++) friend(i),
    ]);
    expect(street.failedSpaces, 1);
    expect(
      [for (final s in street.spaces) s.slot],
      [for (var i = 0; i < 11; i++) i],
    );
  });

  test('presence merges the spaces and lists each resident once', () async {
    final source = _source(
      presence: {
        'alice': [_rec('alice', 'alice'), _rec('ai1', 'alice')],
        'bob': [_rec('ai1', 'bob'), _rec('bob', 'bob')],
      },
    );
    final records = await source.presence(['alice', 'bob', 'gone']);
    expect([for (final r in records) r.residentId], ['alice', 'ai1', 'bob']);
    await expectLater(
      _source(presence: {'alice': _down}).presence(['alice']),
      throwsA(same(_down)),
    );
  });

  test('residents are named from the people on the street', () {
    const street = Street3DStreet(
      spaces: [],
      people: {'alice': Street3DPerson('我', Street3DRole.self)},
    );
    final me = street.resident(_rec('alice', 'alice'));
    final stranger = street.resident(_rec('zed', 'alice'));
    expect((me.label, me.role), ('我', Street3DRole.self));
    expect((stranger.label, stranger.role), (null, Street3DRole.other));
  });

  test(
    'presence includes the public street without duplicating residents',
    () async {
      final reads = <String>[];
      final source = _source(
        presence: {
          'alice': [_rec('alice', 'alice')],
          'street': [_rec('alice', 'street'), _rec('ai1', 'street')],
        },
        presenceReads: reads,
      );

      final records = await source.presence(['alice']);

      expect(reads, ['alice', 'street']);
      expect(
        [for (final record in records) record.residentId],
        ['alice', 'ai1'],
      );
    },
  );

  test('visit graph shares villa gates and public-street waypoints', () {
    final street = Street3DStreet(
      spaces: [
        Street3DSpace(layout: _layout('alice'), slot: 0),
        Street3DSpace(layout: _layout('bob'), slot: 1),
      ],
    );

    final graph = (street as dynamic).visitGraph(
      residentId: 'alice',
      hostOwnerId: 'bob',
    ) as Map<String, Object?>;
    final nodes = {
      for (final node in graph['nodes']! as List<Object?>)
        (node! as Map<String, Object?>)['id']: node,
    };
    final edges = graph['edges']! as List<Object?>;

    expect(nodes['home:alice'], {
      'id': 'home:alice',
      'spaceId': 'alice',
      'x': 0.0,
      'y': 0.0,
      'z': 0.5,
    });
    expect(nodes['street-gate:alice'], {
      'id': 'street-gate:alice',
      'spaceId': 'street',
      'x': 0.0,
      'y': 0.0,
      'z': 5.0,
    });
    expect(nodes['street-gate:bob'], {
      'id': 'street-gate:bob',
      'spaceId': 'street',
      'x': 0.0,
      'y': 0.0,
      'z': -5.0,
    });
    expect(nodes['yard:bob'], {
      'id': 'yard:bob',
      'spaceId': 'bob',
      'x': 0.0,
      'y': 0.0,
      'z': -3.0,
    });
    expect(nodes, isNot(contains('yard:alice')));
    expect(nodes, isNot(contains('door:alice')));
    expect(edges, hasLength(8));
    expect(
      edges.cast<Map<String, Object?>>().any(
        (edge) =>
            edge['from'] == 'street-gate:alice' &&
            edge['to'] == 'street-cross:0' &&
            edge['bidirectional'] == true,
      ),
      isTrue,
    );
  });

  test('visit graph keeps third-party villas as street waypoints only', () {
    final street = Street3DStreet(
      spaces: [
        Street3DSpace(layout: _layout('alice'), slot: 0),
        Street3DSpace(layout: _layout('carol'), slot: 1),
        Street3DSpace(layout: _layout('bob'), slot: 2),
      ],
    );

    final graph = street.visitGraph(residentId: 'alice', hostOwnerId: 'bob');
    final ids = {
      for (final node in graph['nodes']! as List<Object?>)
        (node! as Map<String, Object?>)['id'],
    };

    expect(ids, contains('street-gate:carol'));
    expect(ids, isNot(contains('home:carol')));
    expect(ids, isNot(contains('yard:carol')));
  });

  test(
    'residents use one global street coordinate frame across gate handoffs',
    () {
      final street = Street3DStreet(
        spaces: [
          Street3DSpace(layout: _layout('alice'), slot: 0),
          Street3DSpace(layout: _layout('bob'), slot: 1),
        ],
      );

      final home = street.resident(_rec('walker', 'alice'));
      final acrossTheRoad = street.resident(_rec('walker', 'bob'));
      final onStreet = street.resident(_rec('walker', 'street'));

      // Slot 0: (0, 12) + (0, -2). Slot 1: (0, -12) - (0, -2).
      expect(
        (home.record.spaceId, home.record.x, home.record.z),
        ('street', 0, 10),
      );
      expect(
        (
          acrossTheRoad.record.spaceId,
          acrossTheRoad.record.x,
          acrossTheRoad.record.z,
        ),
        ('street', 0, -10),
      );
      expect(onStreet.record.spaceId, 'street');
      expect((onStreet.record.x, onStreet.record.z), (0, -2));
    },
  );

  group('R3/W5 online interact, heartbeat, recovery and indoor visit', () {
    test('capabilities require an online WorldApi', () {
      final api = _RecordingWorldApi();
      final online = _interactSource(api);
      expect(online.interactAvailable, isTrue);
      expect(online.recoveryAvailable, isTrue);
      final offline = _source();
      expect(offline.interactAvailable, isFalse);
      expect(offline.recoveryAvailable, isFalse);
    });

    test('interact forwards the full request and returns the receipt', () async {
      final api = _RecordingWorldApi();
      final source = _interactSource(api);
      final receipt = await source.interact(
        spaceId: 'alice',
        commandId: 'w5-1',
        action: 'item.place',
        objectId: 'furn:item-1',
        slotId: '@carry',
        expectedObjectRevision: 4,
        layoutVersion: 2,
        target: const WorldInteractTarget(x: 1.5, z: -2.0, yaw: 0.5),
      );
      expect(receipt.completed, isTrue);
      expect(receipt.objectRevision, 3);
      expect(api.interactCalls.single, {
        'spaceId': 'alice',
        'commandId': 'w5-1',
        'action': 'item.place',
        'objectId': 'furn:item-1',
        'slotId': '@carry',
        'expectedObjectRevision': 4,
        'layoutVersion': 2,
        'target': {'x': 1.5, 'z': -2.0, 'yaw': 0.5},
        'sendSlotId': false,
      });
    });

    test('heartbeat and recovery forward their exact arguments', () async {
      final api = _RecordingWorldApi();
      final source = _interactSource(api);
      final renewed = await source.interactHeartbeat(
        spaceId: 'alice',
        claimIds: const ['claim-1'],
      );
      expect(renewed.layoutVersion, 2);
      await source.interactHeartbeat(spaceId: 'alice');
      expect(api.heartbeatCalls.map((call) => call.$1).toList(), ['alice', 'alice']);
      expect(api.heartbeatCalls[0].$2, ['claim-1']);
      expect(api.heartbeatCalls[1].$2, isNull);

      final recovery = await source.recovery(spaceId: 'bob');
      expect(recovery.generation, 2);
      expect(recovery.restarted, isTrue);
      expect(api.recoveryCalls, ['bob']);
    });

    test('startVisit forwards indoor location and the invitation token', () async {
      final api = _RecordingWorldApi();
      final source = _interactSource(api);
      final journey = await source.startVisit(
        hostOwnerId: 'bob',
        graph: const {
          'nodes': <Object?>[],
          'edges': <Object?>[],
        },
        location: 'indoor',
        invitationToken: 'invite-test-token',
      );
      expect(journey.location, 'indoor');
      expect(api.journeyCalls.single, {
        'hostOwnerId': 'bob',
        'location': 'indoor',
        'invitationToken': 'invite-test-token',
      });
      // Defaults stay the v2.1 yard visit.
      await source.startVisit(
        hostOwnerId: 'bob',
        graph: const {
          'nodes': <Object?>[],
          'edges': <Object?>[],
        },
      );
      expect(api.journeyCalls.last, {
        'hostOwnerId': 'bob',
        'location': 'yard',
        'invitationToken': null,
      });
    });
  });
}
