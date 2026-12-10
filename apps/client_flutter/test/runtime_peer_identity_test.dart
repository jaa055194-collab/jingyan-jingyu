import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/peer_identity.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('jingyu/platform');

/// A loopback host that answers exactly what the peer-name reads need: the
/// conversation lists, the friends list, the own-AI directory, profile
/// resolution and one persona card. Every request body is recorded so a test
/// can prove a private remark never left the device.
class Fixture {
  Fixture(this.root, this.server);
  final Directory root;
  final HttpServer server;
  String? secure;
  final List<(String method, String path, String body)> requests =
      <(String, String, String)>[];
  bool offline = false;
  bool personaMissing = false;
  String get origin => 'http://127.0.0.1:${server.port}';
  Map<String, Object?> session() => {
    'host': origin,
    'accountId': 'alice',
    'deviceId': 'phone',
    'accessToken': 'access',
    'refreshToken': 'refresh',
    'onboarded': true,
  };

  static Future<Fixture> create() async {
    final f = Fixture(
      await Directory.systemTemp.createTemp('jingyu-peer-identity-'),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'initialize':
              return <String, Object?>{};
            case 'getDataDirectory':
              return f.root.path;
            case 'readSession':
              return f.secure;
            case 'hasPin':
              return false;
            case 'storeSession':
              f.secure = (call.arguments as Map)['json'] as String;
              return null;
            case 'clearSession':
              f.secure = null;
              return null;
            default:
              return null;
          }
        });
    f.server.listen((request) async {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        // The event stream is not part of this test; refuse the upgrade
        // instead of waiting for a request body that never ends.
        await f.reply(request, {'error': 'not_found'}, status: 404);
        return;
      }
      final String body = await utf8.decoder.bind(request).join();
      final String path = request.uri.path;
      f.requests.add((request.method, path, body));
      if (f.offline) {
        await f.reply(request, {'error': 'unavailable'}, status: 503);
        return;
      }
      if (path == '/api/v1/host') {
        await f.reply(request, {'error': 'forbidden'}, status: 403);
      } else if (path == '/api/v1/conversations') {
        await f.reply(request, {'conversations': <Object?>[]});
      } else if (path == '/api/v1/direct-conversations') {
        await f.reply(request, {
          'conversations': [
            {
              'id': 'd1',
              'kind': 'direct',
              'accountLow': 'alice',
              'accountHigh': 'bob',
              'createdAt': '2026-01-01T00:00:00.000Z',
            },
            {
              'id': 'd2',
              'kind': 'direct',
              'accountLow': 'ai-1',
              'accountHigh': 'alice',
              'createdAt': '2026-01-02T00:00:00.000Z',
            },
            {
              'id': 'd3',
              'kind': 'direct',
              'accountLow': 'alice',
              'accountHigh': 'carol',
              'createdAt': '2026-01-03T00:00:00.000Z',
            },
          ],
        });
      } else if (path == '/api/v1/friends') {
        await f.reply(request, [
          {'accountId': 'bob', 'displayName': '林雾', 'state': 'friends'},
        ]);
      } else if (path == '/api/v1/accounts/me/ai') {
        await f.reply(request, [
          {'accountId': 'ai-1', 'displayName': '小鲸账户', 'disabled': false},
        ]);
      } else if (path == '/api/v1/ai-profiles/register') {
        await f.reply(request, {
          'profileId': 'profile-1',
          'accountId': 'ai-1',
          'ownerAccountId': 'alice',
        });
      } else if (path == '/api/v1/ai-profiles/profile-1/persona') {
        if (f.personaMissing) {
          await f.reply(request, {'error': 'not_found'}, status: 404);
          return;
        }
        await f.reply(request, {
          'aiId': 'profile-1',
          'version': 3,
          'locked': false,
          'layers': {
            'p0': {'name': '米粒', 'role': '朋友'},
            'p1': {'style': '温和'},
            'p2': {'mood': '平静'},
          },
        });
      } else if (path.endsWith('/sync')) {
        await f.reply(request, {'messages': <Object?>[], 'hasMore': false});
      } else {
        await f.reply(request, {'error': 'not_found'}, status: 404);
      }
    });
    return f;
  }

  Future<void> reply(
    HttpRequest r,
    Object? body, {
    int status = 200,
  }) async {
    r.response.statusCode = status;
    r.response.headers.contentType = ContentType.json;
    r.response.write(jsonEncode(body));
    await r.response.close();
  }

  Future<void> cleanup() async {
    await server.close(force: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  }
}

Future<void> _waitFor(
  ClientRuntime runtime,
  bool Function() condition,
) async {
  if (condition()) return;
  final Completer<void> done = Completer<void>();
  void listener() {
    if (!done.isCompleted && condition()) done.complete();
  }

  runtime.addListener(listener);
  try {
    await done.future.timeout(const Duration(seconds: 10));
  } finally {
    runtime.removeListener(listener);
  }
}

