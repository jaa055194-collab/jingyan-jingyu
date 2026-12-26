import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late AgentApiClient api;
  final requests = <String>[];
  Object? responseBody;

  setUp(() async {
    requests.clear();
    responseBody = {
      'runId': 'run-1',
      'status': 'running',
      'lastSeq': 7,
      'queuePosition': 2,
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = AgentApiClient(connection);
    server.listen((request) async {
      requests.add('${request.method} ${request.uri}');
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(responseBody));
      await request.response.close();
    });
  });

  tearDown(() async {
    connection.client.close(force: true);
    await server.close(force: true);
  });

  test(
    'reads one retained run through GET without opening an event stream',
    () async {
      final state = await api.getRun('run-1');

      expect(state.runId, 'run-1');
      expect(state.status, AgentRunStatus.running);
      expect(state.lastSeq, 7);
      expect(state.queuePosition, 2);
      expect(requests, ['GET /api/v1/agent-runs/run-1']);
    },
  );

  test('rejects a detail response for another run', () async {
    responseBody = {'runId': 'run-2', 'status': 'completed', 'lastSeq': 8};

    await expectLater(api.getRun('run-1'), throwsFormatException);
    expect(requests, ['GET /api/v1/agent-runs/run-1']);
  });

  test('rejects an invalid run id before any request', () async {
    await expectLater(api.getRun('../run-1'), throwsFormatException);
    expect(requests, isEmpty);
  });
}
