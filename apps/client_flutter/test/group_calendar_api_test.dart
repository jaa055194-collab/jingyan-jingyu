import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/group_calendar_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

Map<String, Object?> event({
  String id = 'event-1',
  String conversationId = 'group-1',
  String creatorId = 'alice',
  String title = '周会',
  String? note = '讨论阶段六',
  String startsAt = '2026-11-30T06:00:00.000Z',
  String? endsAt = '2026-11-30T07:00:00.000Z',
  int utcOffsetMinutes = 480,
  String? sourceCommitmentId,
}) => {
  'id': id,
  'conversationId': conversationId,
  'creatorId': creatorId,
  'title': title,
  'note': note,
  'startsAt': startsAt,
  'endsAt': endsAt,
  'utcOffsetMinutes': utcOffsetMinutes,
  'sourceCommitmentId': sourceCommitmentId,
  'createdAt': '2026-11-29T00:00:00.000Z',
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late GroupCalendarApi api;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = GroupCalendarApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test('list sends the UTC window and limit, then parses events', () async {
    final requests = <Map<String, String?>>[];
    server.listen((request) async {
      requests.add({
        'method': request.method,
        'path': request.uri.path,
        'from': request.uri.queryParameters['from'],
        'to': request.uri.queryParameters['to'],
        'limit': request.uri.queryParameters['limit'],
      });
      request.response.write(
        jsonEncode({
          'items': [event(), event(id: 'event-2', note: null)],
        }),
      );
      await request.response.close();
    });
    final items = await api.list(
      'group-1',
      from: DateTime.utc(2026, 9, 1),
      to: DateTime.utc(2027, 2, 28),
      limit: 50,
    );
    expect(requests.single, {
      'method': 'GET',
      'path': '/api/v1/conversations/group-1/calendar',
      'from': '2026-09-01T00:00:00.000Z',
      'to': '2027-02-28T00:00:00.000Z',
      'limit': '50',
    });
    expect(items, hasLength(2));
    expect(items.first.title, '周会');
    expect(items.first.utcOffsetMinutes, 480);
    expect(items.first.note, '讨论阶段六');
    expect(items.last.note, isNull);
  });

  test('list omits from/to when not provided', () async {
    Map<String, String>? query;
    server.listen((request) async {
      query = request.uri.queryParameters;
      request.response.write(jsonEncode({'items': <Object?>[]}));
      await request.response.close();
    });
    final items = await api.list('group-1');
    expect(items, isEmpty);
    expect(query, {'limit': '50'});
  });

  test('list rejects an out-of-range window before any request', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.response.close();
    });
    await expectLater(
      api.list(
        'group-1',
        from: DateTime.utc(2020),
        to: DateTime.utc(2022),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.list(
        'group-1',
        from: DateTime.utc(2026, 12),
        to: DateTime.utc(2026, 11),
      ),
      throwsFormatException,
    );
    await expectLater(api.list('group-1', limit: 0), throwsFormatException);
    await expectLater(api.list('group-1', limit: 51), throwsFormatException);
    expect(calls, 0);
  });

  test('list rejects malformed events and foreign conversations', () async {
    final responses = <Object?>[
      {
        'items': [
          {...event(), 'extra': true},
        ],
      },
      {
        'items': [event(title: '')],
      },
      {
        'items': [event(title: ' padded ')],
      },
      {
        'items': [event(note: 'x' * 2001)],
      },
      {
        'items': [event(utcOffsetMinutes: 900)],
      },
      {
        'items': [event(startsAt: '2026-11-30T06:00:00')],
      },
      {
        'items': [
          event(
            startsAt: '2026-11-30T07:00:00.000Z',
            endsAt: '2026-11-30T06:00:00.000Z',
          ),
        ],
      },
      {
        'items': [event(conversationId: 'other-group')],
      },
      {
        'items': [event(sourceCommitmentId: 'bad/id')],
      },
      {'items': 'nope'},
      {'items': <Object?>[], 'extra': 1},
    ];
    var next = 0;
    server.listen((request) async {
      await request.drain<void>();
      request.response.write(jsonEncode(responses[next++]));
      await request.response.close();
    });
    for (var i = 0; i < responses.length; i++) {
      await expectLater(api.list('group-1'), throwsFormatException);
    }
    expect(next, responses.length);
  });

  test('create posts the canonical body and returns the host event', () async {
    final bodies = <Map<String, Object?>>[];
    server.listen((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      request.response.statusCode = 201;
      request.response.write(
        jsonEncode(event(sourceCommitmentId: 'commitment-1')),
      );
      await request.response.close();
    });
    final created = await api.create(
      conversationId: 'group-1',
      title: '  周会  ',
      note: '  讨论阶段六  ',
      startsAt: DateTime.utc(2026, 11, 30, 6),
      endsAt: DateTime.utc(2026, 11, 30, 7),
      utcOffsetMinutes: 480,
      sourceCommitmentId: 'commitment-1',
    );
    expect(created.id, 'event-1');
    expect(bodies.single, {
      'title': '周会',
      'startsAt': '2026-11-30T06:00:00.000Z',
      'utcOffsetMinutes': 480,
      'note': '讨论阶段六',
      'endsAt': '2026-11-30T07:00:00.000Z',
      'sourceCommitmentId': 'commitment-1',
    });
  });

  test('create omits optional fields and accepts a local start time', () async {
    final bodies = <Map<String, Object?>>[];
    server.listen((request) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, Object?>,
      );
      request.response.statusCode = 201;
      request.response.write(jsonEncode(event(note: null, endsAt: null)));
      await request.response.close();
    });
    final localStart = DateTime(2026, 11, 30, 14, 30);
    await api.create(
      conversationId: 'group-1',
      title: '周会',
      startsAt: localStart,
      utcOffsetMinutes: 480,
    );
    expect(bodies.single, {
      'title': '周会',
      'startsAt': localStart.toUtc().toIso8601String(),
      'utcOffsetMinutes': 480,
    });
  });

  test('create validates fields before any request', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.response.close();
    });
    Future<void> rejects(Future<Object?> Function() action) async {
      await expectLater(action(), throwsFormatException);
    }

    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: '   ',
        startsAt: DateTime.utc(2026, 11, 30),
        utcOffsetMinutes: 0,
      ),
    );
    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: 'x' * 201,
        startsAt: DateTime.utc(2026, 11, 30),
        utcOffsetMinutes: 0,
      ),
    );
    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: '周会',
        note: 'x' * 2001,
        startsAt: DateTime.utc(2026, 11, 30),
        utcOffsetMinutes: 0,
      ),
    );
    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: '周会',
        startsAt: DateTime.utc(2026, 11, 30),
        utcOffsetMinutes: 900,
      ),
    );
    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: '周会',
        startsAt: DateTime.utc(2026, 11, 30),
        endsAt: DateTime.utc(2026, 11, 29),
        utcOffsetMinutes: 0,
      ),
    );
    await rejects(
      () => api.create(
        conversationId: 'group-1',
        title: '周会',
        startsAt: DateTime.utc(2026, 11, 1),
        endsAt: DateTime.utc(2026, 12, 5),
        utcOffsetMinutes: 0,
      ),
    );
    expect(calls, 0);
  });

  test('create surfaces host refusal without retrying', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.statusCode = 400;
      request.response.write('{"error":"invalid_argument"}');
      await request.response.close();
    });
    await expectLater(
      api.create(
        conversationId: 'group-1',
        title: '周会',
        startsAt: DateTime.utc(2026, 11, 30),
        utcOffsetMinutes: 480,
        sourceCommitmentId: 'commitment-1',
      ),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'failure',
          FailureCode.invalidArgument,
        ),
      ),
    );
    expect(calls, 1);
  });

  test('delete issues one DELETE and surfaces host refusal', () async {
    final requests = <(String, String)>[];
    server.listen((request) async {
      requests.add((request.method, request.uri.path));
      request.response.statusCode = 404;
      request.response.write('{"error":"not_found"}');
      await request.response.close();
    });
    await expectLater(
      api.delete(conversationId: 'group-1', eventId: 'event-1'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'failure',
          FailureCode.notFound,
        ),
      ),
    );
    expect(requests, [
      ('DELETE', '/api/v1/conversations/group-1/calendar/event-1'),
    ]);
  });
}
