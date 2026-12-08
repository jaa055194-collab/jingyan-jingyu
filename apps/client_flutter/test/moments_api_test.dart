import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

Map<String, Object?> momentJson({
  String id = 'moment-1',
  String authorId = 'owner',
  String authorName = '小鲸',
  String visibility = 'friends',
  String text = '今天的晚霞很好看',
  List<String> topics = const ['旅行'],
  int seq = 1,
  String createdAt = '2026-11-20T08:00:00.000Z',
  int likeCount = 0,
  int commentCount = 0,
  bool likedByMe = false,
  String? attachmentId,
  bool generated = false,
  String? generatedLabel,
}) => {
  'id': id,
  'authorId': authorId,
  'authorName': authorName,
  'visibility': visibility,
  'text': text,
  'topics': topics,
  'seq': seq,
  'createdAt': createdAt,
  'likeCount': likeCount,
  'commentCount': commentCount,
  'likedByMe': likedByMe,
  'attachmentId': attachmentId,
  'generated': generated,
  'generatedLabel': generatedLabel,
};

/// A pre-AC-12 host response: no attachment id and no generated-image markers.
Map<String, Object?> legacyMomentJson({
  String id = 'moment-1',
  int seq = 1,
  String text = '今天的晚霞很好看',
}) => {
  'id': id,
  'authorId': 'owner',
  'authorName': '小鲸',
  'visibility': 'friends',
  'text': text,
  'topics': const ['旅行'],
  'seq': seq,
  'createdAt': '2026-11-20T08:00:00.000Z',
  'likeCount': 0,
  'commentCount': 0,
  'likedByMe': false,
};

