import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Transport double for the two failure modes a loopback server cannot produce
/// deterministically (connection refused / read timeout).
class _ThrowingConnection extends HostConnection {
  _ThrowingConnection(this.error) : super(Uri.parse('http://fixture.invalid'), 'x');

  final Object error;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => throw error;
}

void main() {
  late HttpServer server;
  late HostConnection connection;
  late SearchApi api;
  late List<(String, String, Map<String, List<String>>)> requests;
  Object? responseBody;
  late int status;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = SearchApi(connection);
    requests = [];
    responseBody = null;
    status = 200;
    server.listen((request) async {
      await request.drain<void>();
      requests.add((
        request.method,
        request.uri.path,
        request.uri.queryParametersAll,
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

  Map<String, Object?> hit({
    String conversationId = 'conv-1',
    String messageId = 'msg-1',
    int seq = 12,
    String senderId = 'acc-2',
    String kind = 'text',
    Map<String, Object?> body = const {'text': '项目代号鲸落'},
    String sentAt = '2026-11-14T09:00:00.000Z',
    String mode = 'blind',
  }) => {
    'conversationId': conversationId,
    'messageId': messageId,
    'seq': seq,
    'senderId': senderId,
    'kind': kind,
    'body': body,
    'sentAt': sentAt,
    'mode': mode,
  };

  List<SearchHit> loaded(SearchOutcome outcome) {
    expect(outcome, isA<SearchLoaded>());
    return (outcome as SearchLoaded).hits;
  }

  test('builds the exact GET query and parses every hit field', () async {
    responseBody = {
      'hits': [
        hit(),
        hit(
          conversationId: 'conv-2',
          messageId: 'msg-2',
          seq: 3,
          senderId: 'acc-9',
          kind: 'image',
          body: const {'attachmentId': 'att-1'},
          sentAt: '2026-11-15T00:30:00.000Z',
          mode: 'scan',
        ),
      ],
    };
    final outcome = await api.searchMessages(
      '  鲸落  ',
      senderId: 'acc-2',
      kind: MessageKind.text,
      from: DateTime.utc(2026, 11, 1),
      to: DateTime.utc(2026, 11, 30, 23, 59),
      limit: 10,
    );
    final hits = loaded(outcome);
    expect(hits, hasLength(2));
    expect(hits.first.conversationId, 'conv-1');
    expect(hits.first.messageId, 'msg-1');
    expect(hits.first.seq, 12);
    expect(hits.first.senderId, 'acc-2');
    expect(hits.first.kind, MessageKind.text);
    expect(hits.first.body, {'text': '项目代号鲸落'});
    expect(hits.first.sentAt, DateTime.utc(2026, 11, 14, 9));
    expect(hits.first.sentAt.isUtc, isTrue);
    expect(hits.first.mode, SearchHitMode.blind);
    expect(hits.last.mode, SearchHitMode.scan);

    final (method, path, query) = requests.single;
    expect(method, 'GET');
    expect(path, Routes.search);
    // The trimmed query is what leaves the client; no local re-search happens.
    expect(query['q'], ['鲸落']);
    expect(query['type'], ['message']);
    expect(query['limit'], ['10']);
    expect(query['senderId'], ['acc-2']);
    expect(query['kind'], ['text']);
    expect(query['from'], [DateTime.utc(2026, 11, 1).toIso8601String()]);
    expect(query['to'], [DateTime.utc(2026, 11, 30, 23, 59).toIso8601String()]);
  });

  test('defaults to limit 50 and omits every optional filter', () async {
    responseBody = const {'hits': <Object?>[]};
    final hits = loaded(await api.searchMessages('x'));
    expect(hits, isEmpty);
    expect(requests.single.$3, {
      'q': ['x'],
      'type': ['message'],
      'limit': ['50'],
    });
  });

  test('empty hits is loaded, never an invented match or mode claim', () async {
    responseBody = const {'hits': <Object?>[]};
    final outcome = await api.searchMessages('nothing-matches');
    expect(outcome, isA<SearchLoaded>());
    expect((outcome as SearchLoaded).hits, isEmpty);
  });

  test('rejects invalid request parameters before any transport call', () async {
    for (final call in <Future<SearchOutcome> Function()>[
      () => api.searchMessages(''),
      () => api.searchMessages('   '),
      () => api.searchMessages('x' * 201),
      () => api.searchMessages('x', limit: 0),
      () => api.searchMessages('x', limit: 101),
      () => api.searchMessages('x', senderId: 'bad id!'),
      () => api.searchMessages('x', type: 'favorite'),
      () => api.searchMessages('x', type: 'file'),
    ]) {
      await expectLater(call(), throwsFormatException);
    }
    expect(requests, isEmpty);
  });

  test('maps 401 and 403 to unauthenticated, not to an empty result', () async {
    for (final code in [401, 403]) {
      status = code;
      responseBody = {
        'error': code == 401 ? 'unauthenticated' : 'forbidden',
      };
      expect(
        await api.searchMessages('x'),
        isA<SearchUnauthenticated>(),
        reason: '$code',
      );
    }
    expect(requests, hasLength(2));
  });

  test('maps server failures and transport errors to unavailable', () async {
    for (final code in [429, 500, 503]) {
      status = code;
      responseBody = const {'error': 'internal'};
      expect(
        await api.searchMessages('x'),
        isA<SearchUnavailable>(),
        reason: '$code',
      );
    }
    // A 400 is an actionable input rejection, not an outage.
    status = 400;
    responseBody = const {'error': 'invalid_argument'};
    expect(await api.searchMessages('x'), isA<SearchInvalidArgument>());
    expect(
      await SearchApi(
        _ThrowingConnection(const SocketException('refused')),
      ).searchMessages('x'),
      isA<SearchUnavailable>(),
    );
    expect(
      await SearchApi(
        _ThrowingConnection(TimeoutException('slow')),
      ).searchMessages('x'),
      isA<SearchUnavailable>(),
    );
    expect(
      await SearchApi(
        _ThrowingConnection(const HttpException('broken')),
      ).searchMessages('x'),
      isA<SearchUnavailable>(),
    );
  });

  test('malformed payloads are reported as malformed, never partially used', () async {
    final payloads = <Object?>[
      {'hits': <Object?>[], 'mode': 'blind'}, // unknown top-level key
      {'hits': 'nope'},
      {'hits': [hit(), 'nope']},
      {'hits': [{...hit(), 'score': 0.9}]}, // unknown hit key
      {'hits': [{...hit()}..remove('sentAt')]}, // missing field
      {'hits': [{...hit(), 'conversationId': 7}]}, // non-string id
      {'hits': [{...hit(), 'conversationId': 'bad id!'}]}, // malformed id
      {'hits': [{...hit(), 'messageId': ''}]},
      {'hits': [{...hit(), 'senderId': null}]},
      {'hits': [{...hit(), 'seq': '12'}]},
      {'hits': [{...hit(), 'seq': 0}]},
      {'hits': [{...hit(), 'kind': 'nope'}]},
      {'hits': [{...hit(), 'kind': 'TEXT'}]},
      {'hits': [{...hit(), 'body': 'text'}]},
      {'hits': [{...hit(), 'body': null}]},
      {'hits': [{...hit(), 'sentAt': 'not-a-date'}]},
      {'hits': [{...hit(), 'sentAt': '2026-11-14T09:00:00'}]}, // not UTC
      {'hits': [{...hit(), 'sentAt': 1700000000}]},
      {'hits': [{...hit(), 'mode': 'fuzzy'}]},
      {'hits': [{...hit(), 'mode': null}]},
      <Object?>[], // envelope is not an object
      'nope',
    ];
    for (final payload in payloads) {
      responseBody = payload;
      final outcome = await api.searchMessages('x');
      expect(outcome, isA<SearchMalformed>(), reason: '$payload');
      expect(outcome.toString(), isNot(contains('项目代号鲸落')));
    }
  });

  // --- P2-03/P2-04: paged search and legacy-host compatibility -------------

  /// A loopback search host whose answer depends on the request's query
  /// parameters, for the retry/fallback paths the shared server above cannot
  /// express.
  Future<(HostConnection, List<Map<String, List<String>>>)> pagedServer(
    Future<void> Function(HttpRequest request, Map<String, List<String>> query)
    answer,
  ) async {
    final paged = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <Map<String, List<String>>>[];
    paged.listen((request) async {
      await request.drain<void>();
      final query = request.uri.queryParametersAll;
      seen.add(query);
      request.response.headers.contentType = ContentType.json;
      await answer(request, query);
      await request.response.close();
    });
    final client = HostConnection(
      Uri.parse('http://127.0.0.1:${paged.port}'),
      'fixture',
    );
    addTearDown(() async {
      await client.close();
      await paged.close(force: true);
    });
    return (client, seen);
  }

  test('paged request sends paged=1 and parses hasMore/nextCursor', () async {
    responseBody = {
      'hits': [hit()],
      'hasMore': true,
      'nextCursor': 'cursor-page-2',
    };
    final first = await api.searchMessages('鲸落', limit: 3, paged: true);
    expect(first, isA<SearchLoaded>());
    final loadedFirst = first as SearchLoaded;
    expect(loadedFirst.hits.single.messageId, 'msg-1');
    expect(loadedFirst.hasMore, isTrue);
    expect(loadedFirst.nextCursor, 'cursor-page-2');
    expect(requests.single.$3, {
      'q': ['鲸落'],
      'type': ['message'],
      'limit': ['3'],
      'paged': ['1'],
    });

    responseBody = {
      'hits': [hit(messageId: 'msg-2', seq: 2)],
      'hasMore': false,
    };
    final second = await api.searchMessages(
      '鲸落',
      limit: 3,
      paged: true,
      cursor: 'cursor-page-2',
    );
    expect(second, isA<SearchLoaded>());
    final loadedSecond = second as SearchLoaded;
    expect(loadedSecond.hits.single.messageId, 'msg-2');
    expect(loadedSecond.hasMore, isFalse);
    expect(loadedSecond.nextCursor, isNull);
    expect(requests.last.$3, {
      'q': ['鲸落'],
      'type': ['message'],
      'limit': ['3'],
      'paged': ['1'],
      'cursor': ['cursor-page-2'],
    });
  });

  test('non-paged requests keep the legacy request and strict {hits} envelope', () async {
    responseBody = {
      'hits': [hit()],
      'hasMore': false,
    };
    expect(await api.searchMessages('x'), isA<SearchMalformed>());
    responseBody = {
      'hits': [hit()],
    };
    final outcome = await api.searchMessages('x');
    expect(outcome, isA<SearchLoaded>());
    final loaded = outcome as SearchLoaded;
    expect(loaded.hasMore, isFalse);
    expect(loaded.nextCursor, isNull);
    expect(requests, hasLength(2));
    expect(requests.every((request) => !request.$3.containsKey('paged')), isTrue);
    expect(requests.last.$3, {
      'q': ['x'],
      'type': ['message'],
      'limit': ['50'],
    });
  });

  test('a paged request to a legacy host without paged fields is complete', () async {
    responseBody = {
      'hits': [hit()],
    };
    final outcome = await api.searchMessages('x', paged: true);
    expect(outcome, isA<SearchLoaded>());
    final loaded = outcome as SearchLoaded;
    expect(loaded.hits.single.messageId, 'msg-1');
    expect(loaded.hasMore, isFalse);
    expect(loaded.nextCursor, isNull);
    expect(requests.single.$3['paged'], ['1']);
  });

  test('a legacy host that rejects paged with 400 gets one legacy retry, treated as complete', () async {
    final (client, seen) = await pagedServer((request, query) async {
      if (query.containsKey('paged')) {
        request.response.statusCode = 400;
        request.response.write('{"error":"invalid_argument"}');
        return;
      }
      request.response.statusCode = 200;
      request.response.write(
        jsonEncode({
          'hits': [hit()],
        }),
      );
    });
    final outcome = await SearchApi(
      client,
    ).searchMessages('鲸落', limit: 3, paged: true);
    expect(outcome, isA<SearchLoaded>());
    final loaded = outcome as SearchLoaded;
    expect(loaded.hits.single.messageId, 'msg-1');
    expect(loaded.hasMore, isFalse);
    expect(loaded.nextCursor, isNull);
    expect(seen, hasLength(2));
    // First the paged request, then exactly one legacy request shape.
    expect(seen.first['paged'], ['1']);
    expect(seen.first.containsKey('cursor'), isFalse);
    expect(seen.last.containsKey('paged'), isFalse);
    expect(seen.last.containsKey('cursor'), isFalse);
    expect(seen.last['q'], ['鲸落']);
    expect(seen.last['type'], ['message']);
    expect(seen.last['limit'], ['3']);
  });

  test('a fallback that also fails keeps the host error classification', () async {
    for (final (fallbackStatus, fallbackError, matcher) in [
      (400, 'invalid_argument', isA<SearchInvalidArgument>()),
      (401, 'unauthenticated', isA<SearchUnauthenticated>()),
      (403, 'forbidden', isA<SearchUnauthenticated>()),
      (500, 'internal', isA<SearchUnavailable>()),
    ]) {
      final (client, seen) = await pagedServer((request, query) async {
        request.response.statusCode = query.containsKey('paged')
            ? 400
            : fallbackStatus;
        request.response.write(
          jsonEncode({
            'error': query.containsKey('paged')
                ? 'invalid_argument'
                : fallbackError,
          }),
        );
      });
      expect(
        await SearchApi(client).searchMessages('x', paged: true),
        matcher,
        reason: '$fallbackStatus',
      );
      expect(seen, hasLength(2), reason: '$fallbackStatus');
    }
  });

  test('a fallback with a malformed legacy payload is malformed, not partial', () async {
    final (client, seen) = await pagedServer((request, query) async {
      request.response.statusCode = query.containsKey('paged') ? 400 : 200;
      request.response.write(
        query.containsKey('paged')
            ? '{"error":"invalid_argument"}'
            : jsonEncode({
                'hits': [hit()],
                'hasMore': true,
                'nextCursor': 'cursor-page-2',
              }),
      );
    });
    final outcome = await SearchApi(
      client,
    ).searchMessages('x', paged: true);
    expect(outcome, isA<SearchMalformed>());
    expect(seen, hasLength(2));
  });

  test('a rejected cursor is classified as invalid and never retried as legacy', () async {
    status = 400;
    responseBody = const {'error': 'invalid_argument'};
    final outcome = await api.searchMessages(
      'x',
      paged: true,
      cursor: 'cursor-1',
    );
    expect(outcome, isA<SearchInvalidArgument>());
    expect(requests, hasLength(1));
    expect(requests.single.$3['cursor'], ['cursor-1']);
    expect(requests.single.$3['paged'], ['1']);
  });

  test('paged failures other than a 400 input rejection are classified without retry', () async {
    for (final (code, matcher) in [
      (401, isA<SearchUnauthenticated>()),
      (403, isA<SearchUnauthenticated>()),
      (429, isA<SearchUnavailable>()),
      (500, isA<SearchUnavailable>()),
      (503, isA<SearchUnavailable>()),
    ]) {
      status = code;
      responseBody = const {'error': 'failure'};
      requests.clear();
      final outcome = await api.searchMessages('x', paged: true);
      expect(outcome, matcher, reason: '$code');
      expect(requests, hasLength(1), reason: '$code');
    }
  });

  test('paged envelopes are parsed strictly and never partially used', () async {
    final payloads = <Object?>[
      {'hits': <Object?>[], 'hasMore': 'true'},
      {'hits': <Object?>[], 'hasMore': 1},
      {'hits': <Object?>[], 'hasMore': null},
      {'hits': <Object?>[], 'hasMore': true}, // hasMore without a cursor
      {'hits': <Object?>[], 'hasMore': true, 'nextCursor': ''},
      {'hits': <Object?>[], 'hasMore': true, 'nextCursor': 7},
      {'hits': <Object?>[], 'hasMore': true, 'nextCursor': 'c' * 4097},
      {'hits': <Object?>[], 'hasMore': false, 'nextCursor': 'cursor-1'},
      {'hits': <Object?>[], 'hasMore': false, 'nextCursor': null},
      {'hits': <Object?>[], 'nextCursor': 'cursor-1'}, // cursor without hasMore
      {'hits': <Object?>[], 'hasMore': false, 'mode': 'blind'},
      {'hits': 'nope', 'hasMore': false},
      {'hits': [{...hit(), 'mode': 'fuzzy'}], 'hasMore': false},
      <Object?>[],
      'nope',
    ];
    for (final payload in payloads) {
      responseBody = payload;
      final outcome = await api.searchMessages('x', paged: true);
      expect(outcome, isA<SearchMalformed>(), reason: '$payload');
      expect(outcome.toString(), isNot(contains('项目代号鲸落')));
    }

    // An empty page can still be truncated; false/absent fields mean complete.
    responseBody = {'hits': <Object?>[], 'hasMore': true, 'nextCursor': 'c2'};
    final truncated = await api.searchMessages('x', paged: true) as SearchLoaded;
    expect(truncated.hits, isEmpty);
    expect(truncated.hasMore, isTrue);
    expect(truncated.nextCursor, 'c2');

    responseBody = {'hits': <Object?>[], 'hasMore': false};
    final complete = await api.searchMessages('x', paged: true) as SearchLoaded;
    expect(complete.hits, isEmpty);
    expect(complete.hasMore, isFalse);
    expect(complete.nextCursor, isNull);

    // Boundary: the host itself caps cursors at 4096 characters.
    responseBody = {
      'hits': <Object?>[],
      'hasMore': true,
      'nextCursor': 'c' * 4096,
    };
    final boundary = await api.searchMessages('x', paged: true) as SearchLoaded;
    expect(boundary.hasMore, isTrue);
    expect(boundary.nextCursor, hasLength(4096));
  });

  test('rejects an invalid cursor or a cursor without paged before transport', () async {
    for (final call in <Future<SearchOutcome> Function()>[
      () => api.searchMessages('x', paged: true, cursor: ''),
      () => api.searchMessages('x', paged: true, cursor: 'c' * 4097),
      // A cursor only exists inside the paged contract.
      () => api.searchMessages('x', cursor: 'cursor-1'),
    ]) {
      await expectLater(call(), throwsFormatException);
    }
    expect(requests, isEmpty);
  });

  test('SearchLoaded keeps the truncation pair honest', () {
    expect(
      () => SearchLoaded(const <SearchHit>[], hasMore: true),
      throwsAssertionError,
    );
    const complete = SearchLoaded(<SearchHit>[]);
    expect(complete.hasMore, isFalse);
    expect(complete.nextCursor, isNull);
  });

  test('bounded inherited 401 renewal replays at most once', () async {
    var calls = 0;
    final renewServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    renewServer.listen((request) async {
      await request.drain<void>();
      calls++;
      request.response.statusCode = calls == 1 ? 401 : 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        calls == 1
            ? '{"error":"unauthenticated"}'
            : jsonEncode({
                'hits': [hit()],
              }),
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
      final hits = loaded(await SearchApi(renewed).searchMessages('x'));
      expect(hits.single.messageId, 'msg-1');
      expect(calls, 2);
      expect(renewals, 1);
    } finally {
      await renewed.close();
      await renewServer.close(force: true);
    }
  });

  test('a failed renewal is reported as unauthenticated, not retried', () async {
    var calls = 0;
    final renewServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    renewServer.listen((request) async {
      await request.drain<void>();
      calls++;
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"error":"unauthenticated"}');
      await request.response.close();
    });
    var renewals = 0;
    final renewed = HostConnection(
      Uri.parse('http://127.0.0.1:${renewServer.port}'),
      'stale',
      onUnauthorized: () async {
        renewals++;
        return false;
      },
    );
    try {
      expect(
        await SearchApi(renewed).searchMessages('x'),
        isA<SearchUnauthenticated>(),
      );
      expect(calls, 1);
      expect(renewals, 1);
    } finally {
      await renewed.close();
      await renewServer.close(force: true);
    }
  });
}