ShellPeer? _peer(ClientRuntime runtime, String id) => runtime.conversations
    .where((ShellConversation row) => row.id == id)
    .firstOrNull
    ?.peer;

Future<ClientRuntime> _openOnline(Fixture f) async {
  final ClientRuntime runtime = ClientRuntime();
  await runtime.initialize();
  await _waitFor(
    runtime,
    () => runtime.online && runtime.conversations.length == 3,
  );
  return runtime;
}

/// Makes the own-AI directory known and forces one name read that includes it.
Future<void> _readOwnAiNames(ClientRuntime runtime) async {
  await runtime.loadOwnAi();
  expect(runtime.error, isNull);
  await runtime.refreshConversations();
  await Future<void>.delayed(const Duration(milliseconds: 50));
  await runtime.refreshConversations();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('direct chats name their peer; a remark stays on this device', () async {
    final Fixture f = await Fixture.create();
    f.secure = jsonEncode(f.session());
    final ClientRuntime runtime = await _openOnline(f);
    try {
      // The friend name comes from the host's friends list.
      await _waitFor(runtime, () => _peer(runtime, 'd1')?.defaultName == '林雾');
      expect(_peer(runtime, 'd1')!.isAi, isFalse);
      // A peer the host does not name keeps the neutral title.
      expect(_peer(runtime, 'd3')!.defaultName, '');
      expect(
        runtime.conversations
            .firstWhere((ShellConversation row) => row.id == 'd3')
            .displayTitle,
        '私聊',
      );

      // The own-AI chat shows the persona card name, not the account name.
      await _readOwnAiNames(runtime);
      await _waitFor(runtime, () => _peer(runtime, 'd2')?.defaultName == '米粒');
      expect(_peer(runtime, 'd2')!.isAi, isTrue);

      await runtime.setPeerRemark('bob', '老林');
      expect(_peer(runtime, 'd1')!.displayName, '老林');
      expect(_peer(runtime, 'd1')!.hasRemark, isTrue);
      expect(_peer(runtime, 'd2')!.displayName, '米粒');
      expect(runtime.error, isNull);

      // An over-long remark is refused and changes nothing.
      await expectLater(
        runtime.setPeerRemark('bob', 'x' * (peerRemarkMaxCharacters + 1)),
        throwsA(isA<FormatException>()),
      );
      expect(_peer(runtime, 'd1')!.displayName, '老林');

      // Clearing brings the default name back.
      await runtime.setPeerRemark('bob', '');
      expect(_peer(runtime, 'd1')!.displayName, '林雾');
      await runtime.setPeerRemark('bob', '老林');

      // Privacy: the encrypted account snapshot carries no friend identity.
      // Only own-AI names and remarks keyed by an opaque hash are stored.
      final String snapshot = jsonEncode(await runtime.storage.read());
      expect(snapshot, isNot(contains('bob')));
      expect(snapshot, isNot(contains('carol')));
      expect(snapshot, isNot(contains('林雾')));
      expect(snapshot, contains('米粒'));
      expect(snapshot, contains('老林'));

      // Nothing private reached the host: the remark is in no request body.
      expect(
        f.requests.where((entry) => entry.$3.contains('老林')),
        isEmpty,
      );
    } finally {
      runtime.dispose();
    }

    // An offline relaunch restores the remark from this account's own
    // encrypted snapshot and the own-AI persona name from its sticky proof.
    f.offline = true;
    final ClientRuntime again = ClientRuntime();
    try {
      await again.initialize();
      expect(again.authenticated, isTrue);
      expect(
        again.conversations.map((ShellConversation row) => row.displayTitle),
        containsAll(<String>['老林', '米粒']),
      );
      expect(_peer(again, 'd1')!.hasRemark, isTrue);
      // A friend's identity is never restored: the pair is unknown until the
      // host answers again, so the remark can be shown but not edited.
      expect(_peer(again, 'd1')!.accountId, isNull);
      expect(_peer(again, 'd1')!.canEditRemark, isFalse);
      expect(_peer(again, 'd2')!.accountId, 'ai-1');
      expect(_peer(again, 'd2')!.canEditRemark, isTrue);
      // A peer with neither a remark nor a known name keeps the neutral label.
      expect(
        again.conversations
            .firstWhere((ShellConversation row) => row.id == 'd3')
            .displayTitle,
        '私聊',
      );
    } finally {
      again.dispose();
      await f.cleanup();
    }
  });

  test('an own AI without a persona card keeps its account name', () async {
    final Fixture f = await Fixture.create();
    f.secure = jsonEncode(f.session());
    f.personaMissing = true;
    final ClientRuntime runtime = await _openOnline(f);
    try {
      await _readOwnAiNames(runtime);
      await _waitFor(
        runtime,
        () => _peer(runtime, 'd2')?.defaultName == '小鲸账户',
      );
      expect(_peer(runtime, 'd2')!.isAi, isTrue);
      expect(runtime.online, isTrue);
    } finally {
      runtime.dispose();
      await f.cleanup();
    }
  });
}