Map<String, Object?> commentJson({
  String id = 'comment-1',
  String momentId = 'moment-1',
  String authorId = 'owner',
  String authorName = '小鲸',
  String text = '真好看',
  String createdAt = '2026-11-20T09:00:00.000Z',
}) => {
  'id': id,
  'momentId': momentId,
  'authorId': authorId,
  'authorName': authorName,
  'text': text,
  'createdAt': createdAt,
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late MomentsApi api;
  late List<(String, String, String?, String)> requests;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture',
    );
    api = MomentsApi(connection);
    requests = [];
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  void respond(Object? body, {int status = 200}) {
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.toString(),
        request.headers.value(HttpHeaders.authorizationHeader),
        raw,
      ));
      request.response.statusCode = status;
      if (body != null) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(body));
      }
      await request.response.close();
    });
  }

  test('list uses exact bounded GET path, query and bearer', () async {
    respond({
      'moments': [momentJson()],
      'hasMore': false,
      'nextAfterSeq': 1,
    });
    final feed = await api.list(limit: 20, afterSeq: 5, topic: ' 旅行 ');
    expect(feed.moments, hasLength(1));
    final moment = feed.moments.single;
    expect(moment.id, 'moment-1');
    expect(moment.authorId, 'owner');
    expect(moment.authorName, '小鲸');
    expect(moment.visibility, MomentVisibility.friends);
    expect(moment.text, '今天的晚霞很好看');
    expect(moment.topics, ['旅行']);
    expect(moment.seq, 1);
    expect(moment.createdAt, DateTime.utc(2026, 11, 20, 8));
    expect(
      (moment.likeCount, moment.commentCount, moment.likedByMe),
      (0, 0, false),
    );
    expect(feed.hasMore, isFalse);
    expect(feed.nextAfterSeq, 1);
    expect(requests.single.$1, 'GET');
    expect(
      requests.single.$2,
      contains(
        '${Routes.moments}?limit=20&afterSeq=5&topic=${Uri.encodeQueryComponent('旅行')}',
      ),
    );
    expect(requests.single.$3, 'Bearer fixture');
    expect(requests.single.$4, isEmpty);
  });

  test('invalid paging input never issues a request', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.write('{}');
      await request.response.close();
    });
    await expectLater(api.list(limit: 0), throwsFormatException);
    await expectLater(api.list(limit: 51), throwsFormatException);
    await expectLater(api.list(afterSeq: -1), throwsFormatException);
    await expectLater(api.list(topic: 'x' * 31), throwsFormatException);
    expect(calls, 0);
  });

  test('list parses generated image provenance and keeps copyWith', () async {
    respond({
      'moments': [
        momentJson(
          attachmentId: 'attachment-1',
          generated: true,
          generatedLabel: '生成',
        ),
      ],
      'hasMore': false,
      'nextAfterSeq': 1,
    });
    final moment = (await api.list()).moments.single;
    expect(moment.attachmentId, 'attachment-1');
    expect(moment.generated, isTrue);
    expect(moment.generatedLabel, '生成');
    final liked = moment.copyWith(likeCount: 4, likedByMe: true);
    expect(liked.attachmentId, 'attachment-1');
    expect(liked.generated, isTrue);
  });

  test('readAttachment gets and verifies one generated PNG', () async {
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y5q2gAAAABJRU5ErkJggg==',
    );
    respond({
      'mime': 'image/png',
      'size': bytes.length,
      'sha256': crypto.sha256.convert(bytes).toString(),
      'dataBase64': base64Encode(bytes),
    });
    final image = await api.readAttachment('moment-1');
    expect(image.bytes, bytes);
    expect(requests.single.$2, '/api/v1/moments/moment-1/attachment');
  });

  test(
    'malformed feed rows are rejected without leaking upstream values',
    () async {
      final payloads = <Object?>[
        'raw-private',
        {},
        {'moments': [], 'hasMore': false},
        {
          'moments': [momentJson(visibility: 'public')],
          'hasMore': false,
          'nextAfterSeq': null,
        },
        {
          'moments': [momentJson(text: 'x' * 2001)],
          'hasMore': false,
          'nextAfterSeq': null,
        },
        {
          'moments': [
            momentJson(topics: ['a', 'b', 'c', 'd', 'e', 'f']),
          ],
          'hasMore': false,
          'nextAfterSeq': null,
        },
        {
          'moments': [
            {...momentJson(), 'extra': 'private'},
          ],
          'hasMore': false,
          'nextAfterSeq': null,
        },
        {
          'moments': [momentJson()],
          'hasMore': 'no',
          'nextAfterSeq': null,
        },
      ];
      for (final payload in payloads) {
        final single = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final singleConnection = HostConnection(
          Uri.parse('http://127.0.0.1:${single.port}'),
          'fixture',
        );
        final singleApi = MomentsApi(singleConnection);
        single.listen((request) async {
          await request.drain<void>();
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            payload is String ? payload : jsonEncode(payload),
          );
          await request.response.close();
        });
        try {
          await singleApi.list();
          fail('must reject malformed feed payload');
        } catch (error) {
          expect(error.toString(), isNot(contains('raw-private')));
          expect(error.toString(), isNot(contains('extra')));
        } finally {
          await singleConnection.close();
          await single.close(force: true);
        }
      }
    },
  );

  test('create posts exactly one body and parses the host receipt', () async {
    respond(momentJson(seq: 2, text: '新动态'));
    final moment = await api.create(
      text: '新动态',
      visibility: MomentVisibility.all,
      topics: ['旅行', ' 晚霞 '],
    );
    expect(moment.seq, 2);
    expect(requests.single.$1, 'POST');
    expect(requests.single.$2, endsWith(Routes.moments));
    expect(requests.single.$3, 'Bearer fixture');
    expect(jsonDecode(requests.single.$4), {
      'text': '新动态',
      'visibility': 'all',
      'topics': ['旅行', '晚霞'],
    });
  });

  test('list decodes a pre-AC-12 host feed without generated metadata', () async {
    // Older hosts return only the base moment fields; the feed must still render
    // instead of failing the whole page as "动态响应无效或过大".
    respond({
      'moments': [legacyMomentJson(), legacyMomentJson(id: 'moment-2', seq: 2)],
      'hasMore': false,
      'nextAfterSeq': 2,
    });
    final feed = await api.list();
    expect(feed.moments, hasLength(2));
    final moment = feed.moments.first;
    expect(moment.id, 'moment-1');
    expect(moment.text, '今天的晚霞很好看');
    expect(moment.topics, ['旅行']);
    expect(moment.generated, isFalse);
    expect(moment.attachmentId, isNull);
    expect(moment.generatedLabel, isNull);
    expect(feed.nextAfterSeq, 2);
  });

  test('list accepts attachment metadata without generated markers', () async {
    // Intermediate hosts may know about attachments but not generated images.
    final row = legacyMomentJson()..['attachmentId'] = 'attachment-1';
    respond({
      'moments': [row],
      'hasMore': false,
      'nextAfterSeq': 1,
    });
    final moment = (await api.list()).moments.single;
    expect(moment.attachmentId, 'attachment-1');
    expect(moment.generated, isFalse);
    expect(moment.generatedLabel, isNull);
  });

  test('create decodes a pre-AC-12 host receipt', () async {
    respond(legacyMomentJson(seq: 2, text: '新动态'));
    final moment = await api.create(
      text: '新动态',
      visibility: MomentVisibility.all,
      topics: ['旅行'],
    );
    expect(moment.seq, 2);
    expect(moment.text, '新动态');
    expect(moment.generated, isFalse);
    expect(moment.attachmentId, isNull);
    expect(requests.single.$1, 'POST');
    expect(jsonDecode(requests.single.$4), {
      'text': '新动态',
      'visibility': 'all',
      'topics': ['旅行'],
    });
  });

  test('generated metadata is still validated when present', () async {
    // A host that does emit the new markers must keep the provenance invariants:
    // generated rows need both an attachment and a label.
    respond({
      'moments': [
        legacyMomentJson()
          ..['generated'] = true
          ..['attachmentId'] = 'attachment-1',
      ],
      'hasMore': false,
      'nextAfterSeq': null,
    });
    await expectLater(api.list(), throwsFormatException);
  });

  test(
    'create adds clientMomentId only when the offline queue supplies one',
    () async {
      respond(momentJson(seq: 3, text: '离线重放'));
      await api.create(
        text: '离线重放',
        visibility: MomentVisibility.friends,
        clientMomentId: 'm1-1',
      );
      await api.create(text: '在线发布', visibility: MomentVisibility.friends);
      expect(requests, hasLength(2));
      // The legacy body stays byte-for-byte compatible: no clientMomentId key.
      expect(jsonDecode(requests[0].$4), {
        'text': '离线重放',
        'visibility': 'friends',
        'topics': <String>[],
        'clientMomentId': 'm1-1',
      });
      expect(jsonDecode(requests[1].$4), {
        'text': '在线发布',
        'visibility': 'friends',
        'topics': <String>[],
      });
    },
  );

  test('invalid clientMomentId never issues a request', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.write(jsonEncode(momentJson()));
      await request.response.close();
    });
    for (final bad in ['', 'x' * 65, 'bad!id', 'space key']) {
      await expectLater(
        api.create(
          text: 'ok',
          visibility: MomentVisibility.all,
          clientMomentId: bad,
        ),
        throwsFormatException,
      );
    }
    expect(calls, 0);
  });

  test('create validates locally and never retries a failed write', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.statusCode = 401;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"error":"unauthenticated"}');
      await request.response.close();
    });
    for (final call in [
      () => api.create(text: '', visibility: MomentVisibility.all),
      () => api.create(text: '   ', visibility: MomentVisibility.all),
      () => api.create(text: 'x' * 2001, visibility: MomentVisibility.all),
      () => api.create(
        text: 'ok',
        visibility: MomentVisibility.all,
        topics: ['a', 'b', 'c', 'd', 'e', 'f'],
      ),
      () => api.create(
        text: 'ok',
        visibility: MomentVisibility.all,
        topics: ['x' * 31],
      ),
    ]) {
      await expectLater(call(), throwsFormatException);
    }
    expect(calls, 0);
    await expectLater(
      api.create(text: 'ok', visibility: MomentVisibility.all),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.code,
          'code',
          FailureCode.unauthenticated,
        ),
      ),
    );
    expect(calls, 1, reason: 'writes never replay automatically');
  });

  test('like/unlike use the exact routes and expose host counts', () async {
    var response = <String, Object?>{
      'liked': true,
      'duplicate': false,
      'likeCount': 3,
    };
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.toString(),
        request.headers.value(HttpHeaders.authorizationHeader),
        raw,
      ));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    final liked = await api.like('moment-1');
    expect((liked.liked, liked.likeCount), (true, 3));
    response = {'liked': false, 'removed': true, 'likeCount': 2};
    final unliked = await api.unlike('moment-1');
    expect((unliked.liked, unliked.likeCount), (false, 2));
    expect(requests.map((call) => (call.$1, call.$2)), [
      ('POST', Routes.momentLikes.replaceFirst('{momentId}', 'moment-1')),
      ('DELETE', Routes.momentLikes.replaceFirst('{momentId}', 'moment-1')),
    ]);
    expect(requests.every((call) => call.$4.isEmpty), isTrue);
  });

  test(
    'delete uses the exact route and accepts an empty 200 response',
    () async {
      server.listen((request) async {
        final raw = await utf8.decoder.bind(request).join();
        requests.add((
          request.method,
          request.uri.toString(),
          request.headers.value(HttpHeaders.authorizationHeader),
          raw,
        ));
        request.response.statusCode = 200;
        await request.response.close();
      });
      await api.delete('moment-1');
      expect(requests.single.$1, 'DELETE');
      expect(
        requests.single.$2,
        Routes.moment.replaceFirst('{momentId}', 'moment-1'),
      );
      expect(requests.single.$4, isEmpty);
    },
  );

  test('comments list/add/delete use strict routes and payloads', () async {
    var mode = 'list';
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.toString(),
        request.headers.value(HttpHeaders.authorizationHeader),
        raw,
      ));
      if (mode == 'list') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'comments': [commentJson()],
            'commentCount': 1,
          }),
        );
      } else if (mode == 'add') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({...commentJson(), 'commentCount': 2}),
        );
      }
      await request.response.close();
    });
    final comments = await api.listComments('moment-1');
    expect(comments.single.text, '真好看');
    expect(comments.single.momentId, 'moment-1');
    expect(comments.single.createdAt, DateTime.utc(2026, 11, 20, 9));

    mode = 'add';
    final added = await api.addComment('moment-1', '新评论');
    expect(added.text, '真好看');
    expect(jsonDecode(requests.last.$4), {'text': '新评论'});

    mode = 'delete';
    await api.deleteComment('moment-1', 'comment-1');
    expect(requests.last.$1, 'DELETE');
    expect(
      requests.last.$2,
      Routes.momentComment
          .replaceFirst('{momentId}', 'moment-1')
          .replaceFirst('{commentId}', 'comment-1'),
    );
    expect(requests.map((call) => call.$1), ['GET', 'POST', 'DELETE']);
  });

  test('invalid identifiers never issue requests', () async {
    var calls = 0;
    server.listen((request) async {
      calls++;
      await request.drain<void>();
      request.response.write('{}');
      await request.response.close();
    });
    await expectLater(api.delete('bad/id'), throwsFormatException);
    await expectLater(api.like('bad/id'), throwsFormatException);
    await expectLater(api.unlike(''), throwsFormatException);
    await expectLater(api.listComments('bad/id'), throwsFormatException);
    await expectLater(api.addComment('bad/id', 'x'), throwsFormatException);
    await expectLater(
      api.deleteComment('moment-1', 'bad/id'),
      throwsFormatException,
    );
    expect(calls, 0);
  });
}
