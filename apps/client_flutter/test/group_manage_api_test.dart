import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/net/group_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// RED-first tests for the group-management route surface already present on
/// the host: membership/announcement reads and four management actions.
void main() {
  late HttpServer server;
  late HostConnection connection;
  late GroupApi api;
  late Future<dynamic> Function(HttpRequest request) activeHandler;
  final requests = <Map<String, Object?>>[];

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'fixture-token',
    );
    api = GroupApi(connection);
    activeHandler = (request) => request.response.close();
    server.listen((request) => activeHandler(request));
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  void serve(Future<dynamic> Function(HttpRequest request) handler) {
    activeHandler = (request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add({
        'method': request.method,
        'path': request.uri.path,
        'bearer': request.headers[HttpHeaders.authorizationHeader]?.single,
        'body': body.isEmpty ? null : jsonDecode(body),
      });
      await handler(request);
    };
  }

  test('listMembers validates IDs and parses only canonical member rows', () async {
    serve((request) async {
      request.response.write(jsonEncode({
        'members': [
          {'accountId': 'alice', 'isOwner': true, 'joinedAt': 10},
          {'accountId': 'bob', 'isOwner': false, 'joinedAt': 20},
        ],
      }));
      await request.response.close();
    });
    final members = await api.listMembers('group-1');
    expect(requests.single['method'], 'GET');
    expect(
      requests.single['path'],
      Routes.conversationMembers.replaceFirst('{conversationId}', 'group-1'),
    );
    expect(members, hasLength(2));
    expect(members[0].accountId, 'alice');
    expect(members[0].isOwner, isTrue);
    expect(members[1].accountId, 'bob');
    expect(members[1].isOwner, isFalse);
    expect(members[1].joinedAt, 20);
  });

  test('listMembers rejects malformed member rows instead of fabricating', () async {
    for (final members in [
      {'members': {}},
      {'members': [{'accountId': 'alice', 'isOwner': true}]},
      {'members': [{'accountId': 42, 'isOwner': true, 'joinedAt': 1}]},
      {'members': [{'accountId': 'alice', 'isOwner': 'yes', 'joinedAt': 1}]},
    ]) {
      serve((request) async {
        request.response.write(jsonEncode(members));
        await request.response.close();
      });
      await expectLater(api.listMembers('group-1'), throwsFormatException);
    }
  });

  test('readAnnouncement accepts null, empty or text and requires exact key', () async {
    for (final value in [null, '', 'Weekly on Friday']) {
      serve((request) async {
        request.response.write(jsonEncode({'announcement': value}));
        await request.response.close();
      });
      expect(await api.readAnnouncement('group-1'), value);
    }
    serve((request) async {
      request.response.write(jsonEncode({'announcement': 42}));
      await request.response.close();
    });
    await expectLater(api.readAnnouncement('group-1'), throwsFormatException);
  });

  test('transferOwner sends owner-only PUT with target accountId', () async {
    serve((request) async {
      request.response.close();
    });
    await api.transferOwner('group-1', 'bob');
    expect(requests.single, {
      'method': 'PUT',
      'path': Routes.groupOwner.replaceFirst('{conversationId}', 'group-1'),
      'bearer': 'Bearer fixture-token',
      'body': {'accountId': 'bob'},
    });
  });

  test('leaveGroup sends POST with no body and does not retry host refusal', () async {
    for (final status in [200, 403]) {
      var calls = 0;
      serve((request) async {
        calls++;
        request.response.statusCode = status;
        if (status != 200) request.response.write('{"error":"forbidden"}');
        await request.response.close();
      });
      if (status == 200) {
        await api.leaveGroup('group-1');
      } else {
        await expectLater(
          api.leaveGroup('group-1'),
          throwsA(
            isA<HostRequestException>().having(
              (error) => error.failure.code,
              'failure',
              FailureCode.forbidden,
            ),
          ),
        );
        expect(calls, 1);
      }
      expect(requests.last['method'], 'POST');
      expect(
        requests.last['path'],
        Routes.groupLeave.replaceFirst('{conversationId}', 'group-1'),
      );
      expect(requests.last['body'], isNull);
    }
  });

  test('removeMember deletes the existing member route', () async {
    serve((request) async {
      request.response.close();
    });
    await api.removeMember('group-1', 'bob');
    expect(requests.single['method'], 'DELETE');
    expect(
      requests.single['path'],
      Routes.groupMember
          .replaceFirst('{conversationId}', 'group-1')
          .replaceFirst('{accountId}', 'bob'),
    );
  });

  test('setAnnouncement trims text and sends null to clear it', () async {
    serve((request) async {
      request.response.close();
    });
    await api.setAnnouncement('group-1', '  Friday standup  ');
    expect(requests.last['method'], 'PUT');
    expect(requests.last['body'], {'text': 'Friday standup'});
    await api.setAnnouncement('group-1', '   ');
    expect(requests.last['body'], {'text': null});
  });

  test('management methods validate conversation and account IDs locally', () async {
    final calls = <String>[];
    serve((request) async {
      calls.add(request.uri.path);
      await request.response.close();
    });
    for (final action in [
      () => api.listMembers(''),
      () => api.readAnnouncement(''),
      () => api.transferOwner('bad/id', 'bob'),
      () => api.transferOwner('group-1', 'bad/id'),
      () => api.leaveGroup('bad/id'),
      () => api.removeMember('group-1', 'bad/id'),
    ]) {
      await expectLater(action(), throwsFormatException);
    }
    await expectLater(api.setAnnouncement('group-1', 'x' * 2001),
        throwsFormatException);
    expect(calls, isEmpty);
  });
}
