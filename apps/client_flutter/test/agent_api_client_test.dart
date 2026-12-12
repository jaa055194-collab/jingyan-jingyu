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
    'extended GET and PUT opt in with caps=additive and carry nine bits',
    () async {
      final host = _PolicyHost((request) {
        final additive = request.uri.queryParameters['caps'] == 'additive';
        if (request.method == 'PUT') {
          return (200, _hostPolicy(revision: 4, additive: _additiveArmed));
        }
        return (
          200,
          additive ? _hostPolicy(additive: _additiveArmed) : _hostPolicy(),
        );
      });
      await host.start();
      addTearDown(host.stop);

      final snapshot = await host.api.getPolicy('ai-1');
      expect(snapshot.policy.knowsAdditiveCapabilities, isTrue);
      expect(snapshot.policy.appReadConversationsEnabled, isTrue);
      expect(snapshot.policy.appReadMessagesEnabled, isTrue);
      expect(snapshot.policy.appReadGroupsEnabled, isFalse);
      expect(
        host.requests,
        contains('GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive'),
      );

      final saved = await host.api.putPolicy(
        'ai-1',
        snapshot.policy.copyWith(appReadMessagesEnabled: false),
      );
      expect(saved.revision, 4);
      expect(
        host.requests,
        contains('PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive'),
      );
      final body = host.bodies.last;
      expect(body['expectedRevision'], 3);
      final caps = body['capabilities']! as Map;
      expect(caps, hasLength(21));
      expect(caps['appReadMessages'], isFalse);
      expect(caps['appReadConversations'], isTrue);
      for (final key in _additiveArmed.keys) {
        expect(caps.containsKey(key), isTrue, reason: key);
      }
    },
  );

  test(
    'old host rejects the opt-in GET; client falls back to v1 only',
    () async {
      final host = _PolicyHost((request) {
        final additive = request.uri.queryParameters['caps'] == 'additive';
        if (request.method == 'GET' && additive) {
          return (400, {'error': 'invalid_argument'});
        }
        if (request.method == 'PUT') {
          return (200, _hostPolicy(revision: 4));
        }
        return (200, _hostPolicy());
      });
      await host.start();
      addTearDown(host.stop);

      final snapshot = await host.api.getPolicy('ai-1');
      expect(snapshot.policy.knowsAdditiveCapabilities, isFalse);
      expect(snapshot.policy.appReadConversationsEnabled, isFalse);
      // Exactly one opt-in attempt, then one plain v1 GET; nothing else.
      expect(host.requests, [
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
    },
  );

  test('a failed extended PUT is never retried or downgraded to v1', () async {
    final host = _PolicyHost((request) {
      if (request.method == 'PUT') {
        return (400, {'error': 'invalid_argument'});
      }
      return (200, _hostPolicy(additive: _additiveArmed));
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
    expect(puts, ['PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive']);
  });

  test('200 with only v1 keys is not an unsupported extended GET', () async {
    final host = _PolicyHost((request) => (200, _hostPolicy()));
    await host.start();
    addTearDown(host.stop);
    await expectLater(host.api.getPolicy('ai-1'), throwsFormatException);
    expect(host.requests, [
      'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
    ]);
  });

  test('extended PUT rejects a v1 response without retrying', () async {
    final host = _PolicyHost(
      (request) => request.method == 'GET'
          ? (200, _hostPolicy(additive: _additiveArmed))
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
      'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
      'PUT /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
    ]);
  });

  test('a non-400 GET failure surfaces without a v1 fallback', () async {
    final host = _PolicyHost((request) => (500, null));
    await host.start();
    addTearDown(host.stop);

    await expectLater(
      host.api.getPolicy('ai-1'),
      throwsA(isA<HostRequestException>()),
    );
    expect(host.requests, [
      'GET /api/v1/ai-profiles/ai-1/agent-policy?caps=additive',
    ]);
  });
}
