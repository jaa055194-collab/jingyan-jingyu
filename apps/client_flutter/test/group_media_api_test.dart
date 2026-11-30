import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/group_media_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

Map<String, Object?> albumItem({
  String id = 'item-1',
  String conversationId = 'group-1',
  String uploaderId = 'alice',
  String attachmentId = 'att-1',
  String? caption = '晚霞',
  String mime = 'image/png',
  int size = 12,
  int? width = 10,
  int? height = 20,
}) => {
  'id': id,
  'conversationId': conversationId,
  'uploaderId': uploaderId,
  'attachmentId': attachmentId,
  'caption': caption,
  'createdAt': '2026-11-20T08:00:00.000Z',
  'mime': mime,
  'size': size,
  'width': width,
  'height': height,
};

Map<String, Object?> fileItem({
  String id = 'file-1',
  String conversationId = 'group-1',
  String uploaderId = 'alice',
  String attachmentId = 'att-1',
  String name = '方案.pdf',
  String mime = 'application/pdf',
  int size = 128,
}) => {
  'id': id,
  'conversationId': conversationId,
  'uploaderId': uploaderId,
  'attachmentId': attachmentId,
  'name': name,
  'createdAt': '2026-11-20T09:00:00.000Z',
  'mime': mime,
  'size': size,
};

Map<String, Object?> envelope(List<int> bytes, String mime) => {
  'mime': mime,
  'size': bytes.length,
  'sha256': crypto.sha256.convert(bytes).toString(),
  'dataBase64': base64Encode(bytes),
};

