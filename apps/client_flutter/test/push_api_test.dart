import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/push_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// R3/N2 push HTTP adapter: exact routes/methods, bearer auth, strict bounded
/// parsing of every response and host-error classification.
void main() {
  late HttpServer server;
  late HostConnection connection;
  late PushApi api;
  late List<Map<String, Object?>> requests;
  late Future<void> Function(HttpRequest request) handler;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = PushApi(connection);
    requests = [];
    handler = (request) async {};
    server.listen((request) async {
      final text = await utf8.decoder.bind(request).join();
      requests.add({
        'method': request.method,
        'path': request.uri.path,
        'auth': request.headers.value(HttpHeaders.authorizationHeader),
        if (text.isNotEmpty) 'body': jsonDecode(text),
      });
      await handler(request);
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  Future<void> reply(HttpRequest request, Object? body, {int status = 200}) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Map<String, Object?> bindingJson({
    String accountId = 'alice',
    String deviceId = 'phone',
    String provider = 'fcm',
    int generation = 3,
    String state = 'active',
  }) => {
    'accountId': accountId,
    'deviceId': deviceId,
    'provider': provider,
    'generation': generation,
    'state': state,
    'platform': 'android',
    'appVersion': '1.2.3',
    'registeredAt': '2026-12-21T00:00:00.000Z',
    'updatedAt': '2026-12-21T00:00:00.000Z',
  };

  Map<String, Object?> timelineJson({
    String deliveryId = 'pd_12345678',
    String intentKey = 'msg:alice:conv-1:3',
    String state = 'received',
    Object? hintedAt = '2026-12-21T00:01:00.000Z',
    Object? receivedAt = '2026-12-21T00:02:00.000Z',
  }) => {
    'deliveryId': deliveryId,
    'intentKey': intentKey,
    'revision': 0,
    'channel': 'normal',
    'operation': 'message',
    'provider': 'fcm',
    'state': state,
    'conversationId': 'conv-1',
    'messageId': 'm-3',
    'seq': 3,
    'attempts': 1,
    'acceptedAt': '2026-12-21T00:00:30.000Z',
    'hintReceivedAt': hintedAt,
    'receivedAt': receivedAt,
    'displayedAt': null,
    'readAt': null,
    'cancelledAt': null,
    'createdAt': '2026-12-21T00:00:00.000Z',
    'updatedAt': '2026-12-21T00:02:00.000Z',
  };

  test('registerDevice PUTs the strict registration body and parses binding', () async {
    handler = (request) async => reply(request, {'binding': bindingJson()});
    final binding = await api.registerDevice(
      const PushDeviceRegistration(
        provider: PushProviderKind.fcm,
        token: 'vendor-token-1',
        platform: 'android',
        appVersion: '1.2.3',
      ),
    );
    expect(binding.accountId, 'alice');
    expect(binding.deviceId, 'phone');
    expect(binding.provider, 'fcm');
    expect(binding.generation, 3);
    expect(binding.isActive, isTrue);
    expect(requests.single['method'], 'PUT');
    expect(requests.single['path'], Routes.pushDeviceCurrent);
    expect(requests.single['auth'], 'Bearer access-token');
    expect(requests.single['body'], {
      'provider': 'fcm',
      'token': 'vendor-token-1',
      'platform': 'android',
      'appVersion': '1.2.3',
    });
  });

  test('registerDevice rejects a malformed or non-active binding response', () async {
    for (final response in <Object?>[
      {'binding': bindingJson(state: 'unregistered')},
      {'binding': bindingJson(generation: -1)},
      {'binding': bindingJson()..['title'] = 'content'},
      {'binding': bindingJson()..remove('deviceId')},
      {'binding': null},
      {'binding': bindingJson(), 'extra': true},
      {'binding': 'not-a-map'},
    ]) {
      handler = (request) async => reply(request, response);
      await expectLater(
        api.registerDevice(
          const PushDeviceRegistration(
            provider: PushProviderKind.fcm,
            token: 'vendor-token-1',
          ),
        ),
        throwsFormatException,
        reason: 'response $response must be rejected',
      );
    }
  });

  test('registerDevice maps host statuses and network failures', () async {
    handler = (request) async => reply(request, {'error': 'not_found'}, status: 404);
    await expectLater(
      api.registerDevice(
        const PushDeviceRegistration(
          provider: PushProviderKind.huawei,
          token: 'vendor-token-2',
        ),
      ),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.notFound,
        ),
      ),
    );
    handler = (request) async => reply(request, {'error': 'unavailable'}, status: 503);
    await expectLater(
      api.registerDevice(
        const PushDeviceRegistration(
          provider: PushProviderKind.fcm,
          token: 'vendor-token-1',
        ),
      ),
      throwsA(isA<HostRequestException>()),
    );
  });

  test('unregisterDevice DELETEs and accepts null or an unregistered binding', () async {
    handler = (request) async => reply(request, {'binding': null});
    expect(await api.unregisterDevice(), isNull);
    expect(requests.last['method'], 'DELETE');
    expect(requests.last['path'], Routes.pushDeviceCurrent);

    handler = (request) async => reply(request, {
      'binding': {
        'accountId': 'alice',
        'deviceId': 'phone',
        'provider': 'fcm',
        'generation': 3,
        'state': 'unregistered',
        'invalidatedAt': '2026-12-21T00:05:00.000Z',
      },
    });
    final unregistered = await api.unregisterDevice();
    expect(unregistered, isNotNull);
    expect(unregistered!.state, 'unregistered');
    expect(unregistered.invalidatedAt, '2026-12-21T00:05:00.000Z');
    expect(unregistered.isActive, isFalse);

    handler = (request) async => reply(request, {'binding': {'state': 'active'}});
    await expectLater(api.unregisterDevice(), throwsFormatException);
  });

  test('submitReceipts POSTs both reference shapes and parses per-item results', () async {
    handler = (request) async => reply(request, {
      'results': [
        {
          'index': 0,
          'status': 'recorded',
          'deliveryId': 'pd_12345678',
          'kind': 'hint',
          'state': 'accepted',
        },
        {
          'index': 1,
          'status': 'duplicate',
          'deliveryId': 'pd_87654321',
          'kind': 'received',
          'state': 'received',
        },
        {
          'index': 2,
          'status': 'rejected',
          'deliveryId': null,
          'kind': 'displayed',
          'state': 'displayed',
        },
      ],
    });
    final occurredAt = DateTime.utc(2026, 12, 21, 0, 1);
    final results = await api.submitReceipts([
      PushReceiptFact(
        kind: PushReceiptKind.hint,
        occurredAt: occurredAt,
        deliveryId: 'pd_12345678',
      ),
      PushReceiptFact(
        kind: PushReceiptKind.received,
        occurredAt: occurredAt,
        intentKey: 'msg:alice:conv-1:3',
        revision: 0,
        conversationId: 'conv-1',
        messageId: 'm-3',
        seq: 3,
      ),
      PushReceiptFact(
        kind: PushReceiptKind.displayed,
        occurredAt: occurredAt,
        intentKey: 'msg:alice:conv-1:3',
        revision: 1,
        conversationId: 'conv-1',
        messageId: 'm-3',
        seq: 3,
      ),
    ]);
    expect(results.map((result) => result.index), [0, 1, 2]);
    expect(results[0].status, PushReceiptResultStatus.recorded);
    expect(results[0].deliveryId, 'pd_12345678');
    expect(results[0].kind, PushReceiptKind.hint);
    expect(results[0].state, PushDeliveryState.accepted);
    expect(results[1].status, PushReceiptResultStatus.duplicate);
    expect(results[2].status, PushReceiptResultStatus.rejected);
    expect(results[2].deliveryId, isNull);

    final sent = requests.single;
    expect(sent['method'], 'POST');
    expect(sent['path'], Routes.pushReceipts);
    final receipts = (sent['body']! as Map)['receipts'] as List;
    expect(receipts, hasLength(3));
    expect(receipts[0], {
      'kind': 'hint',
      'occurredAt': '2026-12-21T00:01:00.000Z',
      'deliveryId': 'pd_12345678',
    });
    expect(receipts[1], {
      'kind': 'received',
      'occurredAt': '2026-12-21T00:01:00.000Z',
      'intentKey': 'msg:alice:conv-1:3',
      'revision': 0,
      'conversationId': 'conv-1',
      'messageId': 'm-3',
      'seq': 3,
    });
  });

  test('submitReceipts bounds the batch and rejects malformed results', () async {
    final fact = PushReceiptFact(
      kind: PushReceiptKind.hint,
      occurredAt: DateTime.utc(2026, 12, 21),
      deliveryId: 'pd_12345678',
    );
    await expectLater(api.submitReceipts(const []), throwsFormatException);
    await expectLater(
      api.submitReceipts(List<PushReceiptFact>.filled(pushMaxReceiptBatch + 1, fact)),
      throwsFormatException,
    );
    expect(requests, isEmpty, reason: 'invalid batches never reach the host');

    handler = (request) async => reply(request, {
      'results': [
        {'index': 0, 'status': 'recorded', 'deliveryId': 'pd_12345678'},
        // index 1 is missing: the response does not cover the batch.
      ],
    });
    await expectLater(api.submitReceipts([fact, fact]), throwsFormatException);

    for (final bad in <Object?>[
      [
        {'index': 1, 'status': 'recorded'},
        {'index': 1, 'status': 'recorded'},
      ],
      [
        {'index': 0, 'status': 'ok'},
        {'index': 1, 'status': 'recorded'},
      ],
      [
        {'index': 0, 'status': 'recorded', 'deliveryId': 'bad ref'},
        {'index': 1, 'status': 'recorded'},
      ],
      [
        {'index': 0, 'status': 'recorded', 'kind': 'content'},
        {'index': 1, 'status': 'recorded'},
      ],
      [
        {'index': 2, 'status': 'recorded'},
        {'index': 1, 'status': 'recorded'},
      ],
    ]) {
      handler = (request) async => reply(request, {'results': bad});
      await expectLater(
        api.submitReceipts([fact, fact]),
        throwsFormatException,
        reason: 'results $bad must be rejected',
      );
    }

    handler = (request) async => reply(request, {'error': 'invalid_argument'}, status: 400);
    await expectLater(
      api.submitReceipts([fact]),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.invalidArgument,
        ),
      ),
    );
  });

  test('getDelivery parses the timeline strictly and maps 404 to null', () async {
    handler = (request) async => reply(request, timelineJson());
    final timeline = await api.getDelivery('pd_12345678');
    expect(timeline, isNotNull);
    expect(timeline!.deliveryId, 'pd_12345678');
    expect(timeline.intentKey, 'msg:alice:conv-1:3');
    expect(timeline.state, PushDeliveryState.received);
    expect(timeline.acceptedAt, DateTime.utc(2026, 12, 21, 0, 0, 30).millisecondsSinceEpoch);
    expect(timeline.hintReceivedAt, DateTime.utc(2026, 12, 21, 0, 1).millisecondsSinceEpoch);
    expect(timeline.receivedAt, DateTime.utc(2026, 12, 21, 0, 2).millisecondsSinceEpoch);
    expect(timeline.displayedAt, isNull);
    expect(timeline.lastError, isNull);
    expect(requests.single['method'], 'GET');
    expect(requests.single['path'], '/api/v1/push/deliveries/pd_12345678');
    expect(requests.single['auth'], 'Bearer access-token');

    handler = (request) async => reply(request, {'error': 'not_found'}, status: 404);
    expect(await api.getDelivery('pd_87654321'), isNull);

    await expectLater(api.getDelivery('bad ref'), throwsFormatException);
    expect(requests, hasLength(2), reason: 'an invalid ref never leaves the device');

    for (final bad in <Object?>[
      timelineJson()..['body'] = 'secret',
      timelineJson()..remove('deliveryId'),
      timelineJson()..['state'] = 'unknown_state',
      timelineJson()..['channel'] = 'call',
      timelineJson()..['revision'] = -1,
      timelineJson()..['receivedAt'] = 'not-a-date',
      timelineJson()..['seq'] = '3',
    ]) {
      handler = (request) async => reply(request, bad);
      await expectLater(
        api.getDelivery('pd_12345678'),
        throwsFormatException,
        reason: 'timeline $bad must be rejected',
      );
    }
  });

  test('an expired access token is renewed once for push routes', () async {
    var renewals = 0;
    final renewed = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'expired-token',
      onUnauthorized: () async {
        renewals++;
        return true;
      },
    );
    addTearDown(renewed.close);
    var calls = 0;
    handler = (request) async {
      calls++;
      if (calls == 1) {
        return reply(request, {'error': 'unauthenticated'}, status: 401);
      }
      return reply(request, {'binding': bindingJson(generation: 4)});
    };
    final binding = await PushApi(renewed).registerDevice(
      const PushDeviceRegistration(
        provider: PushProviderKind.fcm,
        token: 'vendor-token-1',
      ),
    );
    expect(renewals, 1);
    expect(binding.generation, 4);
    expect(requests.map((request) => request['auth']), [
      'Bearer expired-token',
      'Bearer expired-token',
    ], reason: 'the caller re-supplies the renewed token through onUnauthorized');
  });
}
