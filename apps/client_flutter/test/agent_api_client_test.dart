import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _hostPolicy({int revision = 3, bool enabled = true}) => {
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
  'capabilities': const {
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
}