void main() {
  late HttpServer server;
  late HostConnection connection;
  late GroupAlbumApi album;
  late GroupFilesApi files;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    album = GroupAlbumApi(connection);
    files = GroupFilesApi(connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  void respondJson(Object? json) {
    server.listen((request) async {
      await request.drain<void>();
      request.response.write(jsonEncode(json));
      await request.response.close();
    });
  }

  group('GroupAlbumApi', () {
    test('list reads the album route with the bounded limit', () async {
      final requests = <(String, String, String?)>[];
      server.listen((request) async {
        requests.add((
          request.method,
          request.uri.path,
          request.uri.queryParameters['limit'],
        ));
        request.response.write(
          jsonEncode({
            'items': [albumItem()],
          }),
        );
        await request.response.close();
      });
      final items = await album.list('group-1', limit: 30);
      expect(requests, [
        ('GET', '/api/v1/conversations/group-1/album', '30'),
      ]);
      expect(items, hasLength(1));
      expect(items.single.id, 'item-1');
      expect(items.single.caption, '晚霞');
      expect(items.single.mime, 'image/png');
      expect(items.single.width, 10);
    });

    test('list rejects a limit outside 1..50 before any request', () async {
      var calls = 0;
      server.listen((request) async {
        calls++;
        await request.response.close();
      });
      for (final limit in [0, 51, -1]) {
        await expectLater(
          album.list('group-1', limit: limit),
          throwsFormatException,
        );
      }
      expect(calls, 0);
    });

    test('list accepts items without optional caption/dimensions', () async {
      respondJson({
        'items': [albumItem(caption: null, width: null, height: null)],
      });
      final items = await album.list('group-1');
      expect(items.single.caption, isNull);
      expect(items.single.width, isNull);
    });

    test('list rejects unknown keys, bad mime and other conversations', () async {
      final responses = <Object?>[
        {
          'items': [
            {...albumItem(), 'extra': true},
          ],
        },
        {
          'items': [albumItem(mime: 'image/svg+xml')],
        },
        {
          'items': [albumItem(size: GroupAlbumItem.maxImageBytes + 1)],
        },
        {
          'items': [albumItem(caption: ' padded ')],
        },
        {
          'items': [albumItem(conversationId: 'other-group')],
        },
        {
          'items': [albumItem(id: 'bad/id')],
        },
        {'items': 'nope'},
      ];
      var next = 0;
      server.listen((request) async {
        await request.drain<void>();
        request.response.write(jsonEncode(responses[next++]));
        await request.response.close();
      });
      for (var i = 0; i < responses.length; i++) {
        await expectLater(album.list('group-1'), throwsFormatException);
      }
      expect(next, responses.length);
    });

    test('add posts the attachment id and trimmed caption', () async {
      final bodies = <Map<String, Object?>>[];
      server.listen((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, Object?>,
        );
        request.response.statusCode = 201;
        request.response.write(jsonEncode(albumItem()));
        await request.response.close();
      });
      final item = await album.add(
        conversationId: 'group-1',
        attachmentId: 'att-1',
        caption: '  晚霞  ',
      );
      expect(item.id, 'item-1');
      expect(bodies.single, {'attachmentId': 'att-1', 'caption': '晚霞'});
    });

    test('add omits an empty caption and rejects over-long captions', () async {
      final bodies = <Map<String, Object?>>[];
      server.listen((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, Object?>,
        );
        request.response.statusCode = 201;
        request.response.write(jsonEncode(albumItem(caption: null)));
        await request.response.close();
      });
      await album.add(
        conversationId: 'group-1',
        attachmentId: 'att-1',
        caption: '   ',
      );
      expect(bodies.single, {'attachmentId': 'att-1'});
      await expectLater(
        album.add(
          conversationId: 'group-1',
          attachmentId: 'att-1',
          caption: 'x' * 501,
        ),
        throwsFormatException,
      );
      expect(bodies, hasLength(1));
    });

    test('readImage verifies size and sha256 before returning bytes', () async {
      final bytes = Uint8List.fromList(List<int>.generate(32, (i) => i));
      respondJson(envelope(bytes, 'image/png'));
      final image = await album.readImage(
        conversationId: 'group-1',
        itemId: 'item-1',
      );
      expect(image.mime, 'image/png');
      expect(image.bytes, bytes);
    });

    test('readImage rejects a mismatched digest or mime', () async {
      final bytes = <int>[1, 2, 3, 4];
      final badDigest = {
        ...envelope(bytes, 'image/png'),
        'sha256': '0' * 64,
      };
      final badMime = envelope(bytes, 'application/pdf');
      var next = 0;
      final responses = [badDigest, badMime];
      server.listen((request) async {
        await request.drain<void>();
        request.response.write(jsonEncode(responses[next++]));
        await request.response.close();
      });
      for (var i = 0; i < responses.length; i++) {
        await expectLater(
          album.readImage(conversationId: 'group-1', itemId: 'item-1'),
          throwsFormatException,
        );
      }
      expect(next, responses.length);
    });

    test('delete issues one DELETE and surfaces host refusal', () async {
      final requests = <(String, String)>[];
      server.listen((request) async {
        requests.add((request.method, request.uri.path));
        request.response.statusCode = 404;
        request.response.write('{"error":"not_found"}');
        await request.response.close();
      });
      await expectLater(
        album.delete(conversationId: 'group-1', itemId: 'item-1'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'failure',
            FailureCode.notFound,
          ),
        ),
      );
      expect(requests, [
        ('DELETE', '/api/v1/conversations/group-1/album/item-1'),
      ]);
    });
  });

  group('GroupFilesApi', () {
    test('list reads files with the bounded limit', () async {
      final requests = <(String, String, String?)>[];
      server.listen((request) async {
        requests.add((
          request.method,
          request.uri.path,
          request.uri.queryParameters['limit'],
        ));
        request.response.write(
          jsonEncode({
            'items': [fileItem()],
          }),
        );
        await request.response.close();
      });
      final items = await files.list('group-1');
      expect(requests, [
        ('GET', '/api/v1/conversations/group-1/files', '20'),
      ]);
      expect(items.single.name, '方案.pdf');
      expect(items.single.size, 128);
    });

    test('list rejects unsafe file names', () async {
      final responses = <Object?>[
        {
          'items': [fileItem(name: 'a/b.pdf')],
        },
        {
          'items': [fileItem(name: 'a\\b.pdf')],
        },
        {
          'items': [fileItem(name: ' padded.pdf ')],
        },
        {
          'items': [fileItem(name: '')],
        },
        {
          'items': [fileItem(name: 'x' * 201)],
        },
      ];
      var next = 0;
      server.listen((request) async {
        await request.drain<void>();
        request.response.write(jsonEncode(responses[next++]));
        await request.response.close();
      });
      for (var i = 0; i < responses.length; i++) {
        await expectLater(files.list('group-1'), throwsFormatException);
      }
      expect(next, responses.length);
    });

    test('add posts attachment id and the display name', () async {
      final bodies = <Map<String, Object?>>[];
      server.listen((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, Object?>,
        );
        request.response.statusCode = 201;
        request.response.write(jsonEncode(fileItem()));
        await request.response.close();
      });
      final item = await files.add(
        conversationId: 'group-1',
        attachmentId: 'att-1',
        name: ' 方案.pdf ',
      );
      expect(item.id, 'file-1');
      expect(bodies.single, {'attachmentId': 'att-1', 'name': '方案.pdf'});
    });

    test('add rejects a name with a path separator before any request', () async {
      var calls = 0;
      server.listen((request) async {
        calls++;
        await request.response.close();
      });
      for (final name in ['', '  ', 'a/b', r'a\b', 'x' * 201]) {
        await expectLater(
          files.add(
            conversationId: 'group-1',
            attachmentId: 'att-1',
            name: name,
          ),
          throwsFormatException,
        );
      }
      expect(calls, 0);
    });

    test('readContent returns verified bytes and honours the 8 MiB cap', () async {
      final bytes = Uint8List.fromList(List<int>.generate(64, (i) => i));
      respondJson(envelope(bytes, 'application/pdf'));
      final content = await files.readContent(
        conversationId: 'group-1',
        fileId: 'file-1',
        declaredSize: bytes.length,
      );
      expect(content.mime, 'application/pdf');
      expect(content.bytes, bytes);
      await expectLater(
        files.readContent(
          conversationId: 'group-1',
          fileId: 'file-1',
          declaredSize: GroupFileItem.maxContentBytes + 1,
        ),
        throwsA(
          isA<GroupFileTooLarge>().having(
            (error) => error.size,
            'size',
            GroupFileItem.maxContentBytes + 1,
          ),
        ),
      );
    });

    test('readContent rejects a content envelope with a bad digest', () async {
      final body = {
        ...envelope([1, 2, 3], 'text/plain'),
        'sha256': 'f' * 64,
      };
      respondJson(body);
      await expectLater(
        files.readContent(conversationId: 'group-1', fileId: 'file-1'),
        throwsFormatException,
      );
    });

    test('delete issues one DELETE and surfaces host refusal', () async {
      final requests = <(String, String)>[];
      server.listen((request) async {
        requests.add((request.method, request.uri.path));
        request.response.statusCode = 403;
        request.response.write('{"error":"forbidden"}');
        await request.response.close();
      });
      await expectLater(
        files.delete(conversationId: 'group-1', fileId: 'file-1'),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'failure',
            FailureCode.forbidden,
          ),
        ),
      );
      expect(requests, [
        ('DELETE', '/api/v1/conversations/group-1/files/file-1'),
      ]);
    });
  });
}
