import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';

/// One host-shaped history row. [overrides] replaces fields and [drop] removes
/// them, so each malformed case differs from the valid row in exactly one way.
Map<String, Object?> _row({
  Map<String, Object?> overrides = const {},
  List<String> drop = const [],
}) => {
  'runId': 'run-1',
  'aiId': 'ai-1',
  'conversationId': 'direct-1',
  'status': 'completed',
  'policyRevision': 3,
  'toolsExecuted': 2,
  'createdAt': '2026-12-11T10:00:00Z',
  'updatedAt': '2026-12-11T10:00:05Z',
  ...overrides,
}..removeWhere((key, _) => drop.contains(key));

/// A loopback host whose list body is decided per request.
final class _HistoryHost {
  late HttpServer server;
  late HostConnection connection;
  late AgentApiClient api;
  final requests = <Uri>[];
  Object? body = const {'runs': <Object?>[]};

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = AgentApiClient(connection);
    server.listen((request) async {
      requests.add(request.uri);
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
  }

  Future<void> stop() async {
    connection.client.close(force: true);
    await server.close(force: true);
  }
}

void main() {
  late _HistoryHost host;

  setUp(() async {
    host = _HistoryHost();
    await host.start();
  });

  tearDown(() async => host.stop());

  test('reads the owner-scoped page newest first and narrows by AI', () async {
    host.body = {
      'runs': [
        _row(
          overrides: {
            'runId': 'run-2',
            'status': 'failed',
            'toolsExecuted': 0,
            'createdAt': '2026-12-11T11:00:00Z',
            'updatedAt': '2026-12-11T11:00:07Z',
            'completedAt': '2026-12-11T11:00:09Z',
            'errorCode': 'host_restart',
          },
        ),
        _row(
          overrides: {
            'runId': 'run-1',
            'status': 'awaiting_approval',
            'toolsExecuted': 1,
            'finalMessageId': 'msg-1',
          },
        ),
      ],
    };

    final runs = await host.api.listRuns(limit: 2, aiId: 'ai-1');

    expect(runs, hasLength(2));
    expect(runs[0].runId, 'run-2');
    expect(runs[0].status, AgentRunStatus.failed);
    expect(runs[0].errorCode, 'host_restart');
    expect(runs[0].completedAt, DateTime.utc(2026, 12, 11, 11, 0, 9));
    expect(runs[0].isTerminal, isTrue);
    expect(runs[1].runId, 'run-1');
    expect(runs[1].status, AgentRunStatus.awaitingApproval);
    expect(runs[1].finalMessageId, 'msg-1');
    expect(runs[1].completedAt, isNull);
    expect(runs[1].isTerminal, isFalse);
    expect(runs[1].policyRevision, 3);
    expect(runs[1].createdAt, DateTime.utc(2026, 12, 11, 10));
    expect(runs[1].updatedAt, DateTime.utc(2026, 12, 11, 10, 0, 5));

    expect(host.requests.single.path, '/api/v1/agent-runs');
    expect(host.requests.single.queryParameters, {
      'limit': '2',
      'aiId': 'ai-1',
    });
  });

  test('sends only the bounded limit when no AI filter is requested', () async {
    host.body = {'runs': <Object?>[]};

    expect(await host.api.listRuns(), isEmpty);
    expect(host.requests.single.queryParameters, {'limit': '20'});
  });

  test('accepts an empty page', () async {
    host.body = {'runs': <Object?>[]};

    expect(await host.api.listRuns(limit: 1), isEmpty);
  });

  test('rejects a limit outside 1..50 before sending a request', () async {
    for (final limit in [0, 51, -1, 1000]) {
      await expectLater(
        host.api.listRuns(limit: limit),
        throwsArgumentError,
        reason: 'limit $limit',
      );
    }
    expect(host.requests, isEmpty);
  });

  test('rejects an invalid AI filter before sending a request', () async {
    await expectLater(
      host.api.listRuns(aiId: '../etc/passwd'),
      throwsFormatException,
    );
    await expectLater(host.api.listRuns(aiId: ''), throwsFormatException);
    expect(host.requests, isEmpty);
  });

  test('rejects every malformed page shape', () async {
    final malformed = <String, Object?>{
      'runs missing': <String, Object?>{},
      'runs is not a list': {
        'runs': {'runId': 'run-1'},
      },
      'row is not an object': {
        'runs': ['run-1'],
      },
      'runId missing': {
        'runs': [
          _row(drop: const ['runId']),
        ],
      },
      'runId is not an id': {
        'runs': [
          _row(overrides: const {'runId': 'run/1'}),
        ],
      },
      'aiId is not an id': {
        'runs': [
          _row(overrides: const {'aiId': 'ai 1'}),
        ],
      },
      'conversationId missing': {
        'runs': [
          _row(drop: const ['conversationId']),
        ],
      },
      'status is unknown': {
        'runs': [
          _row(overrides: const {'status': 'paused'}),
        ],
      },
      'status is not a string': {
        'runs': [
          _row(overrides: const {'status': 4}),
        ],
      },
      'policyRevision is negative': {
        'runs': [
          _row(overrides: const {'policyRevision': -1}),
        ],
      },
      'policyRevision is not an int': {
        'runs': [
          _row(overrides: const {'policyRevision': '3'}),
        ],
      },
      'toolsExecuted is negative': {
        'runs': [
          _row(overrides: const {'toolsExecuted': -1}),
        ],
      },
      'toolsExecuted is not an int': {
        'runs': [
          _row(overrides: const {'toolsExecuted': 1.5}),
        ],
      },
      'createdAt missing': {
        'runs': [
          _row(drop: const ['createdAt']),
        ],
      },
      'createdAt is not UTC': {
        'runs': [
          _row(overrides: const {'createdAt': '2026-12-11T10:00:00+08:00'}),
        ],
      },
      'createdAt is not a timestamp': {
        'runs': [
          _row(overrides: const {'createdAt': 'yesterdayZ'}),
        ],
      },
      'updatedAt precedes createdAt': {
        'runs': [
          _row(overrides: const {'updatedAt': '2026-12-11T09:59:59Z'}),
        ],
      },
      'completedAt precedes createdAt': {
        'runs': [
          _row(overrides: const {'completedAt': '2026-12-11T09:59:59Z'}),
        ],
      },
      'errorCode is empty': {
        'runs': [
          _row(overrides: const {'errorCode': ''}),
        ],
      },
      'errorCode is unbounded': {
        'runs': [
          _row(overrides: {'errorCode': 'e' * 129}),
        ],
      },
      'finalMessageId is not an id': {
        'runs': [
          _row(overrides: const {'finalMessageId': 'msg/1'}),
        ],
      },
      'page exceeds the 50-row bound': {
        'runs': [
          for (var index = 0; index <= AgentRunSummary.maxLimit; index++)
            _row(
              overrides: {
                'runId': 'run-$index',
                'createdAt': '2026-12-11T10:00:00Z',
              },
            ),
        ],
      },
      'page is not newest first': {
        'runs': [
          _row(overrides: const {'runId': 'run-1'}),
          _row(
            overrides: const {
              'runId': 'run-2',
              'createdAt': '2026-12-11T10:00:01Z',
              'updatedAt': '2026-12-11T10:00:06Z',
            },
          ),
        ],
      },
    };

    for (final entry in malformed.entries) {
      host.body = entry.value;
      await expectLater(
        host.api.listRuns(),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

  test('rejects a page that answers a different AI filter', () async {
    host.body = {
      'runs': [
        _row(overrides: const {'aiId': 'ai-2'}),
      ],
    };

    await expectLater(host.api.listRuns(aiId: 'ai-1'), throwsFormatException);
  });
}
