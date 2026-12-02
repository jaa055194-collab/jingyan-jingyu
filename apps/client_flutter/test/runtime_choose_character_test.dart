import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _avatarId = 'av7';

Map<String, Object?> _profileJson({
  required int profileRev,
  String kind = 'vrm',
  String modelId = 'whale',
}) => {
  'avatarId': _avatarId,
  'ownerId': 'alice',
  'kind': kind,
  'modelId': modelId,
  'profileRev': profileRev,
  'updatedAt': '2026-12-02T00:00:00.000Z',
};

/// Fake host for the avatar slice: conversation reads stay minimal, the two
/// mounted avatar routes echo host-shaped profiles, and every other path keeps
/// the default 404.
class _AvatarHost {
  _AvatarHost(this.fixture);

  final Fixture fixture;
  final writes = <(String, String, Map<String, Object?>)>[];
  bool online = true;
  int createStatus = 200;

  static Future<_AvatarHost> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _AvatarHost(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, online);
    return runtime;
  }

  Future<void> serve(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    var body = const <String, Object?>{};
    if (method == 'POST' || method == 'PUT') {
      final raw = await utf8.decoder.bind(request).join();
      try {
        body = (jsonDecode(raw) as Map).cast<String, Object?>();
      } on Object {
        // Keep a malformed request from failing the test as an unhandled
        // listener error; the fixture host answers 400 like the real host.
        return fixture.reply(request, {
          'error': 'invalid_argument',
        }, status: 400);
      }
    } else {
      await request.drain<void>();
    }
    if (!online) {
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return fixture.reply(request, {'error': 'forbidden'}, status: 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return fixture.reply(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return fixture.reply(request, {'conversations': <Object?>[]});
    }
    if (method == 'POST' && path == Routes.worldAvatars) {
      writes.add((method, path, body));
      if (createStatus != 200) {
        return fixture.reply(request, {
          'error': createStatus == 400 ? 'invalid_argument' : 'unavailable',
        }, status: createStatus);
      }
      return fixture.reply(
        request,
        _profileJson(
          profileRev: 1,
          kind: body['kind']! as String,
          modelId: body['modelId']! as String,
        ),
      );
    }
    final enable = RegExp(r'^/api/v1/world/avatars/([^/]+)/enable$')
        .firstMatch(path);
    if (method == 'POST' && enable != null) {
      writes.add((method, path, body));
      return fixture.reply(request, _profileJson(profileRev: 2));
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'chooseCharacter registers a VRM avatar and enables the returned revision',
    () async {
      final host = await _AvatarHost.start();
      final runtime = await host.open();

      await runtime.chooseCharacter('whale');

      expect(runtime.error, isNull);
      expect(host.writes, hasLength(2));
      expect(host.writes[0].$1, 'POST');
      expect(host.writes[0].$2, '/api/v1/world/avatars');
      expect(host.writes[0].$3, {'kind': 'vrm', 'modelId': 'whale'});
      expect(host.writes[1].$1, 'POST');
      expect(host.writes[1].$2, '/api/v1/world/avatars/$_avatarId/enable');
      expect(host.writes[1].$3, {'expectedRevision': 1});
    },
  );

  test(
    'chooseCharacter surfaces a Chinese error and never enables after a failed '
    'create',
    () async {
      final host = await _AvatarHost.start();
      host.createStatus = 503;
      final runtime = await host.open();

      await runtime.chooseCharacter('fox');

      expect(runtime.error, isNotNull);
      expect(runtime.error, contains('形象设置失败'));
      expect(runtime.error, contains('503'));
      expect(host.writes, hasLength(1));
      expect(host.writes.single.$2, '/api/v1/world/avatars');
    },
  );

  test(
    'chooseCharacter requires a live online session and sends nothing offline',
    () async {
      final host = await _AvatarHost.start();
      host.online = false;
      final runtime = await host.open();

      await runtime.chooseCharacter('cat');

      expect(runtime.error, contains('请先连接宿主并保持在线，再设置形象'));
      expect(host.writes, isEmpty);
    },
  );
}
