import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/flash_photo_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// Synthetic 1×1 PNG; never a real photo and never written to disk here.
const pngBytes = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, //
  0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, //
  0, 0, 0, 10, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, //
  1, 13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, //
];

const flashPath = '/api/v1/conversations/group/messages/flash-one/flash';
const consumePath = '$flashPath/consume';

Map<String, Object?> flashResponse([
  List<int>? content,
  int expiresInMs = 5000,
]) {
  final bytes = content ?? pngBytes;
  return {
    'mime': 'image/png',
    'size': bytes.length,
    'sha256': sha256.convert(bytes).toString(),
    'dataBase64': base64Encode(bytes),
    'expiresInMs': expiresInMs,
  };
}

void main() {
  late HttpServer server;
  late HostConnection session;
  late FlashPhotoApi api;
  late Future<void> Function(HttpRequest) respond;
  late List<(String, String, String?)> requests;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests = [];
    session = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'flash-fixture-token',
    );
    api = FlashPhotoApi(session);
    respond = (request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(flashResponse()));
      await request.response.close();
    };
    server.listen((request) async {
      requests.add((
        request.method,
        request.uri.toString(),
        request.headers.value(HttpHeaders.authorizationHeader),
      ));
      await respond(request);
    });
  });

  tearDown(() async {
    await session.close();
    await server.close(force: true);
  });

  Future<FlashPhotoOpen> open() =>
      api.open(conversationId: 'group', messageId: 'flash-one');

  test('opening uses the explicit POST route and verifies the bytes', () async {
    final photo = await open();
    expect(photo.bytes, orderedEquals(pngBytes));
    expect(photo.mime, 'image/png');
    expect(photo.expiresInMs, 5000);
    expect(photo.sha256, sha256.convert(pngBytes).toString());
    expect(requests, [('POST', flashPath, 'Bearer flash-fixture-token')]);
  });

  test('open rejects path-like ids without contacting the host', () async {
    await expectLater(
      api.open(conversationId: '../outside', messageId: 'flash-one'),
      throwsFormatException,
    );
    await expectLater(
      api.open(conversationId: 'group', messageId: 'https://example.invalid/x'),
      throwsFormatException,
    );
    expect(requests, isEmpty);
  });

  test('missing, forbidden or unavailable content never returns bytes', () async {
    for (final (status, failure) in [
      (401, FailureCode.unauthenticated),
      (403, FailureCode.forbidden),
      (404, FailureCode.notFound),
      (409, FailureCode.conflict),
      (503, FailureCode.unavailable),
    ]) {
      requests.clear();
      respond = (request) async {
        request.response.statusCode = status;
        request.response.write('{"error":"hidden"}');
        await request.response.close();
      };
      await expectLater(
        open(),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'failure',
            failure,
          ),
        ),
      );
      expect(requests, hasLength(1));
    }
  });

  test('strict DTO rejects bad mime, size, digest, base64 and window', () {
    final valid = flashResponse();
    final encoded = valid['dataBase64']! as String;
    for (final change in <Map<String, Object?>>[
      {'mime': 'video/mp4'},
      {'mime': 'image/svg+xml'},
      {'size': 0},
      {'size': FlashPhotoOpen.maxBytes + 1},
      {'size': (valid['size']! as int) + 1},
      {'sha256': '0' * 64},
      {'sha256': (valid['sha256']! as String).toUpperCase()},
      {'dataBase64': encoded.substring(0, encoded.length - 2)},
      {'dataBase64': '$encoded\n'},
      {'expiresInMs': 0},
      {'expiresInMs': FlashPhotoOpen.maxExpiresInMs + 1},
      {'expiresInMs': '5000'},
      {'path': '/do-not-follow'},
    ]) {
      expect(
        () => FlashPhotoOpen.fromJson({...valid, ...change}),
        throwsFormatException,
        reason: 'reject invalid ${change.keys.single}',
      );
    }
    expect(
      () => FlashPhotoOpen.fromJson({...valid}..remove('expiresInMs')),
      throwsFormatException,
    );
    expect(
      () => FlashPhotoOpen.fromJson({...valid}..remove('sha256')),
      throwsFormatException,
    );
  });

  test('consume posts the burn route and requires the host confirmation', () async {
    respond = (request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'consumed': true}));
      await request.response.close();
    };
    await api.consume(conversationId: 'group', messageId: 'flash-one');
    expect(requests, [('POST', consumePath, 'Bearer flash-fixture-token')]);
  });

  test('consume rejects an unconfirmed or malformed receipt', () async {
    for (final body in <Object>[
      {'consumed': false},
      {'consumed': true, 'path': '/x'},
      {'ok': true},
    ]) {
      respond = (request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(body));
        await request.response.close();
      };
      await expectLater(
        api.consume(conversationId: 'group', messageId: 'flash-one'),
        throwsFormatException,
      );
    }
  });
}