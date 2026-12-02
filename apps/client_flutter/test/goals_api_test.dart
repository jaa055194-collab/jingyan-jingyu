import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/goals_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Builds one strict host projection. The window must end at [checkDay].
Map<String, Object?> goalJson({
  String id = 'goal-1',
  String subjectAccountId = 'owner',
  String subjectDisplayName = 'Owner',
  String title = '每日晨跑',
  String? note = '沿江五公里',
  int utcOffsetMinutes = 480,
  String checkDay = '2026-11-29',
  bool checkedToday = false,
  int currentStreak = 0,
  int bestStreak = 0,
  Set<String> checkedDays = const {},
}) {
  const days = [
    '2026-11-23',
    '2026-11-24',
    '2026-11-25',
    '2026-11-26',
    '2026-11-27',
    '2026-11-28',
    '2026-11-29',
  ];
  return {
    'id': id,
    'subjectAccountId': subjectAccountId,
    'subjectDisplayName': subjectDisplayName,
    'cadence': 'daily',
    'utcOffsetMinutes': utcOffsetMinutes,
    'title': title,
    'note': note,
    'createdAt': '2026-11-29T02:00:00.000Z',
    'archivedAt': null,
    'checkDay': checkDay,
    'checkedToday': checkedToday,
    'currentStreak': currentStreak,
    'bestStreak': bestStreak,
    'recentDays': [
      for (final day in days)
        {'day': day, 'checked': checkedDays.contains(day)},
    ],
  };
}

