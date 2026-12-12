import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _hostPolicy({
  int revision = 3,
  bool enabled = true,
  Map<String, Object?>? additive,
  Map<String, Object?>? write,
}) => {
  'version': 1,
  'revision': revision,
  'enabled': enabled,
  'scenarios': const {
    'privateChat': true,
    'groupChat': false,
    'voice': false,
    'proactive': false,
    'schedule': false,
  },
  'capabilities': {
    'planning': false,
    'subagents': false,
    'skills': false,
    'memoryRead': false,
    'memoryWrite': false,
    'fileRead': false,
    'fileWrite': false,
    'shell': true,
    'web': false,
    'appRead': false,
    'appWrite': false,
    'externalMcp': false,
    ...?additive,
    ...?write,
  },
  'toolGrants': const {'bash': 'ask'},
  'budgets': const {
    'maxSteps': 8,
    'maxToolCalls': 8,
    'maxTokens': 32768,
    'maxCostMicros': 1000000,
    'maxDurationSeconds': 600,
    'dailyTokens': 100000,
    'dailyCostMicros': 5000000,
    'toolCountCap': 16,
  },
};

const _additiveArmed = <String, Object?>{
  'appReadConversations': true,
  'appReadMessages': true,
  'appReadGroups': false,
  'appReadProfile': false,
  'appReadSearch': false,
  'appReadFavorites': false,
  'appReadSchedule': false,
  'appReadMoments': false,
  'appReadPersona': false,
};

/// The three P3 write families, projected only by `caps=additive-write`.
const _writeArmed = <String, Object?>{
  'appWriteMessage': true,
  'appWriteSchedule': true,
  'appWriteMoment': false,
};

/// A loopback policy host whose status/body are decided per request, so a test
/// can model an old host that rejects the opt-in query or a PUT that fails.
final class _PolicyHost {
  _PolicyHost(this.route);

  /// Returns the HTTP status and JSON body (null = empty) for one request.
  final (int, Object?) Function(HttpRequest request) route;
  late HttpServer server;
  late HostConnection connection;
  late AgentApiClient api;
  final requests = <String>[];
  final bodies = <Map<String, Object?>>[];

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = AgentApiClient(connection);
    server.listen((request) async {
      requests.add('${request.method} ${request.uri}');
      final text = await utf8.decoder.bind(request).join();
      if (text.isNotEmpty) {
        bodies.add(Map<String, Object?>.from(jsonDecode(text) as Map));
      }
      final (status, value) = route(request);
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      if (value != null) request.response.write(jsonEncode(value));
      await request.response.close();
    });
  }

  Future<void> stop() async {
    connection.client.close(force: true);
    await server.close(force: true);
  }
}

