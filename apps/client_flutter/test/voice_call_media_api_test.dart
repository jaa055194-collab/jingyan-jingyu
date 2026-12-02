import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_call_media_api.dart';
import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

void main() {
  late HttpServer server;
  late HostConnection connection;
  late VoiceCallMediaApi api;
  late List<(String, String, Map<String, Object?>?)> requests;
  Object? responseBody;
  late int status;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = VoiceCallMediaApi(connection);
    requests = [];
    responseBody = null;
    status = 200;
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.path,
        raw.isEmpty ? null : jsonDecode(raw) as Map<String, Object?>,
      ));
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      if (responseBody != null) {
        request.response.write(jsonEncode(responseBody));
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  Map<String, Object?> callJson({
    String callId = 'call-1',
    String state = 'ringing',
    bool withOptional = true,
  }) => {
    'callId': callId,
    'aiId': 'ai-1',
    'peerAccountId': 'acct-1',
    'state': state,
    'startedAt': '2026-03-01T12:00:00Z',
    if (withOptional) ...{
      'answeredAt': '2026-03-01T12:00:05Z',
      'endedAt': '2026-03-01T12:05:00Z',
    },
  };

  Map<String, Object?> interruptionJson() => {
    'llmCancelled': true,
    'ttsQueueEmpty': true,
    'playbackStopped': true,
    'truncated': true,
    'marker': '中途被打断',
  };

  test('creates a call with exact path, body and strict snapshot', () async {
    responseBody = callJson();
    final snapshot = await api.createCall(callId: 'call-1', aiId: 'ai-1');
    expect(snapshot.callId, 'call-1');
    expect(snapshot.aiId, 'ai-1');
    expect(snapshot.peerAccountId, 'acct-1');
    expect(snapshot.state, VoiceCallState.ringing);
    expect(snapshot.startedAt, DateTime.utc(2026, 3, 1, 12));
    final (method, path, body) = requests.single;
    expect(method, 'POST');
    expect(path, Routes.voiceCalls);
    expect(body, {'callId': 'call-1', 'aiId': 'ai-1'});
  });

  test('reads, answers and ends the same call with exact routes', () async {
    responseBody = callJson(state: 'active', withOptional: false);
    final read = await api.readCall('call-1');
    expect(read.state, VoiceCallState.active);
    expect(read.answeredAt, isNull);

    responseBody = callJson(state: 'active');
    final answered = await api.answerCall('call-1');
    expect(answered.state, VoiceCallState.active);
    expect(answered.answeredAt, DateTime.utc(2026, 3, 1, 12, 0, 5));

    responseBody = callJson(state: 'ended');
    final ended = await api.endCall('call-1');
    expect(ended.state, VoiceCallState.ended);

    expect(requests, hasLength(3));
    expect(requests[0].$1, 'GET');
    expect(
      requests[0].$2,
      Routes.voiceCall.replaceAll('{callId}', 'call-1'),
    );
    expect(requests[1].$1, 'POST');
    expect(
      requests[1].$2,
      Routes.voiceCallAnswer.replaceAll('{callId}', 'call-1'),
    );
    expect(requests[1].$3, isNull);
    expect(requests[2].$1, 'POST');
    expect(
      requests[2].$2,
      Routes.voiceCallEnd.replaceAll('{callId}', 'call-1'),
    );
  });

  test('interrupt response is strict and cleans up', () async {
    responseBody = interruptionJson();
    final outcome = await api.interruptCall('call-1');
    expect(outcome.clean, isTrue);
    expect(outcome.truncated, isTrue);
    expect(outcome.marker, '中途被打断');
    expect(
      requests.single.$2,
      Routes.voiceCallInterrupt.replaceAll('{callId}', 'call-1'),
    );
  });

  test('rejects malformed snapshots and interruption payloads', () async {
    final callPayloads = <Object?>[
      {...callJson(), 'state': 'unknown-state'},
      {...callJson(), 'transcript': 'secret-speech'},
      {...callJson(), 'callId': 'bad id!'},
      {...callJson(), 'startedAt': 'not-a-time'},
      {'aiId': 'ai-1', 'peerAccountId': 'a', 'state': 'active'},
    ];
    for (final payload in callPayloads) {
      responseBody = payload;
      await expectLater(api.readCall('call-1'), throwsFormatException);
    }
    final interruptPayloads = <Object?>[
      {...interruptionJson(), 'marker': ''},
      {...interruptionJson(), 'extra': true},
      {...interruptionJson(), 'llmCancelled': 'yes'},
      {'llmCancelled': true},
    ];
    for (final payload in interruptPayloads) {
      responseBody = payload;
      await expectLater(api.interruptCall('call-1'), throwsFormatException);
    }
  });

  test('invalid identifiers are rejected before any request', () async {
    await expectLater(
      api.createCall(callId: 'bad id!', aiId: 'ai-1'),
      throwsFormatException,
    );
    await expectLater(
      api.createCall(callId: 'call-1', aiId: 'bad ai!'),
      throwsFormatException,
    );
    await expectLater(api.readCall(''), throwsFormatException);
    await expectLater(api.answerCall('a/b'), throwsFormatException);
    await expectLater(api.endCall('.'), throwsFormatException);
    await expectLater(api.interruptCall('x' * 65), throwsFormatException);
    expect(requests, isEmpty);
  });

  test('inherited 401 renewal replays at most once', () async {
    final renewServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var calls = 0;
    renewServer.listen((request) async {
      await request.drain<void>();
      calls++;
      request.response.statusCode = calls == 1 ? 401 : 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        calls == 1 ? '{"error":"unauthenticated"}' : jsonEncode(callJson()),
      );
      await request.response.close();
    });
    var renewals = 0;
    final renewed = HostConnection(
      Uri.parse('http://127.0.0.1:${renewServer.port}'),
      'stale',
      onUnauthorized: () async {
        renewals++;
        return true;
      },
    );
    try {
      final snapshot = await VoiceCallMediaApi(renewed).readCall('call-1');
      expect(snapshot.callId, 'call-1');
      expect(calls, 2);
      expect(renewals, 1);
    } finally {
      await renewed.close();
      await renewServer.close(force: true);
    }
  });

  test('host failure codes stay structured', () async {
    status = 404;
    responseBody = {'error': 'not_found'};
    await expectLater(
      api.readCall('call-1'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.notFound,
        ),
      ),
    );
  });

  test('offline host maps to unavailable instead of a fake call', () async {
    final dead = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = dead.port;
    await dead.close(force: true);
    final offline = HostConnection(
      Uri.parse('http://127.0.0.1:$port'),
      'fixture',
    );
    try {
      await expectLater(
        VoiceCallMediaApi(offline).readCall('call-1'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.unavailable,
          ),
        ),
      );
    } finally {
      await offline.close();
    }
  });

  test('durationUntil is honest for ringing, active and ended calls', () {
    final ringing = VoiceCallSnapshot.fromJson(callJson(withOptional: false));
    expect(
      ringing.durationUntil(DateTime.utc(2026, 3, 1, 12, 0, 30)),
      const Duration(seconds: 30),
    );
    final active = VoiceCallSnapshot.fromJson({
      ...callJson(withOptional: false),
      'answeredAt': '2026-03-01T12:00:05Z',
    });
    expect(
      active.durationUntil(DateTime.utc(2026, 3, 1, 12, 1, 5)).inSeconds,
      60,
    );
    final ended = VoiceCallSnapshot.fromJson(callJson(state: 'ended'));
    expect(
      ended.durationUntil(DateTime.utc(2026, 3, 2)),
      const Duration(minutes: 4, seconds: 55),
    );
  });

  test('VoiceCallHostClient binds REST and the realtime endpoint', () async {
    responseBody = callJson();
    final host = VoiceCallHostClient(
      connection: connection,
      baseUri: connection.base,
      token: () => 'token-2',
    );
    final created = await host.createCall(callId: 'call-1', aiId: 'ai-1');
    expect(created.callId, 'call-1');
    final stream = host.openStream('call-1');
    expect(stream, isA<VoiceCallStream>());
    final ws = stream as VoiceCallStream;
    expect(ws.endpointUri.scheme, 'ws');
    expect(
      ws.endpointUri.path,
      Routes.voiceCallStream.replaceAll('{callId}', 'call-1'),
    );
    expect(ws.token, 'token-2');
  });
}
