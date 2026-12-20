import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/scheduled_messages_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _group = 'group-a';
const _base = '/api/v1/conversations/group-a/scheduled-messages';
const _instant = '2090-06-15T09:32:00.000Z';

Map<String, Object?> row({
  String id = 'job-a',
  String group = _group,
  String at = _instant,
  String status = 'pending',
}) => {'id': id, 'conversationId': group, 'deliverAt': at, 'status': status};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late ScheduledMessagesApi api;
  late Object? response;
  late int status;
  late int authRenewals;
  final requests = <(String, String, String)>[];
  final queued = <(int, Object?)>[];
  final at = DateTime.parse(_instant);

  setUp(() async {
    response = null;
    status = 200;
    authRenewals = 0;
    requests.clear();
    queued.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((request.method, request.uri.toString(), raw));
      final (replyStatus, replyBody) = queued.isEmpty
          ? (status, response)
          : queued.removeAt(0);
      request.response.statusCode = replyStatus;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(replyBody));
      await request.response.close();
    });
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'synthetic',
      onUnauthorized: () async {
        authRenewals++;
        return true;
      },
    );
    api = ScheduledMessagesApi(connection);
  });
  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test(
    'legacy POST sends only plain text and verifies the pending 200 receipt',
    () async {
      response = row();
      final result = await api.create(_group, text: '相同文字\n第二行', at: at);
      expect(result, isA<ScheduleCreated>());
      final item = (result as ScheduleCreated).item;
      expect(
        (item.id, item.conversationId, item.at, item.status),
        ('job-a', _group, at, ScheduleStatus.pending),
      );
      expect(requests.single.$1, 'POST');
      expect(requests.single.$2, _base);
      expect(jsonDecode(requests.single.$3), {
        'kind': 'text',
        'body': {'text': '相同文字\n第二行'},
        'deliverAt': _instant,
      });
    },
  );

  test(
    'POST with mismatched or malformed success can never confirm a job',
    () async {
      for (final receipt in [
        row(group: 'group-b'),
        row(id: '../outside'),
        row(status: 'delivered'),
        row(at: '2090-06-15T09:33:00.000Z'),
        row(at: '2090-06-15T09:32:00+00:00'),
        {...row(), 'body': 'not expected'},
      ]) {
        response = receipt;
        expect(
          (await api.create(
            _group,
            text: 'synthetic',
            at: at,
          ) as ScheduleFailure).problem,
          ScheduleProblem.unknown,
        );
      }
      status = 200;
      for (final code in [201, 202, 204]) {
        status = code;
        response = row();
        expect(
          (await api.create(
            _group,
            text: 'synthetic',
            at: at,
          ) as ScheduleFailure).problem,
          ScheduleProblem.unknown,
          reason: 'HTTP $code',
        );
      }
      expect(requests, hasLength(9));
    },
  );

  test(
    'empty, oversized, invalid target and past requests never reach the host',
    () async {
      final results = [
        await api.create(_group, text: ' \t\n', at: at),
        await api.create(_group, text: '界' * 30000, at: at),
        await api.create('../outside', text: 'synthetic', at: at),
        await api.create(_group, text: 'synthetic', at: DateTime.utc(2000)),
        await api.read(_group, knownId: '../outside'),
      ];
      for (final result in results) {
        expect((result as ScheduleFailure).problem, ScheduleProblem.refused);
      }
      expect(requests, isEmpty);
    },
  );

  test(
    'reads strict sender metadata for one conversation and optional known ID',
    () async {
      response = {
        'scheduledMessages': [
          row(id: 'job-d', status: 'delivered'),
          row(id: 'job-c', status: 'cancelled'),
          row(id: 'job-b', status: 'expired'),
          row(),
        ],
        'hasMore': false,
      };
      final list = await api.read(_group) as ScheduleLoaded;
      expect(list.items.map((item) => item.status), [
        ScheduleStatus.delivered,
        ScheduleStatus.cancelled,
        ScheduleStatus.expired,
        ScheduleStatus.pending,
      ]);
      response = {
        'scheduledMessages': [row()],
        'hasMore': false,
      };
      final item = await api.read(_group, knownId: 'job-a') as ScheduleLoaded;
      expect(item.items.single.id, 'job-a');
      expect(requests, [
        ('GET', _base, ''),
        ('GET', '$_base?scheduledId=job-a', ''),
      ]);
      status = 404;
      response = {'error': 'not_found'};
      expect(
        (await api.read(_group, knownId: 'job-a') as ScheduleFailure).problem,
        ScheduleProblem.refused,
      );
    },
  );

  test('malformed or unbounded status data is rejected rather than partially displayed', () async {
    for (final rows in [
      [row(group: 'group-b')],
      [row(status: 'sent')],
      [row(at: '2090-02-30T09:32:00.000Z')],
      [row(), row()],
      [
        {...row(), 'senderId': 'other'},
      ],
      [for (var n = 0; n < 51; n++) row(id: 'id-$n')],
    ]) {
      response = {'scheduledMessages': rows, 'hasMore': false};
      expect(
        (await api.read(_group) as ScheduleFailure).problem,
        ScheduleProblem.unavailable,
      );
    }
    response = {
      'scheduledMessages': [row(id: 'job-b')],
      'hasMore': false,
    };
    expect(
      await api.read(_group, knownId: 'job-a'),
      const ScheduleFailure(ScheduleProblem.unavailable),
    );
    response = {
      'scheduledMessages': [],
      'hasMore': false,
      'unexpected': 'a' * 20000,
    };
    expect(
      await api.read(_group),
      const ScheduleFailure(ScheduleProblem.unavailable),
    );
  });

  test(
    'legacy DELETE is bodyless, strict, and never retries an unknown outcome',
    () async {
      response = {
        'scheduledMessages': [row(), row(id: 'job-d', status: 'delivered')],
        'hasMore': false,
      };
      final list = await api.read(_group) as ScheduleLoaded;
      final (pending, delivered) = (list.items.first, list.items.last);
      expect(
        await api.cancel(_group, item: delivered),
        const ScheduleFailure(ScheduleProblem.refused),
      );
      expect(
        await api.cancel('group-b', item: pending),
        const ScheduleFailure(ScheduleProblem.refused),
      );
      expect(requests, hasLength(1));
      for (final (code, body, result) in <(int, Object, ScheduleResult)>[
        (200, {'cancelled': true}, const ScheduleCancelled()),
        (
          200,
          {'cancelled': false},
          const ScheduleFailure(ScheduleProblem.unknown),
        ),
        (
          200,
          {'cancelled': true, 'message': 'other'},
          const ScheduleFailure(ScheduleProblem.unknown),
        ),
        (
          401,
          {'error': 'unauthenticated'},
          const ScheduleFailure(ScheduleProblem.refused),
        ),
        (
          403,
          {'error': 'forbidden'},
          const ScheduleFailure(ScheduleProblem.refused),
        ),
        (
          500,
          {'error': 'internal'},
          const ScheduleFailure(ScheduleProblem.unknown),
        ),
      ]) {
        status = code;
        response = body;
        expect(await api.cancel(_group, item: pending), result);
      }
      expect(requests.skip(1), List.filled(6, ('DELETE', '$_base/job-a', '')));
      expect(authRenewals, 0);
    },
  );

  test('ambiguous create does not repeat or infer identity', () async {
    status = 500;
    response = {'error': 'unavailable'};
    expect(
      await api.create(_group, text: 'synthetic', at: at),
      const ScheduleFailure(ScheduleProblem.unknown),
    );
    status = 401;
    expect(
      await api.create(_group, text: 'synthetic', at: at),
      const ScheduleFailure(ScheduleProblem.refused),
    );
    expect(requests.map((entry) => entry.$1), ['POST', 'POST']);
    expect(authRenewals, 0);
  });

  test(
    'status paging sends status/limit/cursor and parses nextCursor strictly',
    () async {
      response = {
        'scheduledMessages': [row(id: 'job-a')],
        'hasMore': true,
        'nextCursor': 'cursor-1',
      };
      final first = await api.read(
        _group,
        status: ScheduleStatus.pending,
      ) as ScheduleLoaded;
      expect(first.legacy, isFalse);
      expect(first.hasMore, isTrue);
      expect(first.nextCursor, 'cursor-1');
      expect(first.items.single.id, 'job-a');
      expect(requests.single.$2, '$_base?status=pending&limit=50');

      response = {
        'scheduledMessages': [row(id: 'job-b')],
        'hasMore': false,
      };
      final second = await api.read(
        _group,
        status: ScheduleStatus.pending,
        cursor: 'cursor-1',
        timeZoneId: 'Asia/Shanghai',
      ) as ScheduleLoaded;
      expect(second.hasMore, isFalse);
      expect(second.nextCursor, isNull);
      expect(Uri.parse(requests.last.$2).queryParameters, {
        'status': 'pending',
        'limit': '50',
        'cursor': 'cursor-1',
        'timeZoneId': 'Asia/Shanghai',
      });

      response = {
        'scheduledMessages': [row(id: 'job-c')],
        'hasMore': true,
        'nextCursor': 'cursor-2',
      };
      final delivered = await api.read(
        _group,
        status: ScheduleStatus.delivered,
        limit: 100,
      ) as ScheduleLoaded;
      expect(delivered.nextCursor, 'cursor-2');
      expect(Uri.parse(requests.last.$2).queryParameters, {
        'status': 'delivered',
        'limit': '100',
      });
    },
  );

  test(
    'paged contract rejects missing, repeated, stray or unbounded cursors',
    () async {
      for (final (body, cursor) in <(Map<String, Object?>, String?)>[
        (
          {
            'scheduledMessages': [row()],
            'hasMore': true,
          },
          null,
        ),
        (
          {
            'scheduledMessages': [row()],
            'hasMore': true,
            'nextCursor': '',
          },
          null,
        ),
        (
          {
            'scheduledMessages': [row()],
            'hasMore': true,
            'nextCursor': 7,
          },
          null,
        ),
        (
          {
            'scheduledMessages': [row()],
            'hasMore': true,
            'nextCursor': 'same',
          },
          'same',
        ),
        (
          {
            'scheduledMessages': [row()],
            'hasMore': false,
            'nextCursor': 'next',
          },
          null,
        ),
        (
          {
            'scheduledMessages': <Object?>[],
            'hasMore': true,
            'nextCursor': 'next',
          },
          null,
        ),
        (
          {
            'scheduledMessages': [row(), row(id: 'job-b')],
            'hasMore': false,
          },
          null,
        ),
      ]) {
        response = body;
        final result = await api.read(
          _group,
          status: ScheduleStatus.pending,
          cursor: cursor,
          limit: 1,
        );
        expect(
          (result as ScheduleFailure).problem,
          ScheduleProblem.unavailable,
          reason: '$body cursor=$cursor',
        );
      }
      // Local invalid paging arguments never reach the host.
      final before = requests.length;
      for (final result in [
        await api.read(_group, status: ScheduleStatus.pending, limit: 0),
        await api.read(_group, status: ScheduleStatus.pending, limit: 101),
        await api.read(_group, status: ScheduleStatus.pending, cursor: ''),
        await api.read(
          _group,
          status: ScheduleStatus.pending,
          cursor: 'c' * 4097,
        ),
        await api.read(
          _group,
          status: ScheduleStatus.pending,
          knownId: 'job-a',
        ),
        await api.read(_group, cursor: 'cursor-1'),
        await api.read(_group, limit: 10),
        await api.read(_group, knownId: 'job-a', limit: 10),
      ]) {
        expect((result as ScheduleFailure).problem, ScheduleProblem.refused);
      }
      expect(requests.length, before);
    },
  );

  test(
    'legacy unfiltered list is marked legacy and may lack a cursor',
    () async {
      response = {
        'scheduledMessages': [
          row(id: 'job-a'),
          row(id: 'job-b', status: 'delivered'),
        ],
        'hasMore': true,
      };
      final loaded = await api.read(_group) as ScheduleLoaded;
      expect(loaded.legacy, isTrue);
      expect(loaded.hasMore, isTrue);
      expect(loaded.nextCursor, isNull);
      expect(requests.single.$2, _base);
      response = {
        'scheduledMessages': [row()],
        'hasMore': false,
        'nextCursor': 'legacy-cursor',
      };
      expect(
        (await api.read(_group) as ScheduleFailure).problem,
        ScheduleProblem.unavailable,
      );
    },
  );

  test(
    'old host 400 on first paged read falls back once to the legacy list',
    () async {
      queued.addAll([
        (400, {'error': 'invalid_argument'}),
        (
          200,
          {
            'scheduledMessages': [
              row(id: 'job-a'),
              row(id: 'job-b', status: 'delivered'),
            ],
            'hasMore': true,
          },
        ),
      ]);
      final loaded = await api.read(
        _group,
        status: ScheduleStatus.pending,
        timeZoneId: 'Asia/Shanghai',
      ) as ScheduleLoaded;
      expect(loaded.legacy, isTrue);
      expect(loaded.hasMore, isTrue);
      expect(loaded.nextCursor, isNull);
      expect(loaded.items.map((item) => item.id), ['job-a', 'job-b']);
      expect(requests, hasLength(2));
      expect(Uri.parse(requests.first.$2).queryParameters, {
        'status': 'pending',
        'limit': '50',
        'timeZoneId': 'Asia/Shanghai',
      });
      expect(requests.last.$2, _base);

      // A failing legacy readback is reported as such and never retried again.
      requests.clear();
      queued.addAll([
        (400, {'error': 'invalid_argument'}),
        (404, {'error': 'not_found'}),
      ]);
      final failed = await api.read(
        _group,
        status: ScheduleStatus.pending,
      ) as ScheduleFailure;
      expect(failed.problem, ScheduleProblem.refused);
      expect(failed.code, FailureCode.notFound);
      expect(requests, hasLength(2));

      // A rejected continuation is a real rejected cursor, never a legacy
      // retry.
      requests.clear();
      queued.add((400, {'error': 'invalid_argument'}));
      final rejected = await api.read(
        _group,
        status: ScheduleStatus.pending,
        cursor: 'cursor-1',
      ) as ScheduleFailure;
      expect(rejected.problem, ScheduleProblem.refused);
      expect(rejected.code, FailureCode.invalidArgument);
      expect(requests, hasLength(1));

      // Non-argument failures never fall back either.
      for (final code in [401, 403, 404, 500]) {
        requests.clear();
        status = code;
        response = {'error': 'unavailable'};
        final result = await api.read(_group, status: ScheduleStatus.pending);
        expect(result, isA<ScheduleFailure>(), reason: 'HTTP $code');
        expect(requests, hasLength(1), reason: 'HTTP $code');
      }
    },
  );

  test(
    'single-ID read is separate from paging and carries the failure code',
    () async {
      response = {
        'scheduledMessages': [row(id: 'job-a')],
        'hasMore': false,
      };
      final single = await api.read(
        _group,
        knownId: 'job-a',
        timeZoneId: 'Asia/Shanghai',
      ) as ScheduleLoaded;
      expect(single.legacy, isFalse);
      expect(single.items.single.id, 'job-a');
      expect(Uri.parse(requests.single.$2).queryParameters, {
        'scheduledId': 'job-a',
        'timeZoneId': 'Asia/Shanghai',
      });
      // A cursor on a single-ID answer is malformed.
      response = {
        'scheduledMessages': [row(id: 'job-a')],
        'hasMore': false,
        'nextCursor': 'cursor-1',
      };
      expect(
        (await api.read(_group, knownId: 'job-a') as ScheduleFailure).problem,
        ScheduleProblem.unavailable,
      );
      final pending = ScheduledMessage(
        id: 'job-a',
        conversationId: _group,
        at: at,
        status: ScheduleStatus.pending,
      );
      for (final (code, error, expected) in <(int, String, FailureCode)>[
        (400, 'invalid_argument', FailureCode.invalidArgument),
        (409, 'conflict', FailureCode.conflict),
        (401, 'unauthenticated', FailureCode.unauthenticated),
        (403, 'forbidden', FailureCode.forbidden),
        (404, 'not_found', FailureCode.notFound),
      ]) {
        status = code;
        response = {'error': error};
        final failed =
            await api.cancel(_group, item: pending) as ScheduleFailure;
        expect(failed.code, expected, reason: 'HTTP $code');
      }
    },
  );
}
