import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/skipped_messages_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _ai = 'profile-a';
const _path = '/api/v1/ai-profiles/profile-a/skipped-messages';

Map<String, Object?> row({
  Object? id = 1,
  String at = '2026-11-30T02:00:00.000Z',
  String conversationId = 'conversation-1',
  String senderAccountId = 'account-1',
  String reason = '这条像刷屏',
  String policy = 'judge',
}) => {
  'id': id,
  'at': at,
  'conversationId': conversationId,
  'senderAccountId': senderAccountId,
  'reason': reason,
  'policy': policy,
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://skipped.invalid'), 'synthetic');

  final calls = <(String method, String path, Map<String, String>? query)>[];
  Map<String, Object?> response = {'items': [], 'total': 0};
  int status = 200;

  Never _throwHttp(int code) => throw HostRequestException(
    Failure(
      switch (code) {
        400 => FailureCode.invalidArgument,
        401 => FailureCode.unauthenticated,
        403 => FailureCode.forbidden,
        404 => FailureCode.notFound,
        409 => FailureCode.conflict,
        _ => FailureCode.unavailable,
      },
      'synthetic',
    ),
  );

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path, query));
    expect(retryAuthentication, isFalse);
    if (status != 200) _throwHttp(status);
    return response;
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    calls.add(('GET', path, query));
    if (status != 200) _throwHttp(status);
    return response;
  }
}

void main() {
  late _FakeConnection host;
  late SkippedMessagesApi api;
  setUp(() {
    host = _FakeConnection();
    api = SkippedMessagesApi(host);
  });
  tearDown(() async {
    await host.close();
  });

  test('lists bounded skipped records from the profile route', () async {
    host.response = {
      'items': [
        row(),
        row(id: 'message-2', reason: '', policy: 'always'),
      ],
      'total': 2,
    };
    final result = await api.read(_ai, limit: 25);
    expect(result, isA<SkippedMessagesLoaded>());
    final page = (result as SkippedMessagesLoaded).page;
    expect(page.total, 2);
    expect(page.items.first.id, '1');
    expect(page.items.first.at.toIso8601String(), '2026-11-30T02:00:00.000Z');
    expect(page.items.first.reason, '这条像刷屏');
    expect(page.items.last.id, 'message-2');
    expect(host.calls.single.$1, 'GET');
    expect(host.calls.single.$2, _path);
    expect(host.calls.single.$3, {'limit': '25'});
  });

  test('rejects malformed pages and rows without leaking content', () async {
    for (final invalid in <Map<String, Object?>>[
      {'items': [], 'total': 0}..remove('total'),
      {'items': [], 'total': -1},
      {'items': [], 'total': 3, 'extra': true},
      {'items': 'no', 'total': 0},
      {
        'items': [row()..remove('reason')],
        'total': 1,
      },
      {
        'items': [row(at: '2026-11-99T00:00:00.000Z')],
        'total': 1,
      },
      {
        'items': [row(policy: 'maybe')],
        'total': 1,
      },
      {
        'items': [row(id: 0)],
        'total': 1,
      },
      {
        'items': [row(), row()],
        'total': 1,
      },
    ]) {
      host.response = invalid;
      final result = await api.read(_ai);
      expect(result, isA<SkippedMessagesUnavailable>());
      expect(
        (result as SkippedMessagesUnavailable).problem,
        SkippedMessagesProblem.malformed,
      );
    }
  });

  test('limit outside 1..100 is refused before any request', () async {
    expect(await api.read(_ai, limit: 0), isA<SkippedMessagesUnavailable>());
    expect(await api.read(_ai, limit: 101), isA<SkippedMessagesUnavailable>());
    expect(host.calls, isEmpty);
  });

  test('clear sends DELETE and validates the cleared count', () async {
    host.response = {'cleared': 4};
    final result = await api.clear(_ai);
    expect(result, isA<SkippedMessagesCleared>());
    expect((result as SkippedMessagesCleared).cleared, 4);
    expect(host.calls.single.$1, 'DELETE');
    expect(host.calls.single.$2, _path);
  });

  test('clear rejects malformed receipts and maps conflicts', () async {
    for (final invalid in [
      {'cleared': -1},
      {'cleared': '4'},
      {'cleared': 4, 'extra': true},
    ]) {
      host.response = invalid;
      expect(await api.clear(_ai), isA<SkippedMessagesUnavailable>());
    }
    host.status = 409;
    final result = await api.clear(_ai);
    expect(
      (result as SkippedMessagesUnavailable).problem,
      SkippedMessagesProblem.conflict,
    );
  });
}