void main() {
  late HttpServer server;
  late HostConnection connection;
  late GoalsApi api;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = GoalsApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test(
    'list uses exact GET path and bearer, then parses projections',
    () async {
      final requests = <(String, String, String?)>[];
      server.listen((request) async {
        await request.drain<void>();
        requests.add((
          request.method,
          request.uri.path,
          request.headers.value(HttpHeaders.authorizationHeader),
        ));
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode([
            goalJson(
              currentStreak: 7,
              bestStreak: 9,
              checkedToday: true,
              checkedDays: const {
                '2026-11-23',
                '2026-11-24',
                '2026-11-25',
                '2026-11-26',
                '2026-11-27',
                '2026-11-28',
                '2026-11-29',
              },
            ),
            goalJson(
              id: 'goal-2',
              subjectAccountId: 'ai-1',
              subjectDisplayName: '小鲸',
              title: '每日喝水',
              note: null,
              currentStreak: 2,
            ),
          ]),
        );
        await request.response.close();
      });
      final goals = await api.list();
      expect(requests.single.$1, 'GET');
      expect(requests.single.$2, Routes.goals);
      expect(requests.single.$3, 'Bearer fixture');
      expect(goals, hasLength(2));
      expect(goals.first.title, '每日晨跑');
      expect(goals.first.currentStreak, 7);
      expect(goals.first.bestStreak, 9);
      expect(goals.first.earnedBadges, [3, 7]);
      expect(goals.first.recentDays, hasLength(7));
      expect(goals.first.recentDays.last.checked, isTrue);
      expect(goals.last.subjectDisplayName, '小鲸');
      expect(goals.last.note, isNull);
      expect(goals.last.earnedBadges, isEmpty);
    },
  );

  test(
    'list accepts an empty array and rejects malformed payloads safely',
    () async {
      final payloads = <String>[
        '{}',
        '[{"id":"goal-1"}]',
        jsonEncode([
          {...goalJson(), 'extra': 1},
        ]),
        jsonEncode([
          {...goalJson(), 'utcOffsetMinutes': 900},
        ]),
        jsonEncode([
          {...goalJson(), 'checkDay': '29/11/2026'},
        ]),
        jsonEncode([
          {
            ...goalJson(),
            'recentDays': [
              {'day': '2026-11-23', 'checked': false},
            ],
          },
        ]),
        jsonEncode([
          {
            ...goalJson(),
            'recentDays': [
              for (var i = 0; i < 7; i++)
                {'day': '2026-11-23', 'checked': false},
            ],
          },
        ]),
        jsonEncode([
          {...goalJson(), 'title': ''},
        ]),
        jsonEncode([
          {...goalJson(), 'note': 'n' * 501},
        ]),
        jsonEncode([
          {...goalJson(), 'subjectAccountId': 'bad/id'},
        ]),
        jsonEncode([
          {...goalJson(), 'currentStreak': -1},
        ]),
        jsonEncode([
          {...goalJson(), 'cadence': 'weekly'},
        ]),
        'raw-private-payload',
      ];
      var index = 0;
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(payloads[index++]);
        await request.response.close();
      });
      for (var i = 0; i < payloads.length; i++) {
        try {
          await api.list();
          fail('must reject malformed goals list');
        } catch (error) {
          expect(error.toString(), isNot(contains('raw-private-payload')));
        }
      }
    },
  );

  test('list accepts an empty array', () async {
    server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write('[]');
      await request.response.close();
    });
    expect(await api.list(), isEmpty);
  });

  test('list maps HTTP denials to safe failures', () async {
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 403;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"error":"forbidden"}');
      await request.response.close();
    });
    await expectLater(
      api.list(),
      throwsA(
        isA<HostRequestException>().having(
          (e) => e.failure.code,
          'code',
          FailureCode.forbidden,
        ),
      ),
    );
  });

  test('create sends the exact explicit body, including a null note', () async {
    final calls = <(String, String, String?, String)>[];
    server.listen((request) async {
      calls.add((
        request.method,
        request.uri.path,
        request.headers.value(HttpHeaders.authorizationHeader),
        await utf8.decoder.bind(request).join(),
      ));
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({'goal': goalJson(title: '每日阅读', note: null)}),
      );
      await request.response.close();
    });
    final created = await api.create(
      subjectAccountId: 'ai-1',
      title: '  每日阅读  ',
      note: null,
      utcOffsetMinutes: 480,
    );
    expect(created.title, '每日阅读');
    expect(calls, hasLength(1));
    expect(calls.single.$1, 'POST');
    expect(calls.single.$2, Routes.goals);
    expect(calls.single.$3, 'Bearer fixture');
    expect(jsonDecode(calls.single.$4), {
      'subjectAccountId': 'ai-1',
      'title': '每日阅读',
      'note': null,
      'utcOffsetMinutes': 480,
    });
  });

  test('create validates locally and never issues a request', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      await request.response.close();
    });
    await expectLater(
      api.create(subjectAccountId: 'owner', title: '  ', utcOffsetMinutes: 480),
      throwsFormatException,
    );
    await expectLater(
      api.create(
        subjectAccountId: 'owner',
        title: 'x' * 101,
        utcOffsetMinutes: 480,
      ),
      throwsFormatException,
    );
    await expectLater(
      api.create(
        subjectAccountId: 'owner',
        title: 'ok',
        note: 'n' * 501,
        utcOffsetMinutes: 480,
      ),
      throwsFormatException,
    );
    await expectLater(
      api.create(subjectAccountId: 'owner', title: 'ok', utcOffsetMinutes: 900),
      throwsFormatException,
    );
    await expectLater(
      api.create(
        subjectAccountId: 'bad/id',
        title: 'ok',
        utcOffsetMinutes: 480,
      ),
      throwsFormatException,
    );
    expect(calls, 0);
  });

  test(
    'checkIn sends a bodyless POST to the checks route and parses duplicate',
    () async {
      final calls = <(String, String, String)>[];
      server.listen((request) async {
        calls.add((
          request.method,
          request.uri.path,
          await utf8.decoder.bind(request).join(),
        ));
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'goal': goalJson(
              checkedToday: true,
              currentStreak: 1,
              bestStreak: 1,
              checkedDays: const {'2026-11-29'},
            ),
            'duplicate': true,
          }),
        );
        await request.response.close();
      });
      final result = await api.checkIn('goal-1');
      expect(result.duplicate, isTrue);
      expect(result.goal.checkedToday, isTrue);
      expect(calls.single.$1, 'POST');
      expect(calls.single.$2, '/api/v1/goals/goal-1/checks');
      expect(calls.single.$3, '');
    },
  );

  test(
    'undoCheck sends DELETE to the checks route and parses removed',
    () async {
      final calls = <(String, String)>[];
      server.listen((request) async {
        calls.add((request.method, request.uri.path));
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({'goal': goalJson(), 'removed': false}),
        );
        await request.response.close();
      });
      final result = await api.undoCheck('goal-1');
      expect(result.removed, isFalse);
      expect(calls.single, ('DELETE', '/api/v1/goals/goal-1/checks'));
    },
  );

  test('setArchived sends a minimal PATCH and parses the receipt', () async {
    final bodies = <String>[];
    server.listen((request) async {
      expect(request.method, 'PATCH');
      expect(request.uri.path, '/api/v1/goals/goal-1');
      bodies.add(await utf8.decoder.bind(request).join());
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'goal': goalJson()}));
      await request.response.close();
    });
    await api.setArchived('goal-1', archived: true);
    await api.setArchived('goal-1', archived: false);
    expect(bodies.map(jsonDecode).toList(), [
      {'archived': true},
      {'archived': false},
    ]);
  });

  test('invalid goal ids never reach the host', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      await request.response.close();
    });
    for (final id in ['', 'bad/id', 'a b']) {
      await expectLater(api.checkIn(id), throwsFormatException);
      await expectLater(api.undoCheck(id), throwsFormatException);
      await expectLater(
        api.setArchived(id, archived: true),
        throwsFormatException,
      );
    }
    expect(calls, 0);
  });

  test('writes never renew or replay authentication after 401', () async {
    var renewals = 0;
    final calls = <String>[];
    final guarded = HostConnection(
      connection.base,
      'stale',
      onUnauthorized: () async {
        renewals++;
        return true;
      },
    );
    addTearDown(guarded.close);
    server.listen((request) async {
      await request.drain<void>();
      calls.add(request.uri.path);
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"error":"unauthenticated"}');
      await request.response.close();
    });
    await expectLater(
      GoalsApi(guarded).checkIn('goal-1'),
      throwsA(
        isA<HostRequestException>().having(
          (e) => e.failure.code,
          'code',
          FailureCode.unauthenticated,
        ),
      ),
    );
    expect(renewals, 0);
    expect(calls, ['/api/v1/goals/goal-1/checks']);
  });

  test('409 archived conflict maps to a safe conflict failure', () async {
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 409;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"error":"conflict"}');
      await request.response.close();
    });
    await expectLater(
      api.checkIn('goal-1'),
      throwsA(
        isA<HostRequestException>().having(
          (e) => e.failure.code,
          'code',
          FailureCode.conflict,
        ),
      ),
    );
  });

  test(
    'malformed success receipts are rejected without leaking payload',
    () async {
      final payloads = <String>[
        '{"goal": null, "duplicate": false}',
        '{"goal": {}}',
        '{"goal": ${jsonEncode(goalJson())}}',
        '{"goal": ${jsonEncode(goalJson())}, "duplicate": "yes"}',
        '{"goal": ${jsonEncode(goalJson())}, "duplicate": false, "extra": 1}',
        'raw-private-payload',
      ];
      var index = 0;
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(payloads[index++]);
        await request.response.close();
      });
      for (var i = 0; i < payloads.length; i++) {
        try {
          await api.checkIn('goal-1');
          fail('must reject malformed check-in receipt');
        } catch (error) {
          expect(error.toString(), isNot(contains('raw-private-payload')));
        }
      }
    },
  );
}
