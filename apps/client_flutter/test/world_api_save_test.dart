import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

WorldRoomLayout _room({String roomId = 'living', String name = '客厅'}) =>
    WorldRoomLayout(
      roomId: roomId,
      name: name,
      furniture: const [
        WorldFurniturePlacement(
          itemId: 'item-0',
          assetId: 'preset:sofa',
          x: 1,
          y: 0,
          z: 2,
          rotation: 0.5,
        ),
      ],
    );

String _layoutJson({int version = 2}) => jsonEncode({
  'spaceId': 'alice',
  'version': version,
  'style': 'forest',
  'mainColor': '#11aa33',
  'rooms': [
    {
      'roomId': 'living',
      'name': '客厅',
      'furniture': [
        {
          'itemId': 'item-0',
          'assetId': 'preset:sofa',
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

  test('saveLayout PUTs the CAS body and parses the receipt', () async {
    final requests = <(String, String, String?, Map<String, Object?>?)>[];
    server.listen((r) async {
      final raw = await utf8.decoder.bind(r).join();
      requests.add((
        r.method,
        r.uri.path,
        r.headers[HttpHeaders.authorizationHeader]?.single,
        raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>,
      ));
      r.response.write(_layoutJson());
      await r.response.close();
    });

    final saved = await api.saveLayout(
      spaceId: 'alice',
      expectedVersion: 1,
      style: 'forest',
      mainColor: '#11aa33',
      rooms: [_room()],
    );

    expect(saved.spaceId, 'alice');
    expect(saved.version, 2);
    expect(saved.style, 'forest');
    expect(saved.mainColor, '#11aa33');
    expect(saved.rooms.single.roomId, 'living');

    expect(requests, hasLength(1));
    final (method, path, bearer, body) = requests.single;
    expect(method, 'PUT');
    expect(path, Routes.worldSpaceLayout.replaceFirst('{spaceId}', 'alice'));
    expect(bearer, 'Bearer fixture');
    expect(body, {
      'expectedVersion': 1,
      'style': 'forest',
      'mainColor': '#11aa33',
      'rooms': [
        {
          'roomId': 'living',
          'name': '客厅',
          'furniture': [
            {
              'itemId': 'item-0',
              'assetId': 'preset:sofa',
              'x': 1,
              'y': 0,
              'z': 2,
              'rotation': 0.5,
            },
          ],
        },
      ],
    });
  });

  test('saveLayout passes a 409 conflict through unchanged', () async {
    server.listen((r) async {
      await r.drain<void>();
      r.response.statusCode = 409;
      r.response.write('{"error":"conflict"}');
      await r.response.close();
    });

    try {
      await api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room()],
      );
      fail('must throw');
    } on HostRequestException catch (error) {
      expect(error.failure.code, FailureCode.conflict);
    }
  });

  test('saveLayout passes a 404 notFound through unchanged', () async {
    server.listen((r) async {
      await r.drain<void>();
      r.response.statusCode = 404;
      r.response.write('{"error":"not_found"}');
      await r.response.close();
    });

    try {
      await api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room()],
      );
      fail('must throw');
    } on HostRequestException catch (error) {
      expect(error.failure.code, FailureCode.notFound);
    }
  });

  test('saveLayout rejects a malformed receipt as FormatException', () async {
    server.listen((r) async {
      await r.drain<void>();
      r.response.write(
        jsonEncode({
          'spaceId': 'alice',
          'version': 0,
          'style': 'forest',
          'rooms': [],
          'updatedAt': '2026-11-17T00:00:00.000Z',
        }),
      );
      await r.response.close();
    });

    await expectLater(
      api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'forest',
        rooms: [_room()],
      ),
      throwsFormatException,
    );
  });

  test('saveLayout never retries authentication on a 401', () async {
    await connection.close();
    var requests = 0;
    server.listen((r) async {
      await r.drain<void>();
      requests += 1;
      r.response.statusCode = 401;
      r.response.write('{"error":"unauthenticated"}');
      await r.response.close();
    });
    var renewals = 0;
    final renewed = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'stale',
      onUnauthorized: () async {
        renewals += 1;
        return true;
      },
    );
    try {
      await expectLater(
        WorldApi(renewed).saveLayout(
          spaceId: 'alice',
          expectedVersion: 0,
          style: 'modern',
          rooms: [_room()],
        ),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unauthenticated,
          ),
        ),
      );
      expect(requests, 1);
      expect(renewals, 0);
    } finally {
      await renewed.close();
    }
  });

  test('saveLayout validates locally and sends no request', () async {
    var requests = 0;
    server.listen((r) async {
      requests += 1;
      await r.drain<void>();
      r.response.write(_layoutJson());
      await r.response.close();
    });

    Future<void> rejects(
      Future<WorldSpaceLayout> Function() call,
    ) async {
      await expectLater(call(), throwsFormatException);
    }

    final long = 'x' * 65;
    final longName = '名' * 129;
    final longAsset = 'a' * 129;
    final nan = double.nan;
    final infinite = double.infinity;

    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: -1,
        style: 'modern',
        rooms: [_room()],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: const [],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room(roomId: long)],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room(name: longName)],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room(roomId: 'dup'), _room(roomId: 'dup')],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [
          WorldRoomLayout(
            roomId: 'r',
            name: 'R',
            furniture: [
              WorldFurniturePlacement(
                itemId: 'i',
                assetId: longAsset,
                x: 0,
                y: 0,
                z: 0,
                rotation: 0,
              ),
            ],
          ),
        ],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [
          WorldRoomLayout(
            roomId: 'r',
            name: 'R',
            furniture: [
              WorldFurniturePlacement(
                itemId: 'i',
                assetId: 'a',
                x: nan,
                y: 0,
                z: 0,
                rotation: 0,
              ),
            ],
          ),
        ],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        rooms: [
          WorldRoomLayout(
            roomId: 'r',
            name: 'R',
            furniture: [
              WorldFurniturePlacement(
                itemId: 'i',
                assetId: 'a',
                x: 0,
                y: infinite,
                z: 0,
                rotation: 0,
              ),
            ],
          ),
        ],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'not_a_style',
        rooms: [_room()],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'alice',
        expectedVersion: 0,
        style: 'modern',
        mainColor: '',
        rooms: [_room()],
      ),
    );
    await rejects(
      () => api.saveLayout(
        spaceId: 'bad/id',
        expectedVersion: 0,
        style: 'modern',
        rooms: [_room()],
      ),
    );

    expect(requests, 0);
  });
}
