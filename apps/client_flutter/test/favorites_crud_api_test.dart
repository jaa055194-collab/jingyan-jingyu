import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/favorites_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Favorites CRUD transport contract: create (text/link/file), delete and
/// tags/note edit against the existing host routes. Kept in its own file so no
/// widget binding mocks HttpClient.
void main() {
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  late HostConnection connection;
  late FavoritesApi api;
  Object? payload;
  int status = 200;
  final requests = <(String, String)>[];
  final bodies = <Object?>[];

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-owner-token',
      onUnauthorized: () async => fail('Favorites must not replay auth'),
    );
    api = FavoritesApi(connection);
    payload = null;
    status = 200;
    requests.clear();
    bodies.clear();
    subscription = server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((request.method, request.uri.path));
      if (raw.isNotEmpty) bodies.add(jsonDecode(raw));
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(payload));
      await request.response.close();
    });
  });

  tearDown(() async {
    await subscription.cancel();
    await connection.close();
    await server.close(force: true);
  });

  test('create sends only allowed fields and confirms a canonical receipt', () async {
    payload = const {'id': 'favorite-1', 'kind': 'text', 'title': 'Notes'};
    final outcome = await api.create(
      kind: FavoriteCreateKind.text,
      title: 'Notes',
      content: 'A private summary.',
      tags: const ['review', 'work'],
      note: 'private note',
    );
    expect(outcome, FavoriteSaveOutcome.saved);
    expect(requests.single, ('POST', Routes.favorites));
    expect(bodies.single, {
      'kind': 'text',
      'title': 'Notes',
      'content': 'A private summary.',
      'tags': ['review', 'work'],
      'note': 'private note',
    });
  });

  test('create omits absent optional fields', () async {
    payload = const {'id': 'favorite-1', 'kind': 'link', 'title': null};
    final outcome = await api.create(
      kind: FavoriteCreateKind.link,
      content: 'https://fixture.invalid/private',
    );
    expect(outcome, FavoriteSaveOutcome.saved);
    expect(bodies.single, {
      'kind': 'link',
      'content': 'https://fixture.invalid/private',
    });
  });

  test('create rejects invalid input before transport', () async {
    for (final attempt in <Future<FavoriteSaveOutcome> Function()>[
      () => api.create(kind: FavoriteCreateKind.text, content: '   '),
      () => api.create(
        kind: FavoriteCreateKind.text,
        content: 'x',
        title: 't' * 501,
      ),
      () => api.create(
        kind: FavoriteCreateKind.text,
        content: 'x',
        note: 'n' * 2001,
      ),
      () => api.create(
        kind: FavoriteCreateKind.text,
        content: 'x',
        tags: List.filled(21, 't'),
      ),
      () => api.create(
        kind: FavoriteCreateKind.text,
        content: 'x',
        tags: const ['ok', '  '],
      ),
      () => api.create(
        kind: FavoriteCreateKind.text,
        content: 'x',
        tags: ['t' * 51],
      ),
    ]) {
      expect(await attempt(), FavoriteSaveOutcome.rejected);
    }
    expect(requests, isEmpty);
  });

  test('create maps refusals to rejected and ambiguity to unknown', () async {
    for (final code in [400, 401, 403, 404]) {
      status = code;
      payload = const {'error': 'invalid_argument'};
      expect(
        await api.create(kind: FavoriteCreateKind.text, content: 'x'),
        FavoriteSaveOutcome.rejected,
      );
    }
    status = 503;
    payload = const {'error': 'unavailable'};
    expect(
      await api.create(kind: FavoriteCreateKind.text, content: 'x'),
      FavoriteSaveOutcome.unknown,
    );
    status = 200;
    for (final body in <Object?>[
      {'id': 'favorite-1', 'kind': 'file', 'title': null},
      {'id': 1, 'kind': 'text', 'title': null},
      {'id': '../bad', 'kind': 'text', 'title': null},
      {
        'id': 'favorite-1',
        'kind': 'text',
        'title': null,
        'extra': 'private',
      },
    ]) {
      payload = body;
      expect(
        await api.create(kind: FavoriteCreateKind.text, content: 'x'),
        FavoriteSaveOutcome.unknown,
      );
    }
  });

  test('remove confirms only the canonical removed receipt', () async {
    payload = const {'removed': true};
    expect(
      await api.remove(favoriteId: 'favorite-1'),
      FavoriteSaveOutcome.saved,
    );
    expect(
      requests.single,
      ('DELETE', Routes.favorite.replaceFirst('{favoriteId}', 'favorite-1')),
    );
    status = 404;
    payload = const {'error': 'not_found'};
    expect(
      await api.remove(favoriteId: 'favorite-1'),
      FavoriteSaveOutcome.rejected,
    );
    status = 200;
    payload = const {'removed': false};
    expect(
      await api.remove(favoriteId: 'favorite-1'),
      FavoriteSaveOutcome.unknown,
    );
    expect(
      await api.remove(favoriteId: 'bad/id'),
      FavoriteSaveOutcome.rejected,
    );
  });

  test('updateMeta replaces tags and note and confirms the receipt', () async {
    payload = const {
      'id': 'favorite-1',
      'tags': ['review'],
      'note': 'private note',
    };
    final outcome = await api.updateMeta(
      favoriteId: 'favorite-1',
      tags: const ['review'],
      note: 'private note',
    );
    expect(outcome, FavoriteSaveOutcome.saved);
    expect(
      requests.single,
      ('PATCH', Routes.favorite.replaceFirst('{favoriteId}', 'favorite-1')),
    );
    expect(bodies.single, {'tags': ['review'], 'note': 'private note'});

    payload = const {'id': 'favorite-1', 'tags': null, 'note': null};
    expect(
      await api.updateMeta(favoriteId: 'favorite-1'),
      FavoriteSaveOutcome.saved,
    );
    expect(bodies.last, {'tags': null, 'note': null});

    status = 200;
    payload = const {'id': 'favorite-2', 'tags': null, 'note': null};
    expect(
      await api.updateMeta(favoriteId: 'favorite-1'),
      FavoriteSaveOutcome.unknown,
    );
    expect(
      await api.updateMeta(favoriteId: 'favorite-1', note: 'n' * 2001),
      FavoriteSaveOutcome.rejected,
    );
  });
}