void main() {
  late HttpServer server;
  late HostConnection connection;
  late AgentApiClient api;
  final requests = <String>[];
  final bodies = <Map<String, Object?>>[];

  Future<void> reply(HttpRequest request, Object? value) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(value));
    await request.response.close();
  }

  setUp(() async {
    requests.clear();
    bodies.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = AgentApiClient(connection);
    server.listen((request) async {
      requests.add('${request.method} ${request.uri}');
      final body = await utf8.decoder.bind(request).join();
      if (body.isNotEmpty) {
        bodies.add(Map<String, Object?>.from(jsonDecode(body) as Map));
      }
      final path = request.uri.path;
      if (path == '/api/v1/agent-runs/run-1/events') {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write(
          'data: {"seq":8,"type":"text_delta","runId":"run-1",'
          '"at":"2026-12-11T10:00:00Z","delta":"正在"}\n\n',
        );
        request.response.write(
          'data: {"seq":9,"type":"approval_requested","runId":"run-1",'
          '"at":"2026-12-11T10:00:01Z","approvalId":"approval-1",'
          '"callId":"call-1","toolName":"write","tier":"write",'
          '"argumentsSummary":"path=note.txt",'
          '"expiresAt":"2026-12-11T10:02:00Z"}\n\n',
        );
        await request.response.close();
        return;
      }
      if (path == '/api/v1/agent-runs/run-1') {
        return reply(request, {
          'runId': 'run-1',
          'aiId': 'ai-1',
          'conversationId': 'direct-1',
          'status': 'running',
          'policyRevision': 3,
          'toolsExecuted': 0,
          'createdAt': '2026-12-11T10:00:00Z',
          'updatedAt': '2026-12-11T10:00:00Z',
        });
      }
      if (path == '/api/v1/ai-profiles/ai-1/agent-policy') {
        if (request.uri.hasQuery) {
          request.response.statusCode = 400;
          return reply(request, {'error': 'invalid_argument'});
        }
        if (request.method == 'PUT') {
          return reply(request, _hostPolicy(revision: 4));
        }
        return reply(request, _hostPolicy());
      }
      return reply(request, <String, Object?>{});
    });
  });

  tearDown(() async {
    connection.client.close(force: true);
    await server.close(force: true);
  });

  test(
    'reads host run state and resumes SSE from the supplied cursor',
    () async {
      final state = await api.getRun('run-1');
      expect(state.runId, 'run-1');
      expect(state.status, AgentRunStatus.running);
      expect(state.lastSeq, 0);

      final events = await api.events('run-1', after: 7).toList();
      expect(events, hasLength(2));
      expect(events[0].type, AgentRunEventType.textDelta);
      expect(events[0].text, '正在');
      expect(events[1].type, AgentRunEventType.approvalRequested);
      expect(events[1].approvalId, 'approval-1');
      expect(events[1].toolCallId, 'call-1');
      expect(events[1].tier, AgentToolTier.write);
      expect(events[1].argumentsSummary, 'path=note.txt');
      expect(events[1].expiresAt, DateTime.utc(2026, 12, 11, 10, 2));
      expect(
        requests,
        containsAll([
          'GET /api/v1/agent-runs/run-1',
          'GET /api/v1/agent-runs/run-1/events?after=7',
        ]),
      );
    },
  );

  test('writes approval decisions and cancel to their run routes', () async {
    await api.resolveApproval(
      'run-1',
      'approval-1',
      AgentApprovalDecision.always,
    );
    await api.resolveApproval(
      'run-1',
      'approval-2',
      AgentApprovalDecision.deny,
    );
    await api.cancelRun('run-1');

    expect(bodies[0], {'decision': 'always'});
    expect(bodies[1], {'decision': 'deny'});
    expect(
      requests,
      containsAll([
        'POST /api/v1/agent-runs/run-1/approvals/approval-1',
        'POST /api/v1/agent-runs/run-1/approvals/approval-2',
        'POST /api/v1/agent-runs/run-1/cancel',
      ]),
    );
  });

  test(
    'loads and CAS-saves the host top-level policy representation',
    () async {
      final snapshot = await api.getPolicy('ai-1');
      expect(snapshot.aiId, 'ai-1');
      expect(snapshot.revision, 3);
      expect(snapshot.policy.allowsPrivateChat, isTrue);

      final saved = await api.putPolicy(
        'ai-1',
        snapshot.policy.copyWith(planningEnabled: true),
      );
      expect(saved.revision, 4);
      final body = bodies.last;
      expect(body['expectedRevision'], 3);
      expect(body['revision'], 3);
      expect(body['enabled'], isTrue);
      expect((body['capabilities']! as Map)['planning'], isTrue);
      expect(body.containsKey('policy'), isFalse);
      expect(body.containsKey('auditDetail'), isFalse);
    },
  );

  test(
    'rejects non-monotonic SSE cursors instead of replaying stale events',
    () async {
      final badServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => badServer.close(force: true));
      final badConnection = HostConnection(
        Uri.parse('http://127.0.0.1:${badServer.port}'),
        'access-token',
      );
      addTearDown(() => badConnection.client.close(force: true));
      badServer.listen((request) async {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write(
          'data: {"seq":3,"type":"text_delta","runId":"run-1",'
          '"at":"2026-12-11T10:00:00Z","delta":"旧事件"}\n\n',
        );
        await request.response.close();
      });

      await expectLater(
        AgentApiClient(badConnection).events('run-1', after: 7).drain<void>(),
        throwsFormatException,
      );
    },
  );

  test(
    'write opt-in GET and PUT carry the 24-key write body',
    () async {
      final host = _PolicyHost((request) {
        final caps = request.uri.queryParameters['caps'];
        if (request.method == 'PUT') {
          return (
            200,
            _hostPolicy(
              revision: 4,
              additive: _additiveArmed,
              write: _writeArmed,
            ),
          );
        }
        return caps == 'additive-write'
            ? (200, _hostPolicy(additive: _additiveArmed, write: _writeArmed))
            : (400, {'error': 'invalid_argument'});
      });
      await host.start();
      addTearDown(host.stop);

      final snapshot = await host.api.getPolicy('ai-1');
      expect(snapshot.policy.knowsAdditiveCapabilities, isTrue);
      expect(snapshot.policy.appReadConversationsEnabled, isTrue);
      // The write opt-in is tried first; this host rejects every other query.
      expect(host.requests, [
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
      ]);

      final saved = await host.api.putPolicy('ai-1', snapshot.policy);
      expect(saved.revision, 4);
      expect(
        host.requests.last,
        'PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
      );
      final body = host.bodies.last;
      expect(body['expectedRevision'], 3);
      final caps = body['capabilities']! as Map;
      expect(caps, hasLength(24));
      for (final key in {..._additiveArmed.keys, ..._writeArmed.keys}) {
        expect(caps.containsKey(key), isTrue, reason: key);
      }
      expect(caps['appWriteMessage'], isTrue);
      expect(caps['appWriteSchedule'], isTrue);
      expect(caps['appWriteMoment'], isFalse);
      // The PUT format follows the snapshot and is never retried.
      expect(
        host.requests.where((request) => request.startsWith('PUT')),
        hasLength(1),
      );
    },
  );

  test(
    'write opt-in rejected: falls back to caps=additive and stays there',
    () async {
      final host = _PolicyHost((request) {
        final caps = request.uri.queryParameters['caps'];
        if (request.method == 'PUT') {
          return (200, _hostPolicy(revision: 4, additive: _additiveArmed));
        }
        return caps == 'additive-write'
            ? (400, {'error': 'invalid_argument'})
            : (200, _hostPolicy(additive: _additiveArmed));
      });
      await host.start();
      addTearDown(host.stop);

      final snapshot = await host.api.getPolicy('ai-1');
      expect(snapshot.policy.knowsAdditiveCapabilities, isTrue);
      expect(host.requests, [
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
      ]);

      await host.api.putPolicy('ai-1', snapshot.policy);
      expect(
        host.requests.last,
        'PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
      );
      final caps = host.bodies.last['capabilities']! as Map;
      expect(caps, hasLength(21));
      for (final key in _writeArmed.keys) {
        expect(caps.containsKey(key), isFalse, reason: key);
      }
    },
  );

  test(
    'both opt-ins rejected: falls back to v1 and keeps the legacy body',
    () async {
      final host = _PolicyHost((request) {
        if (request.method == 'GET' && request.uri.hasQuery) {
          return (400, {'error': 'invalid_argument'});
        }
        return (
          200,
          request.method == 'PUT' ? _hostPolicy(revision: 4) : _hostPolicy(),
        );
      });
      await host.start();
      addTearDown(host.stop);

      final snapshot = await host.api.getPolicy('ai-1');
      expect(snapshot.policy.knowsAdditiveCapabilities, isFalse);
      expect(snapshot.policy.appReadConversationsEnabled, isFalse);
      // Exactly one attempt per opt-in, then one plain v1 GET; nothing else.
      expect(host.requests, [
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
        'GET /api/v1/ai-profiles/ai-1/agent-policy',
      ]);

      // A save on the v1 snapshot keeps the legacy closed body and no query.
      await host.api.putPolicy(
        'ai-1',
        snapshot.policy.copyWith(planningEnabled: true),
      );
      expect(host.requests.last, 'PUT /api/v1/ai-profiles/ai-1/agent-policy');
      final caps = host.bodies.last['capabilities']! as Map;
      expect(caps, hasLength(12));
      expect(caps.containsKey('appReadConversations'), isFalse);
      expect(caps.containsKey('appWriteMessage'), isFalse);
    },
  );

  test(
    'a 200 whose projection does not match the write opt-in is an error',
    () async {
      // A 12-key answer to the write opt-in is a protocol error, not a
      // fallback: no second request may follow.
      final narrow = _PolicyHost((request) => (200, _hostPolicy()));
      await narrow.start();
      addTearDown(narrow.stop);
      await expectLater(narrow.api.getPolicy('ai-1'), throwsFormatException);
      expect(narrow.requests, [
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
      ]);

      // A 21-key answer to the write opt-in is a protocol error too.
      final additiveOnly = _PolicyHost(
        (request) => (200, _hostPolicy(additive: _additiveArmed)),
      );
      await additiveOnly.start();
      addTearDown(additiveOnly.stop);
      await expectLater(
        additiveOnly.api.getPolicy('ai-1'),
        throwsFormatException,
      );
      expect(additiveOnly.requests, [
        'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
      ]);
    },
  );

  test('a failed write PUT is never retried or downgraded to v1', () async {
    final host = _PolicyHost((request) {
      if (request.method == 'PUT') {
        return (400, {'error': 'invalid_argument'});
      }
      return (200, _hostPolicy(additive: _additiveArmed, write: _writeArmed));
    });
    await host.start();
    addTearDown(host.stop);

    final snapshot = await host.api.getPolicy('ai-1');
    expect(snapshot.policy.knowsAdditiveCapabilities, isTrue);
    await expectLater(
      host.api.putPolicy('ai-1', snapshot.policy),
      throwsA(isA<HostRequestException>()),
    );
    // One PUT attempt, still opted in; no silent plain-body retry.
    final puts = host.requests.where((r) => r.startsWith('PUT')).toList();
    expect(puts, [
      'PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
    ]);
  });

  test('a write PUT answered with a narrower projection is never retried', () async {
    final host = _PolicyHost(
      (request) => request.method == 'GET'
          ? (200, _hostPolicy(additive: _additiveArmed, write: _writeArmed))
          : (200, _hostPolicy(revision: 4)),
    );
    await host.start();
    addTearDown(host.stop);
    final snapshot = await host.api.getPolicy('ai-1');
    await expectLater(
      host.api.putPolicy('ai-1', snapshot.policy),
      throwsFormatException,
    );
    expect(host.requests, [
      'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
      'PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
    ]);
  });

  test('an exec-tier approval keeps the SSE stream alive', () async {
    final sse = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => sse.close(force: true));
    final connection = HostConnection(
      Uri.parse('http://127.0.0.1:${sse.port}'),
      'access-token',
    );
    addTearDown(() => connection.client.close(force: true));
    sse.listen((request) async {
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      request.response.write(
        'data: {"seq":1,"type":"approval_requested","runId":"run-1",'
        '"at":"2026-12-11T10:00:00Z","approvalId":"approval-1","callId":"call-1",'
        '"toolName":"bash","tier":"exec","argumentsSummary":"echo ok",'
        '"expiresAt":"2026-12-11T10:02:00Z"}\n\n',
      );
      request.response.write(
        'data: {"seq":2,"type":"approval_requested","runId":"run-1",'
        '"at":"2026-12-11T10:00:01Z","approvalId":"approval-2","callId":"call-2",'
        '"toolName":"mcp__weather__get_forecast","tier":"future-tier",'
        '"argumentsSummary":"city=X","expiresAt":"2026-12-11T10:02:00Z"}\n\n',
      );
      request.response.write(
        'data: {"seq":3,"type":"run_completed","runId":"run-1",'
        '"at":"2026-12-11T10:00:02Z"}\n\n',
      );
      await request.response.close();
    });

    // The stream must deliver every event; an unknown tier may never kill it.
    final events = await AgentApiClient(
      connection,
    ).events('run-1', after: 0).toList();
    expect(events.map((event) => event.seq), [1, 2, 3]);
    expect(events[0].type, AgentRunEventType.approvalRequested);
    expect(events[0].tier, AgentToolTier.execute);
    expect(events[0].toolName, 'bash');
    expect(events[1].tier, AgentToolTier.execute);
    expect(events[1].toolName, 'mcp__weather__get_forecast');
    expect(events[2].type, AgentRunEventType.runCompleted);
  });

  test('a non-400 GET failure surfaces without any fallback', () async {
    final host = _PolicyHost((request) => (500, null));
    await host.start();
    addTearDown(host.stop);

    await expectLater(
      host.api.getPolicy('ai-1'),
      throwsA(isA<HostRequestException>()),
    );
    expect(host.requests, [
      'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive-write',
    ]);
  });
}
