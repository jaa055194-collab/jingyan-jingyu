import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _ai = 'ai-1';

Map<String, Object?> stickyJson({
  String id = 'sticky-1',
  String status = 'confirmed',
  String kind = 'todo',
  String text = '周五交报告',
  String? quote = '周五要交报告',
  String? dueAt = '2026-12-05T02:00:00.000Z',
  int? utcOffsetMinutes = 480,
  int revision = 2,
  int boardRevision = 7,
  String? upgradedCommitmentId,
}) => {
  'id': id,
  'aiAccountId': _ai,
  'conversationId': 'owner-ai-direct',
  'kind': kind,
  'text': text,
  'quote': quote,
  'sourceMessageIds': ['message-1'],
  'status': status,
  'revision': revision,
  'boardRevision': boardRevision,
  'dueAt': dueAt,
  'utcOffsetMinutes': utcOffsetMinutes,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': status == 'pending' ? null : '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': '2026-12-06T02:00:00.000Z',
  'upgradedCommitmentId': upgradedCommitmentId,
  'reminderDeliveredAt': null,
};

Map<String, Object?> _listJson({int boardRevision = 7, List<Object?>? items}) => {
  'items': items ?? [stickyJson()],
  'boardRevision': boardRevision,
};

Map<String, Object?> _commitmentCandidate() => {
  'id': 'commitment-1',
  'status': 'candidate',
  'title': '周五交报告',
  'detail': null,
  'quote': '周五要交报告',
  'startsAt': '2026-12-05T02:00:00.000Z',
  'endsAt': null,
  'utcOffsetMinutes': 480,
  'evidenceLevel': 'user_stated',
  'source': 'sticky_note',
  'confidence': 100,
  'decidedAt': null,
  'completedAt': null,
  'candidateExpiresAt': '2026-12-06T02:00:00.000Z',
  'createdAt': '2026-11-29T02:00:00.000Z',
  'reminders': <Object?>[],
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late StickyApi api;
  late List<String> methods;
  late List<String> paths;
  late List<String> queries;
  late List<String?> auth;
  late List<String> bodies;
  late List<(Object?, int)> responses;
  late bool serving;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = StickyApi(connection);
    methods = [];
    paths = [];
    queries = [];
    auth = [];
    bodies = [];
    responses = [];
    serving = false;
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  void reply(Object? payload, {int status = 200}) {
    responses.add((payload, status));
    if (serving) return;
    serving = true;
    server.listen((request) async {
      methods.add(request.method);
      paths.add(request.uri.path);
      queries.add(request.uri.query);
      auth.add(request.headers.value(HttpHeaders.authorizationHeader));
      bodies.add(await utf8.decoder.bind(request).join());
      final next = responses.removeAt(0);
      request.response.statusCode = next.$2;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(next.$1));
      await request.response.close();
    });
  }

  test('list uses the canonical path, exact query and bearer, then parses', () async {
    reply(_listJson());
    final board = await api.list(_ai);
    expect(board.boardRevision, 7);
    expect(board.items.single.id, 'sticky-1');
    expect(board.items.single.text, '周五交报告');
    expect(board.items.single.kind, StickyKind.todo);
    expect(board.items.single.status, StickyStatus.confirmed);
    expect(board.items.single.dueAt, DateTime.utc(2026, 12, 5, 2));
    expect(methods, ['GET']);
    expect(paths, ['/api/v1/ai-profiles/ai-1/sticky-notes']);
    expect(queries, ['status=confirmed&limit=100']);
    expect(auth, ['Bearer fixture']);
  });

  test('list accepts the full 100-row board without truncation', () async {
    reply({
      'items': [
        for (var i = 0; i < 100; i++)
          stickyJson(id: 'sticky-$i', text: '第 $i 条'),
      ],
      'boardRevision': 7,
    });
    final board = await api.list(_ai);
    expect(board.items, hasLength(100));
    expect(board.items.last.id, 'sticky-99');
    expect(queries.single, 'status=confirmed&limit=100');
  });

  test('list all and pending status pass an explicit bounded query', () async {
    reply({'items': <Object?>[], 'boardRevision': 0});
    reply({'items': <Object?>[], 'boardRevision': 0});
    await api.list(_ai, status: StickyListStatus.all, limit: 100);
    await api.list(_ai, status: StickyListStatus.pending, limit: 1);
    expect(queries, [
      'status=all&limit=100',
      'status=pending&limit=1',
    ]);
  });

  test('list rejects malformed texts and bounds without leaking them', () async {
    final payloads = <Object?>[
      'raw-private-payload',
      {'items': <Object?>[]},
      {'items': <Object?>[], 'boardRevision': -1},
      {'items': <Object?>[], 'boardRevision': 1, 'extra': true},
      {
        'items': [stickyJson(text: 'x' * 501)],
        'boardRevision': 1,
      },
      {
        'items': [stickyJson(kind: 'system')],
        'boardRevision': 1,
      },
      {
        'items': [stickyJson(status: 'approved')],
        'boardRevision': 1,
      },
      {
        'items': [stickyJson(dueAt: null, utcOffsetMinutes: 480)],
        'boardRevision': 1,
      },
      {
        'items': [stickyJson(dueAt: '2026-12-05 02:00', utcOffsetMinutes: 480)],
        'boardRevision': 1,
      },
      {
        'items': [
          for (var i = 0; i < 101; i++)
            stickyJson(id: 'sticky-$i'),
        ],
        'boardRevision': 1,
      },
    ];
    for (final payload in payloads) {
      reply(payload);
      try {
        await api.list(_ai);
        fail('must reject malformed sticky payload');
      } catch (error) {
        expect(error.toString(), isNot(contains('raw-private-payload')));
      }
    }
  });

  test('local query validation never reaches the host', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      await request.response.close();
    });
    for (final limit in [0, 101]) {
      await expectLater(api.list(_ai, limit: limit), throwsFormatException);
    }
    await expectLater(api.list('bad/id'), throwsFormatException);
    expect(calls, 0);
  });

  test('decision posts one explicit body and parses the host receipt', () async {
    reply({'note': stickyJson(revision: 2), 'boardRevision': 7});
    final note = await api.decide(_ai, 'sticky-1', decision: StickyDecision.approve);
    expect(note.revision, 2);
    expect(methods, ['POST']);
    expect(paths, ['/api/v1/ai-profiles/ai-1/sticky-notes/sticky-1/decision']);
    expect(jsonDecode(bodies.single), {'decision': 'approve'});
  });

  test('set due sends both expected revision and due pair, and clears both', () async {
    reply({
      'note': stickyJson(
        dueAt: '2026-12-06T02:00:00.000Z',
        utcOffsetMinutes: 480,
        revision: 3,
        boardRevision: 8,
      ),
      'boardRevision': 8,
    });
    await api.setDue(
      _ai,
      'sticky-1',
      expectedRevision: 2,
      dueAt: DateTime.utc(2026, 12, 6, 2),
      utcOffsetMinutes: 480,
    );
    expect(paths.single, '/api/v1/ai-profiles/ai-1/sticky-notes/sticky-1');
    expect(jsonDecode(bodies.single), {
      'expectedRevision': 2,
      'dueAt': '2026-12-06T02:00:00.000Z',
      'utcOffsetMinutes': 480,
    });
    reply({
      'note': stickyJson(
        dueAt: null,
        utcOffsetMinutes: null,
        revision: 4,
        boardRevision: 9,
      ),
      'boardRevision': 9,
    });
    await api.setDue(_ai, 'sticky-1', expectedRevision: 3);
    expect(jsonDecode(bodies.last), {
      'expectedRevision': 3,
      'dueAt': null,
      'utcOffsetMinutes': null,
    });
  });

  test('set due validates local pairing and offset bounds before the host', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      await request.response.close();
    });
    await expectLater(
      api.setDue(
        _ai,
        'sticky-1',
        expectedRevision: 0,
        dueAt: DateTime.utc(2026, 12, 6),
        utcOffsetMinutes: 480,
      ),
      throwsFormatException,
    );
    await expectLater(
      api.setDue(
        _ai,
        'sticky-1',
        expectedRevision: 1,
        dueAt: DateTime.utc(2026, 12, 6),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.setDue(
        _ai,
        'sticky-1',
        expectedRevision: 1,
        utcOffsetMinutes: 480,
      ),
      throwsFormatException,
    );
    await expectLater(
      api.setDue(
        _ai,
        'sticky-1',
        expectedRevision: 1,
        dueAt: DateTime.utc(2026, 12, 6),
        utcOffsetMinutes: 900,
      ),
      throwsFormatException,
    );
    expect(calls, 0);
  });

  test('clear sends CAS and client operation id, then parses the receipt', () async {
    reply({'clearedCount': 3, 'boardRevision': 8, 'applied': true});
    final result = await api.clear(
      _ai,
      expectedBoardRevision: 7,
      clientOperationId: 'operation-1',
    );
    expect(result.clearedCount, 3);
    expect(result.boardRevision, 8);
    expect(result.applied, isTrue);
    expect(methods, ['DELETE']);
    expect(paths, ['/api/v1/ai-profiles/ai-1/sticky-notes']);
    expect(jsonDecode(bodies.single), {
      'expectedBoardRevision': 7,
      'clientOperationId': 'operation-1',
    });
  });

  test('clear rejects malformed operation ids and bounds before the host', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      await request.response.close();
    });
    for (final id in ['', 'bad id', 'x' * 65]) {
      await expectLater(
        api.clear(
          _ai,
          expectedBoardRevision: 7,
          clientOperationId: id,
        ),
        throwsFormatException,
      );
    }
    await expectLater(
      api.clear(
        _ai,
        expectedBoardRevision: -1,
        clientOperationId: 'operation-1',
      ),
      throwsFormatException,
    );
    expect(calls, 0);
  });

  test('upgrade posts expected revision and requires an upgraded host note', () async {
    reply({
      'note': stickyJson(
        status: 'upgraded',
        revision: 3,
        boardRevision: 9,
        upgradedCommitmentId: 'commitment-1',
      ),
      'commitment': _commitmentCandidate(),
      'boardRevision': 9,
    });
    final result = await api.upgrade(_ai, 'sticky-1', expectedRevision: 2);
    expect(result.note.status, StickyStatus.upgraded);
    expect(result.note.upgradedCommitmentId, 'commitment-1');
    expect(result.commitment.status, 'candidate');
    expect(result.boardRevision, 9);
    expect(paths.single, '/api/v1/ai-profiles/ai-1/sticky-notes/sticky-1/upgrade');
    expect(jsonDecode(bodies.single), {'expectedRevision': 2});
  });

  test('reminders and acknowledgement use their own reminder routes', () async {
    reply({
      'items': [stickyJson()],
    });
    final reminders = await api.reminders(_ai);
    expect(reminders.single.id, 'sticky-1');
    expect(reminders.single.text, '周五交报告');
    expect(paths.single, '/api/v1/ai-profiles/ai-1/sticky-notes/reminders');
    reply({
      'note': stickyJson(revision: 3, boardRevision: 9),
      'boardRevision': 9,
    });
    await api.ackReminder(_ai, 'sticky-1', expectedRevision: 2);
    expect(
      paths.last,
      '/api/v1/ai-profiles/ai-1/sticky-notes/sticky-1/reminder-ack',
    );
    expect(jsonDecode(bodies.last), {'expectedRevision': 2});
  });

  test('writes never replay authentication and map HTTP statuses safely', () async {
    var renewals = 0;
    final guarded = HostConnection(
      connection.base,
      'stale',
      onUnauthorized: () async {
        renewals++;
        return true;
      },
    );
    addTearDown(guarded.close);
    reply({'error': 'unauthorized'}, status: 401);
    await expectLater(
      StickyApi(guarded).decide(_ai, 'sticky-1', decision: StickyDecision.reject),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unauthenticated,
        ),
      ),
    );
    expect(renewals, 0);
    expect(methods, ['POST']);
  });
}