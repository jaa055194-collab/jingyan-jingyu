/// CR-02 时间胶囊客户端 API：真实 loopback HTTP，覆盖路径/请求体、严格解析、
/// 错误映射与写操作不自动重试。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/time_capsules_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

void main() {
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  late HostConnection connection;
  late TimeCapsulesApi api;
  Object? payload;
  int status = 200;
  final requests = <(String, String, String?, String?)>[];
  final requestBodies = <Object?>[];

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-owner-token',
      onUnauthorized: () async => fail('时间胶囊写操作不得自动重放认证'),
    );
    api = TimeCapsulesApi(connection);
    payload = null;
    status = 200;
    requests.clear();
    requestBodies.clear();
    subscription = server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requestBodies.add(body.isEmpty ? null : jsonDecode(body));
      requests.add((
        request.method,
        request.uri.path,
        request.uri.query.isEmpty ? null : request.uri.query,
        request.headers.value(HttpHeaders.authorizationHeader),
      ));
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(payload));
      await request.response.close();
    });
  });

  tearDown(() async {
    await subscription.cancel();
    await connection.close();
    await server.close(force: true);
  });

  Map<String, Object?> capsuleJson({
    String id = 'capsule-1',
    String aiAccountId = 'ai-1',
    String openAt = '2029-12-31T12:00:00.000Z',
    String status = 'sealed',
    String createdAt = '2026-11-29T12:00:00.000Z',
  }) => {
    'id': id,
    'aiAccountId': aiAccountId,
    'openAt': openAt,
    'status': status,
    'createdAt': createdAt,
  };

  test('list reads metadata-only capsules and the server clock', () async {
    payload = {
      'capsules': [
        capsuleJson(),
        capsuleJson(
          id: 'capsule-2',
          status: 'delivered',
          openAt: '2026-11-20T12:00:00.000Z',
        ),
      ],
      'now': '2026-11-29T12:00:00.000Z',
    };
    final page = await api.list();
    expect(page.serverNow, DateTime.utc(2026, 11, 29, 12));
    expect(page.capsules, hasLength(2));
    expect(page.capsules.first.status, 'sealed');
    expect(page.capsules.last.status, 'delivered');
    expect(requests.single, (
      'GET',
      Routes.timeCapsules,
      null,
      'Bearer fixture-owner-token',
    ));
  });

  test('list rejects extra fields, unknown status and non-UTC dates', () async {
    final invalidPages = <Object?>[
      {
        'capsules': [capsuleJson()],
        'now': '2026-11-29T12:00:00.000Z',
        'extra': 1,
      },
      {
        'capsules': [capsuleJson(status: 'pending')],
        'now': '2026-11-29T12:00:00.000Z',
      },
      {
        'capsules': [capsuleJson(openAt: '2029-12-31T12:00:00')],
        'now': '2026-11-29T12:00:00.000Z',
      },
      {
        'capsules': [
          {...capsuleJson(), 'content': '泄露正文'},
        ],
        'now': '2026-11-29T12:00:00.000Z',
      },
      {
        'capsules': List<Object?>.filled(201, capsuleJson()),
        'now': '2026-11-29T12:00:00.000Z',
      },
    ];
    for (final invalid in invalidPages) {
      status = 200;
      payload = invalid;
      await expectLater(api.list(), throwsFormatException);
    }
  });

  test('create sends one explicit POST and no automatic retry', () async {
    payload = {'capsule': capsuleJson()};
    final created = await api.create(
      aiAccountId: 'ai-1',
      content: '三年后见。',
      openAt: DateTime.utc(2029, 12, 31, 12),
    );
    expect(created.id, 'capsule-1');
    expect(requests.single, (
      'POST',
      Routes.timeCapsules,
      null,
      'Bearer fixture-owner-token',
    ));
    expect(requestBodies.single, {
      'aiAccountId': 'ai-1',
      'content': '三年后见。',
      'openAt': '2029-12-31T12:00:00.000Z',
    });

    // 5xx 写失败：只发一次，不自动重试，映射为可用性失败。
    status = 503;
    payload = {'error': 'unavailable'};
    await expectLater(
      api.create(
        aiAccountId: 'ai-1',
        content: '三年后见。',
        openAt: DateTime.utc(2029, 12, 31, 12),
      ),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unavailable,
        ),
      ),
    );
    expect(requests, hasLength(2));
  });

  test('create rejects local bad input before touching transport', () async {
    await expectLater(
      api.create(
        aiAccountId: 'bad/id',
        content: '你好',
        openAt: DateTime.utc(2029),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.create(
        aiAccountId: 'ai-1',
        content: '   ',
        openAt: DateTime.utc(2029),
      ),
      throwsFormatException,
    );
    await expectLater(
      api.create(
        aiAccountId: 'ai-1',
        content: '文' * (TimeCapsulesApi.maxContentLength + 1),
        openAt: DateTime.utc(2029),
      ),
      throwsFormatException,
    );
    expect(requests, isEmpty);
  });

  test(
    'cancel is one explicit DELETE and only a host receipt succeeds',
    () async {
      payload = {'id': 'capsule-1', 'status': 'cancelled'};
      await api.cancel('capsule-1');
      expect(requests.single, (
        'DELETE',
        '${Routes.timeCapsules}/capsule-1',
        null,
        'Bearer fixture-owner-token',
      ));

      status = 409;
      payload = {'error': 'conflict'};
      await expectLater(
        api.cancel('capsule-1'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.conflict,
          ),
        ),
      );
      expect(requests, hasLength(2));

      status = 200;
      payload = {'id': 'capsule-2', 'status': 'cancelled'};
      await expectLater(api.cancel('capsule-1'), throwsFormatException);

      status = 200;
      payload = {'id': 'capsule-1', 'status': 'sealed'};
      await expectLater(api.cancel('capsule-1'), throwsFormatException);
    },
  );

  test('readContent is explicit, strict, and maps locked conflicts', () async {
    payload = {
      'id': 'capsule-1',
      'content': '原来你还记得。',
      'status': 'sealed',
      'openAt': '2026-11-20T12:00:00.000Z',
      'deliveredAt': null,
    };
    final content = await api.readContent('capsule-1');
    expect(content.content, '原来你还记得。');
    expect(content.deliveredAt, isNull);
    expect(requests.single.$1, 'GET');
    expect(requests.single.$2, '${Routes.timeCapsules}/capsule-1/content');

    status = 409;
    payload = {'error': 'conflict'};
    await expectLater(
      api.readContent('capsule-1'),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.conflict,
        ),
      ),
    );
    expect(requests, hasLength(2));

    final malformed = <Object?>[
      {
        'id': 'capsule-1',
        'content': '',
        'status': 'sealed',
        'openAt': '2026-11-20T12:00:00.000Z',
        'deliveredAt': null,
      },
      {
        'id': 'capsule-1',
        'content': '文本',
        'status': 'cancelled',
        'openAt': '2026-11-20T12:00:00.000Z',
        'deliveredAt': null,
      },
      {
        'id': 'capsule-2',
        'content': '文本',
        'status': 'sealed',
        'openAt': '2026-11-20T12:00:00.000Z',
        'deliveredAt': null,
      },
      {
        'id': 'capsule-1',
        'content': '文本',
        'status': 'sealed',
        'openAt': '2026-11-20T12:00:00.000Z',
        'deliveredAt': null,
        'extra': true,
      },
    ];
    for (final invalid in malformed) {
      status = 200;
      payload = invalid;
      await expectLater(api.readContent('capsule-1'), throwsFormatException);
    }
    expect(requests, hasLength(6));
  });

  test('transport failure maps to unavailable without retrying a read', () async {
    final port = server.port;
    await subscription.cancel();
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    subscription = server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({'capsules': [], 'now': '2026-11-29T12:00:00.000Z'}),
      );
      await request.response.close();
    });
    // A closed port refuses the connection; the adapter maps it to unavailable.
    await server.close(force: true);
    await expectLater(
      api.list(),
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
