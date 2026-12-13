import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_history_backfill_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

class _Connection extends HostConnection {
  _Connection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<({String method, String path, Map<String, Object?>? body})> calls =
      [];
  Map<String, Object?> response = const {};

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method: method, path: path, body: body));
    return response;
  }
}

void main() {
  test('read uses the owner history backfill route and parses strictly', () async {
    final connection = _Connection();
    connection.response = {
      'configured': true,
      'consumed': false,
      'revision': 2,
      'rangeDays': 7,
      'maxMessages': 50,
      'maxBytes': 4096,
      'createdAt': '2026-12-14T00:00:00.000Z',
      'consumedAt': null,
      'targetMatches': true,
    };
    final api = OwnerHistoryBackfillApi(connection);
    final status = await api.read('ai-1');
    expect(status.configured, isTrue);
    expect(status.revision, 2);
    expect(status.rangeDays, 7);
    final call = connection.calls.single;
    expect(call.method, 'GET');
    expect(call.path, '/api/v1/ai-profiles/ai-1/owner-history-backfill');

    connection.response = {'configured': 'yes'};
    await expectLater(api.read('ai-1'), throwsFormatException);
  });

  test('estimate sends the bounded preview request', () async {
    final connection = _Connection();
    connection.response = {
      'messages': 4,
      'storedBytes': 800,
      'approxBytes': 600,
      'magnitude': 'small',
      'rangeDays': 7,
      'maxMessages': 50,
      'maxBytes': 4096,
    };
    final estimate = await OwnerHistoryBackfillApi(connection).estimate(
      'ai-1',
      rangeDays: 7,
      maxMessages: 50,
      maxBytes: 4096,
    );
    expect(estimate.messages, 4);
    expect(estimate.magnitude, 'small');
    final call = connection.calls.single;
    expect(call.method, 'POST');
    expect(call.body, {
      'action': 'estimate',
      'rangeDays': 7,
      'maxMessages': 50,
      'maxBytes': 4096,
    });
  });

  test('create carries CAS, confirmation and optional request key', () async {
    final connection = _Connection();
    connection.response = {
      'configured': true,
      'consumed': false,
      'revision': 1,
      'rangeDays': null,
      'maxMessages': 50,
      'maxBytes': 4096,
      'createdAt': '2026-12-14T00:00:00.000Z',
      'consumedAt': null,
      'targetMatches': true,
    };
    await OwnerHistoryBackfillApi(connection).create(
      'ai-1',
      expectedRevision: 0,
      rangeDays: null,
      maxMessages: 50,
      maxBytes: 4096,
      confirmAllHistory: true,
      requestKey: 'req-1',
    );
    expect(connection.calls.single.body, {
      'action': 'create',
      'expectedRevision': 0,
      'rangeDays': null,
      'maxMessages': 50,
      'maxBytes': 4096,
      'confirmAllHistory': true,
      'requestKey': 'req-1',
    });
  });

  test('consume and revoke are explicit CAS actions', () async {
    final connection = _Connection();
    connection.response = {
      'configured': true,
      'consumed': true,
      'revision': 2,
      'rangeDays': 7,
      'maxMessages': 50,
      'maxBytes': 4096,
      'createdAt': '2026-12-14T00:00:00.000Z',
      'consumedAt': '2026-12-14T00:01:00.000Z',
      'targetMatches': true,
    };
    final api = OwnerHistoryBackfillApi(connection);
    await api.consume('ai-1', expectedRevision: 1);
    expect(connection.calls.single.body, {
      'action': 'consume',
      'expectedRevision': 1,
    });
    connection.response = {'revoked': true};
    await api.revoke('ai-1', expectedRevision: 2);
    expect(connection.calls.last.body, {
      'action': 'revoke',
      'expectedRevision': 2,
    });
  });

  test('socket failures become unavailable host errors', () async {
    final connection = _ThrowingConnection();
    await expectLater(
      OwnerHistoryBackfillApi(connection).read('ai-1'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
  });
}

class _ThrowingConnection extends HostConnection {
  _ThrowingConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => throw const SocketException('offline');
}
