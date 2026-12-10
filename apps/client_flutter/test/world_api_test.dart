import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

String _layoutJson() => jsonEncode({
  'spaceId': 'villa',
  'version': 2,
  'style': 'seaside',
  'mainColor': '#11aa33',
  'rooms': [
    {
      'roomId': 'living',
      'name': 'Living',
      'furniture': [
        {
          'itemId': 'sofa',
          'assetId': 'sofa_01',
          'x': 1,
          'y': 0,
          'z': 2,
          'rotation': 0.5,
        },
      ],
    },
  ],
  'updatedAt': '2026-11-17T00:00:00.000Z',
});

String _presenceJson() => jsonEncode({
  'positions': [
    {
      'residentId': 'ai',
      'spaceId': 'villa',
      'position': {'x': 1.5, 'y': 0, 'z': 2},
      'motion': 'walk',
      'updatedAt': '2026-11-17T00:00:00.000Z',
    },
  ],
});

String _avatarsJson() => jsonEncode({
  'avatars': [
    {
      'avatarId': 'av1',
      'ownerId': 'owner',
      'kind': 'live2d',
      'modelId': 'model_a',
      'profileRev': 3,
      'updatedAt': '2026-11-17T00:00:00.000Z',
    },
  ],
});

String _activeJson() =>
    jsonEncode({'modelId': 'model_a', 'profileRev': 3, 'kind': 'live2d'});

