import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _group = 'cached-group';
const _direct = 'cached-direct';

Map<String, Object?> _message(String conversation, int seq, String text) => {
  'conversationId': conversation,
  'seq': seq,
  'messageId': '$conversation-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': {'text': text},
  'sentAt': '2026-11-19T00:00:00Z',
};

/// A host double whose conversation list can change and which can be taken
/// offline without shutting the HTTP listener down. That is what lets one test
/// relaunch the app against the same device snapshot while the host is down.
/// Acknowledges a background `/push/receipts` batch as recorded without
/// touching the test's `posts` ledger (R3/N2).
Map<String, Object?> _pushReceiptResults(Object? body) {
  final receipts = body is Map && body['receipts'] is List
      ? body['receipts']! as List
      : const <Object?>[];
  return {
    'results': [
      for (var i = 0; i < receipts.length; i++)
        {'index': i, 'status': 'recorded'},
    ],
  };
}

class _Host {
  _Host(this.fixture);
  final Fixture fixture;
  bool online = true;
  bool offlineAfterLogin = false;
  bool malformedConversations = false;
  List<Map<String, Object?>> groups = [
    {'id': _group, 'name': 'Group A', 'ownerAccountId': 'alice'},
  ];
  List<Map<String, Object?>> directs = [
    {'id': _direct, 'name': ''},
  ];
  final posts = <(String, Object?)>[];

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture);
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
    return runtime;
  }

  Future<void> serve(HttpRequest request) async {
    if (!online) {
      await request.drain<void>();
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    if (request.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      // R3/N2: background received receipts are delivery evidence, not message
      // posts; acknowledge them without adding to `posts`.
      if (request.uri.path == Routes.pushReceipts) {
        return fixture.reply(request, _pushReceiptResults(body));
      }
      if (request.uri.path.endsWith('/auth/login')) {
        await fixture.reply(request, {
          'deviceId': 'phone',
          'accessToken': 'access-secret',
          'refreshToken': 'refresh-secret',
        });
        if (offlineAfterLogin) online = false;
        return;
      }
      if (request.uri.path == Routes.conversations) {
        final name = (body as Map)['name'] as String;
        final row = <String, Object?>{
          'id': 'new-group',
          'name': name,
          'kind': 'group',
          'ownerAccountId': 'alice',
          'historyVisibility': 'all',
        };
        groups = [...groups, row];
        return fixture.reply(request, row);
      }
      if (request.uri.path.endsWith('/ack')) {
        final seq = (body as Map)['seq'];
        return fixture.reply(request, {
          'acknowledgedSeq': seq is int ? seq : 0,
        });
      }
      posts.add((request.uri.path, body));
      return fixture.reply(request, {
        'sequence': posts.length,
        'messageId': 'server-${posts.length}',
        'sentAt': '2026-11-19T00:00:00Z',
      });
    }
    await request.drain<void>();
    for (final row in [...groups, ...directs]) {
      final id = row['id'];
      if (id is String &&
          request.uri.path == '/api/v1/conversations/$id/sync') {
        return _sync(request, id, 'Synthetic cached message for $id');
      }
    }
    switch (request.uri.path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {
          'conversations': malformedConversations ? null : groups,
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': directs});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  Future<void> _sync(HttpRequest request, String id, String text) async {
    final after = int.parse(request.uri.queryParameters['afterSeq']!);
    return fixture.reply(request, {
      'messages': [if (after < 1) _message(id, 1, text)],
      'hasMore': false,
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'offline relaunch restores the cached conversation list and messages',
    () async {
      final host = await _Host.start();
      final first = await host.open();
      expect(first.online, isTrue);
      expect(first.conversations.map((conversation) => conversation.id), [
        _group,
        _direct,
      ]);
      await first.selectConversation(_group);
      expect(
        first.messages.single.text,
        'Synthetic cached message for $_group',
      );
      final cached = (await first.storage.read())!['conversations'] as Map;
      expect(cached['version'], 1);
      expect(
        [for (final row in cached['items'] as List) (row as Map)['id']],
        [_group, _direct],
      );
      first.dispose();

      // The host is down, but the device snapshot still has the account,
      // conversations and canonical messages.
      host.online = false;
      final second = await host.open();
      expect(second.online, isFalse);
      expect(second.conversations.map((conversation) => conversation.id), [
        _group,
        _direct,
      ]);
      final restoredDirect = second.conversations.firstWhere(
        (conversation) => conversation.id == _direct,
      );
      expect(restoredDirect.unread, 1);
      expect(restoredDirect.lastActivityAt, DateTime.utc(2026, 11, 19));
      await second.selectConversation(_group);
      expect(
        second.messages.single.text,
        'Synthetic cached message for $_group',
      );

      second.updateDraft('Synthetic offline text');
      await second.sendMessage();
      expect(second.error, isNull);
      expect(second.queuedCount, 1);
      expect(host.posts, isEmpty);

      // Reconnecting flushes the queued message and refreshes the list.
      host.online = true;
      await second.refreshConversations();
      expect(host.posts.single.$1, '/api/v1/conversations/$_group/messages');
      expect(second.queuedCount, 0);
    },
  );

  test(
    'resume one visible host conversation once, then honor explicit back',
    () async {
      final host = await _Host.start();
      final first = await host.open();
      await first.selectConversation(_direct);
      first.setChatVisible(true);
      first.didChangeAppLifecycleState(AppLifecycleState.inactive);
      for (var i = 0; i < 100; i++) {
        if ((await first.storage.read())?['lastHostConversation'] == _direct) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect((await first.storage.read())?['lastHostConversation'], _direct);
      first.dispose();
      host.online = false;
      final second = await host.open();
      expect(second.takeStartupConversation(), _direct);
      expect(second.takeStartupConversation(), isNull);
      await second.forgetStartupConversation();
      second.dispose();
      final third = await host.open();
      expect(third.takeStartupConversation(), isNull);
    },
  );

  test('authoritative removal cancels a stored conversation and clears the visible selection', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    host.directs = [];
    await runtime.refreshConversations();
    expect(runtime.selectedConversationId, isNull);
    expect(runtime.takeStartupConversation(), isNull);
    expect(runtime.messages, isEmpty);
  });

  test('a later successful refresh replaces the cached list', () async {
    final host = await _Host.start();
    final first = await host.open();
    expect(first.conversations, isNotEmpty);
    first.dispose();

    host.groups = const [];
    host.directs = const [];
    final second = await host.open();
    expect(second.conversations, isEmpty);
    second.dispose();

    host.online = false;
    final third = await host.open();
    expect(third.conversations, isEmpty);
  });

  test('a group created locally is cached by the next refresh', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.createGroup('New group');
    expect(
      runtime.conversations.map((conversation) => conversation.id),
      contains('new-group'),
    );

    // createGroup only updates the in-memory list; the cache must follow on
    // the next successful host refresh even though the visible list is equal
    // to the host's list by then.
    await runtime.refreshConversations();
    final cached = (await runtime.storage.read())!['conversations'] as Map;
    expect([
      for (final row in cached['items'] as List) (row as Map)['id'],
    ], contains('new-group'));
    runtime.dispose();

    host.online = false;
    final second = await host.open();
    expect(
      second.conversations.map((conversation) => conversation.id),
      contains('new-group'),
    );
  });

  test('a malformed conversation cache never fails offline startup', () async {
    final host = await _Host.start();
    final first = await host.open();
    await writeClientSection(first.storage, 'conversations', {
      'version': 99,
      'items': 'not-a-list',
    });
    first.dispose();

    host.online = false;
    final second = await host.open();
    expect(second.online, isFalse);
    expect(second.conversations, isEmpty);
  });

  test('a malformed duplicate row does not hide a valid cached row', () async {
    final host = await _Host.start();
    final first = await host.open();
    first.dispose();
    await writeClientSection(first.storage, 'conversations', {
      'version': 1,
      'items': [
        {'id': _group, 'title': ''},
        {'id': _group, 'title': 'Group A', 'kind': 'group'},
        {'id': _direct, 'title': '私聊', 'kind': 'direct'},
      ],
    });

    host.online = false;
    final second = await host.open();
    expect(second.conversations.map((conversation) => conversation.id), [
      _group,
      _direct,
    ]);
  });

  test(
    'a malformed host conversation list keeps the last good cache',
    () async {
      final host = await _Host.start();
      final first = await host.open();
      expect(first.conversations, isNotEmpty);
      first.dispose();

      host.malformedConversations = true;
      final second = await host.open();
      expect(second.online, isFalse);
      expect(second.conversations.map((conversation) => conversation.id), [
        _group,
        _direct,
      ]);
    },
  );

  test('a failed refresh after login keeps the restored cache', () async {
    final host = await _Host.start();
    final first = await host.open();
    expect(first.conversations, isNotEmpty);
    first.dispose();

    host.fixture.secure = null;
    host.offlineAfterLogin = true;
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.connectHost(
      host.fixture.origin,
      '',
      accountId: 'alice',
      password: 'pw',
      deviceName: 'phone',
    );
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isFalse);
    expect(
      runtime.conversations.map((conversation) => conversation.id),
      contains(_group),
    );
  });
}
