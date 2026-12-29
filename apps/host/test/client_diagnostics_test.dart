import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/client_diagnostics/client_diagnostics_module.dart';
import 'package:jingyu_host/src/client_diagnostics/client_diagnostics_store.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String path;
  late FakeClock clock;
  late ClientDiagnosticsModule module;
  late Pipeline pipeline;
  late Map<String, Object> event;

  Future<void> boot({Duration interval = const Duration(minutes: 5)}) async {
    module = ClientDiagnosticsModule(
      clock: clock,
      store: ClientDiagnosticsStore(path),
      cleanupInterval: interval,
    );
    final router = Router();
    module.mount(router);
    await module.start();
    pipeline = Pipeline(
      router: router,
      authenticate: (request) async =>
          switch (request.headers['authorization']) {
            'Bearer fixture-a' => const Principal(
              accountId: 'owner-a',
              deviceId: 'a',
            ),
            'Bearer fixture-b' => const Principal(
              accountId: 'owner-b',
              deviceId: 'b',
            ),
            _ => null,
          },
    );
  }

  List<Map<String, Object?>> rows() {
    final db = sql.sqlite3.open(path, mode: sql.OpenMode.readOnly);
    try {
      return [
        for (final row in db.select(
          'SELECT * FROM client_diagnostics ORDER BY rowid',
        ))
          Map<String, Object?>.from(row),
      ];
    } finally {
      db.close();
    }
  }

  Future<HostResponse> post(
    Object? body, {
    String token = 'fixture-a',
    Map<String, String> query = const {},
    String method = 'POST',
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: Routes.clientDiagnostics,
      query: query,
      headers: {'authorization': 'Bearer $token'},
      body: body,
      // Ignore caller-supplied principals even in direct pipeline tests.
      principal: const Principal(accountId: 'forged', deviceId: 'forged'),
    ),
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('jingyu-diag-');
    path = '${tmp.path}/client-diagnostics.sqlite';
    clock = FakeClock(DateTime.utc(2026, 12, 29, 12));
    event = ClientDiagnosticEvent(
      atMs: clock.now().millisecondsSinceEpoch,
      module: 'flutter',
      code: 'framework_error',
      version: '1.3.1+14',
      location: 'chat',
      elapsedMs: 120,
    ).toJson();
    await boot();
  });

  tearDown(() async {
    await module.stop();
    await tmp.delete(recursive: true);
  });

  test(
    'authenticated write only, per-account idempotency, restart and expiry',
    () async {
      final batch = {
        'events': [event],
      };
      expect((await post(batch, token: 'invalid')).status, 401);
      expect((await post(batch, method: 'GET')).status, 404);
      expect(rows(), isEmpty);
      final reply = await post(batch);
      expect(reply.status, 200);
      expect(reply.json, {'accepted': 1});
      expect((await post(batch, token: 'fixture-b')).status, 200);
      final original = rows();
      expect(original, hasLength(2));
      expect(original.map((row) => row['owner_id']).toSet(), hasLength(2));
      expect(jsonEncode(original), isNot(contains('owner-a')));
      expect(jsonDecode(original.first['event']! as String), event);

      await module.stop();
      clock.advance(const Duration(days: 13));
      await boot();
      expect((await post(batch)).json, {'accepted': 1});
      expect(rows(), original, reason: 'A retry cannot extend the TTL');
      await module.stop();
      clock.advance(const Duration(days: 1));
      await boot();
      expect(
        rows(),
        isEmpty,
        reason: 'startup sweep does not require new traffic',
      );
    },
  );

  test(
    'invalid batches never partially persist or echo private fields',
    () async {
      final now = clock.now().millisecondsSinceEpoch;
      for (final body in <Object?>[
        null,
        [],
        {'events': []},
        {'events': List.filled(51, event)},
        {
          'events': [event],
          'accountId': 'owner-b',
        },
        {
          'events': [
            event,
            {...event, 'text': 'private'},
          ],
        },
        {
          'events': [
            event,
            {...event, 'code': 'private'},
          ],
        },
        {
          'events': [
            {...event, 'atMs': now - 14 * Duration.millisecondsPerDay - 1},
          ],
        },
        {
          'events': [
            {...event, 'atMs': now + Duration.millisecondsPerDay + 1},
          ],
        },
      ]) {
        final result = await post(body);
        expect(result.status, 400);
        expect(result.json, {'error': 'invalid_argument'});
      }
      expect(
        (await post(
          {
            'events': [event],
          },
          query: {'tag': 'private'},
        )).status,
        400,
      );
      expect(rows(), isEmpty);
    },
  );

  test('account limits are independent and reset each minute', () async {
    final batch = {'events': List.filled(50, event)};
    for (var i = 0; i < 20; i++) {
      expect((await post(batch)).json, {'accepted': 50});
    }
    expect((await post(batch)).status, 429);
    expect((await post(batch, token: 'fixture-b')).status, 200);
    clock.advance(const Duration(minutes: 1));
    expect((await post(batch)).status, 200);
    expect(rows(), hasLength(2));
  });

  test('idle host cleans expired rows without an upload or restart', () async {
    await module.stop();
    await boot(interval: const Duration(milliseconds: 20));
    expect(
      (await post({
        'events': [event],
      })).status,
      200,
    );
    clock.advance(const Duration(days: 14));
    for (var i = 0; i < 100 && rows().isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(rows(), isEmpty);
  });

  test(
    'unavailable diagnostics do not break host startup or acknowledge loss',
    () async {
      await module.stop();
      path = tmp.path; // Directory cannot be opened as SQLite.
      await boot();
      final result = await post({
        'events': [event],
      });
      expect(result.status, 503);
      expect(result.json, {'error': 'unavailable'});
      await module.stop();
    },
  );

  test('real HTTP adapter bounds raw bytes before JSON parsing', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serving = serve(server, pipeline);
    final client = HttpClient();
    try {
      final uri = Uri.http(
        '127.0.0.1:${server.port}',
        Routes.clientDiagnostics,
      );
      final request = await client.postUrl(uri);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer fixture-a');
      request.write(' ' * (ClientDiagnosticEvent.maxBodyBytes + 1));
      request.write(
        jsonEncode({
          'events': [event],
        }),
      );
      final response = await request.close();
      expect(response.statusCode, 413);
      await response.drain<void>();
      expect(rows(), isEmpty);
    } finally {
      client.close(force: true);
      await server.close(force: true);
      await serving;
    }
  });
}