void main() {
  late HttpServer server;
  late HostConnection connection;
  late WorldApi api;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = WorldApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test(
    'read adapters use exact GET paths, bearer header and parse DTOs',
    () async {
      final requests = <(String, String, String?)>[];
      server.listen((r) async {
        await r.drain<void>();
        requests.add((
          r.method,
          r.uri.path,
          r.headers[HttpHeaders.authorizationHeader]?.single,
        ));
        final path = r.uri.path;
        if (path ==
            Routes.worldSpaceLayout.replaceFirst('{spaceId}', 'villa')) {
          r.response.write(_layoutJson());
        } else if (path ==
            Routes.worldSpacePresence.replaceFirst('{spaceId}', 'villa')) {
          r.response.write(_presenceJson());
        } else if (path == Routes.worldAvatars) {
          r.response.write(_avatarsJson());
        } else if (path == Routes.worldAvatarActive) {
          r.response.write(_activeJson());
        } else {
          r.response.statusCode = 404;
          r.response.write('{"error":"not_found"}');
        }
        await r.response.close();
      });

      final layout = await api.layout('villa');
      expect(layout.spaceId, 'villa');
      expect(layout.version, 2);
      expect(layout.style, 'seaside');
      expect(layout.mainColor, '#11aa33');
      expect(layout.rooms.single.roomId, 'living');
      expect(layout.rooms.single.furniture.single.assetId, 'sofa_01');
      expect(layout.rooms.single.furniture.single.rotation, 0.5);
      expect(layout.updatedAt, DateTime.utc(2026, 11, 17));

      final presence = await api.presence('villa');
      expect(presence.single.residentId, 'ai');
      expect(presence.single.motion, 'walk');
      expect(presence.single.x, 1.5);

      final avatars = await api.avatars();
      expect(avatars.single.avatarId, 'av1');
      expect(avatars.single.kind, 'live2d');
      expect(avatars.single.profileRev, 3);

      final active = await api.activeAvatar();
      expect(active.modelId, 'model_a');
      expect(active.profileRev, 3);
      expect(active.kind, 'live2d');

      expect(requests, hasLength(4));
      expect(requests.every((r) => r.$1 == 'GET'), isTrue);
      expect(requests.every((r) => r.$3 == 'Bearer fixture'), isTrue);
      expect(requests.map((r) => r.$2), [
        Routes.worldSpaceLayout.replaceFirst('{spaceId}', 'villa'),
        Routes.worldSpacePresence.replaceFirst('{spaceId}', 'villa'),
        Routes.worldAvatars,
        Routes.worldAvatarActive,
      ]);
    },
  );

  test(
    'avatar writes use exact POST bodies and parse the returned profile',
    () async {
      String profileJson(int revision) => jsonEncode({
        'avatarId': 'av7',
        'ownerId': 'owner',
        'kind': 'vrm',
        'modelId': 'whale',
        'profileRev': revision,
        'updatedAt': '2026-11-17T00:00:00.000Z',
      });
      final requests = <(String, String, Map<String, Object?>)>[];
      server.listen((r) async {
        final body = (jsonDecode(await utf8.decoder.bind(r).join()) as Map)
            .cast<String, Object?>();
        requests.add((r.method, r.uri.path, body));
        if (r.method == 'POST' && r.uri.path == '/api/v1/world/avatars') {
          r.response.write(profileJson(1));
        } else if (r.method == 'POST' &&
            r.uri.path == '/api/v1/world/avatars/av7/enable') {
          r.response.write(profileJson(2));
        } else {
          r.response.statusCode = 404;
          r.response.write('{"error":"not_found"}');
        }
        await r.response.close();
      });

      final created = await api.createAvatar(kind: 'vrm', modelId: 'whale');
      expect(created.avatarId, 'av7');
      expect(created.ownerId, 'owner');
      expect(created.kind, 'vrm');
      expect(created.modelId, 'whale');
      expect(created.profileRev, 1);
      expect(created.updatedAt, DateTime.utc(2026, 11, 17));

      final enabled = await api.enableAvatar(
        avatarId: created.avatarId,
        expectedRevision: created.profileRev,
      );
      expect(enabled.avatarId, 'av7');
      expect(enabled.profileRev, 2);

      expect(requests, hasLength(2));
      expect(requests[0].$1, 'POST');
      expect(requests[0].$2, '/api/v1/world/avatars');
      expect(requests[0].$3, {'kind': 'vrm', 'modelId': 'whale'});
      expect(requests[1].$1, 'POST');
      expect(requests[1].$2, '/api/v1/world/avatars/av7/enable');
      expect(requests[1].$3, {'expectedRevision': 1});
    },
  );

  test(
    'malformed avatar write responses raise readable FormatException',
    () async {
      var requests = 0;
      server.listen((r) async {
        requests++;
        await r.drain<void>();
        if (r.uri.path == '/api/v1/world/avatars') {
          r.response.write(
            jsonEncode({
              'avatarId': 'av1',
              'ownerId': 'owner',
              'kind': 'hologram',
              'modelId': 'whale',
              'profileRev': 1,
              'updatedAt': '2026-11-17T00:00:00.000Z',
            }),
          );
        } else {
          r.response.write('{"avatarId":');
        }
        await r.response.close();
      });

      await expectLater(
        api.createAvatar(kind: 'vrm', modelId: 'whale'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            '形象创建响应无效',
          ),
        ),
      );
      await expectLater(
        api.enableAvatar(avatarId: 'av1', expectedRevision: 1),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            '形象启用响应无效',
          ),
        ),
      );
      expect(requests, 2);
    },
  );

  test(
    'invalid avatar writes are rejected locally without any request',
    () async {
      var requests = 0;
      server.listen((r) async {
        requests++;
        await r.drain<void>();
        r.response.write(_avatarsJson());
        await r.response.close();
      });
      await expectLater(
        api.createAvatar(kind: 'hologram', modelId: 'whale'),
        throwsFormatException,
      );
      await expectLater(
        api.createAvatar(kind: 'vrm', modelId: ''),
        throwsFormatException,
      );
      await expectLater(
        api.createAvatar(kind: 'vrm', modelId: 'legacy_avatar'),
        throwsFormatException,
      );
      await expectLater(
        api.enableAvatar(avatarId: 'bad/id', expectedRevision: 1),
        throwsFormatException,
      );
      await expectLater(
        api.enableAvatar(avatarId: 'av1', expectedRevision: 0),
        throwsFormatException,
      );
      expect(requests, 0);
    },
  );

  test('invalid space id is rejected locally without any request', () async {
    var requests = 0;
    server.listen((r) async {
      requests++;
      await r.drain<void>();
      r.response.write(_layoutJson());
      await r.response.close();
    });
    await expectLater(api.layout('bad/id'), throwsFormatException);
    await expectLater(api.presence('bad/id'), throwsFormatException);
    expect(requests, 0);
  });

  test('journey API exports the graph and reads the current journey', () async {
    final requests = <(String, String, Map<String, Object?>?)>[];
    final journey = {
      'journeyId': 'j1',
      'residentId': 'alice',
      'hostOwnerId': 'bob',
      'location': 'yard',
      'status': 'en_route',
      'updatedAt': '2026-12-06T00:00:00.000Z',
    };
    server.listen((r) async {
      final path = r.uri.path;
      if (r.method == 'GET') {
        requests.add((r.method, path, null));
        await r.drain<void>();
      } else {
        final body = (jsonDecode(await utf8.decoder.bind(r).join()) as Map)
            .cast<String, Object?>();
        requests.add((r.method, path, body));
      }
      if (path == Routes.worldJourneys && r.method == 'POST') {
        r.response.write(jsonEncode(journey));
      } else if (path == Routes.worldJourneyCurrent && r.method == 'GET') {
        r.response.write(jsonEncode({'journey': journey}));
      } else {
        r.response.statusCode = 404;
        r.response.write('{"error":"not_found"}');
      }
      await r.response.close();
    });
    final graph = <String, Object?>{
      'nodes': [
        {'id': 'home:alice', 'spaceId': 'alice', 'x': 0, 'y': 0, 'z': 0.5},
        {'id': 'yard:bob', 'spaceId': 'bob', 'x': 0, 'y': 0, 'z': -3},
      ],
      'edges': [
        {'from': 'home:alice', 'to': 'yard:bob', 'bidirectional': true},
      ],
    };

    final started = await api.startJourney(
      hostOwnerId: 'bob',
      location: 'yard',
      graph: graph,
    );
    final current = await api.currentJourney();

    expect(started.journeyId, 'j1');
    expect(started.status, 'en_route');
    expect(current?.hostOwnerId, 'bob');
    expect(requests[0].$1, 'POST');
    expect(requests[0].$2, Routes.worldJourneys);
    expect(requests[0].$3, {
      'hostOwnerId': 'bob',
      'location': 'yard',
      'graph': graph,
    });
    expect(
      (requests[1].$1, requests[1].$2),
      ('GET', Routes.worldJourneyCurrent),
    );
  });

  test('malformed DTOs are rejected and never leak raw payload', () async {
    final payloads = <String>[
      jsonEncode({
        'spaceId': 'villa',
        'version': 0,
        'style': 'x',
        'rooms': [],
        'updatedAt': '2026-11-17T00:00:00.000Z',
      }),
      jsonEncode({
        'spaceId': 'villa',
        'version': 1,
        'style': 'x',
        'rooms': [],
        'updatedAt': '2026-11-17T00:00:00',
      }),
      jsonEncode({
        'spaceId': 'villa',
        'version': 1,
        'style': 'x',
        'rooms': [
          {
            'roomId': 'r',
            'name': 'R',
            'furniture': [
              {'itemId': 'i'},
            ],
          },
        ],
        'updatedAt': '2026-11-17T00:00:00.000Z',
      }),
    ];
    final badPresence = [
      '{"positions":{}}',
      jsonEncode({
        'positions': [
          {
            'residentId': 'ai',
            'spaceId': 'v',
            'position': {'x': 0, 'y': 0, 'z': 0},
            'motion': 'fly',
            'updatedAt': '2026-11-17T00:00:00.000Z',
          },
        ],
      }),
    ];
    var nextLayout = 0;
    var nextPresence = 0;
    server.listen((r) async {
      final path = r.uri.path;
      await r.drain<void>();
      if (path.endsWith('/layout')) {
        r.response.write(payloads[nextLayout++]);
      } else {
        r.response.write(badPresence[nextPresence++]);
      }
      await r.response.close();
    });
    for (var i = 0; i < 3; i++) {
      try {
        await api.layout('villa');
        fail('must reject malformed layout');
      } catch (error) {
        expect(error.toString(), isNot(contains('spaceId')));
      }
    }
    for (var i = 0; i < 2; i++) {
      await expectLater(api.presence('villa'), throwsFormatException);
    }
  });

  test(
    'bounded inherited 401 replays at most once via onUnauthorized',
    () async {
      await connection.close();
      var requests = 0;
      server.listen((r) async {
        await r.drain<void>();
        requests++;
        if (requests == 1) {
          r.response.statusCode = 401;
          r.response.write('{"error":"unauthenticated"}');
        } else {
          r.response.write(_layoutJson());
        }
        await r.response.close();
      });
      var renewals = 0;
      final renewed = HostConnection(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'stale',
        onUnauthorized: () async {
          renewals++;
          return true;
        },
      );
      try {
        final layout = await WorldApi(renewed).layout('villa');
        expect(layout.spaceId, 'villa');
        expect(requests, 2);
        expect(renewals, 1);
      } finally {
        await renewed.close();
      }
    },
  );

  test('walkSelf posts a bounded intent to the exact route and parses', () async {
    final bodies = <Map<String, Object?>>[];
    server.listen((r) async {
      final raw = await utf8.decodeStream(r);
      bodies.add(jsonDecode(raw) as Map<String, Object?>);
      r.response.write(jsonEncode({
        'seq': 4,
        'residentId': 'me',
        'spaceId': 'street',
        'position': {'x': 0.5, 'y': 0, 'z': 0},
        'motion': 'walk',
        'updatedAt': '2026-11-17T00:00:00.000Z',
        'yaw': 1.57,
      }));
      await r.response.close();
    });
    final snapshot = await api.walkSelf(
      spaceId: 'street',
      dx: 1,
      dz: 0,
      speed: 2,
      seq: 4,
    );
    expect(snapshot.seq, 4);
    expect(snapshot.record.spaceId, 'street');
    expect(snapshot.record.x, 0.5);
    expect(snapshot.record.motion, 'walk');
    expect(snapshot.record.yaw, 1.57);
    expect(bodies.single, {
      'move': {'dx': 1, 'dz': 0},
      'speed': 2,
      'seq': 4,
    });
  });

  test('presenceBatch merges spaces with one request', () async {
    final paths = <String>[];
    server.listen((r) async {
      await r.drain<void>();
      paths.add(r.uri.toString());
      expect(r.uri.queryParameters['ids'], 'street,villa');
      r.response.write(jsonEncode({
        'positions': [
          {
            'residentId': 'me',
            'spaceId': 'street',
            'position': {'x': 1, 'y': 0, 'z': 2},
            'motion': 'idle',
            'updatedAt': '2026-11-17T00:00:00.000Z',
          },
        ],
      }));
      await r.response.close();
    });
    final records = await api.presenceBatch(['street', 'villa']);
    expect(records.single.residentId, 'me');
    expect(records.single.location, isNull);
    expect(records.single.cellId, isNull);
    expect(records.single.yaw, isNull);
    expect(paths.single, startsWith(Routes.worldSpacesPresence));
  });

  test('presenceBatch over 13 spaces is rejected locally', () async {
    await expectLater(
      api.presenceBatch(List.generate(14, (i) => 's$i')),
      throwsFormatException,
    );
  });

  test('presence records parse optional v2.1 fields and reject bad ones', () {
    final base = {
      'residentId': 'me',
      'spaceId': 'villa',
      'position': {'x': 1, 'y': 0, 'z': 2},
      'motion': 'walk',
      'updatedAt': '2026-11-17T00:00:00.000Z',
    };
    final enriched = WorldPresenceRecord.fromJson({
      ...base,
      'location': 'indoor',
      'cellId': 'living',
      'yaw': 0.5,
      'unknownField': 'ignored',
    });
    expect(enriched.location, 'indoor');
    expect(enriched.cellId, 'living');
    expect(enriched.yaw, 0.5);

    for (final extra in [
      {'location': 'basement'},
      {'cellId': ''},
      {'cellId': 'a\x00b'},
      {'yaw': double.nan},
      {'motion': 'run'},
    ]) {
      expect(
        () => WorldPresenceRecord.fromJson({...base, ...extra}),
        throwsFormatException,
        reason: extra.toString(),
      );
    }
  });

  test('walkSelf rejects invalid intents before touching the network', () async {
    await expectLater(
      api.walkSelf(spaceId: 'street', dx: double.nan, dz: 0),
      throwsFormatException,
    );
    await expectLater(
      api.walkSelf(spaceId: 'street', dx: 0, dz: 0, speed: -1),
      throwsFormatException,
    );
    await expectLater(
      api.walkSelf(spaceId: 'street', dx: 0, dz: 0, cellId: 'a\x00b'),
      throwsFormatException,
    );
    await expectLater(
      api.walkSelf(spaceId: 'street', dx: 0, dz: 0, location: 'basement'),
      throwsFormatException,
    );
  });

  test('enterHome and interactDoor use exact v1.6 routes and parse states', () async {
    final bodies = <Map<String, Object?>>[];
    server.listen((r) async {
      final raw = await utf8.decodeStream(r);
      bodies.add(jsonDecode(raw) as Map<String, Object?>);
      if (r.uri.path == Routes.worldSpaceEnter.replaceFirst('{spaceId}', 'villa')) {
        r.response.write(jsonEncode({
          'layout': jsonDecode(_layoutJson()),
          'positions': [],
          'doors': [
            {'doorId': 'front', 'state': 'closed', 'revision': 0},
          ],
        }));
      } else if (r.uri.path ==
          Routes.worldSpaceDoor
              .replaceFirst('{spaceId}', 'villa')
              .replaceFirst('{doorId}', 'front')) {
        r.response.write(jsonEncode({
          'doorState': {'doorId': 'front', 'state': 'open', 'revision': 2},
        }));
      } else {
        r.response.statusCode = 404;
        r.response.write('{"error":"not_found"}');
      }
      await r.response.close();
    });

    final entry = await api.enterHome(spaceId: 'villa', doorId: 'front');
    expect(entry.layout.spaceId, 'villa');
    expect(entry.doors.single.state, 'closed');
    expect(entry.doors.single.revision, 0);

    final opened = await api.interactDoor(
      spaceId: 'villa',
      doorId: 'front',
      open: true,
    );
    expect(opened.state, 'open');
    expect(opened.revision, 2);
    expect(bodies.last, {'open': true});

    await expectLater(
      api.interactDoor(spaceId: 'villa', doorId: 'a\x00b'),
      throwsFormatException,
    );
  });

  test('interactDoor also accepts a locked door-state response', () async {
    server.listen((r) async {
      await r.drain<void>();
      r.response.statusCode = 403;
      r.response.write(jsonEncode({
        'error': 'door_locked',
        'doorState': {'doorId': 'front', 'state': 'locked'},
      }));
      await r.response.close();
    });
    final locked = await api.interactDoor(spaceId: 'villa', doorId: 'front');
    expect(locked.state, 'locked');
  });

  test('roomChange forwards cellId without submitting coordinates', () async {
    final bodies = <Map<String, Object?>>[];
    server.listen((r) async {
      final raw = await utf8.decodeStream(r);
      bodies.add(jsonDecode(raw) as Map<String, Object?>);
      r.response.write(jsonEncode({
        'seq': 8,
        'residentId': 'me',
        'spaceId': 'villa',
        'position': {'x': 0, 'y': 0, 'z': 0},
        'motion': 'idle',
        'updatedAt': '2026-11-17T00:00:00.000Z',
        'location': 'indoor',
        'cellId': 'living',
      }));
      await r.response.close();
    });
    final changed = await api.roomChange(
      spaceId: 'villa',
      roomId: 'living',
      seq: 8,
    );
    expect(changed.seq, 8);
    expect(changed.record.cellId, 'living');
    expect(changed.record.location, 'indoor');
    expect(bodies.single, {
      'move': {'dx': 0, 'dz': 0},
      'cellId': 'living',
      'location': 'indoor',
      'seq': 8,
    });
  });
}
