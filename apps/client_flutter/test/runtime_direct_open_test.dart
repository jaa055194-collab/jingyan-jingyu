import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart'
    show Fixture, initializeAndSettleRefresh, nativeLogout;

Map<String, Object?> _directRow({String id = 'direct-1'}) => {
  'id': id,
  'kind': 'direct',
  'accountLow': 'alice',
  'accountHigh': 'bob',
  'createdAt': '2026-12-08T00:00:00Z',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('open sends the documented POST, appends the mapped row and dedups', () async {
    final f = await Fixture.create();
    final directs = <Map<String, Object?>>[];
    final bodies = <Object?>[];
    f.secure = jsonEncode(f.session());
    f.serve = (r) async {
      final text = await utf8.decoder.bind(r).join();
      if (r.uri.path == Routes.hostInfo) {
        return f.reply(r, {'error': 'forbidden'}, status: 403);
      }
      if (r.method == 'POST' && r.uri.path == Routes.directConversations) {
        bodies.add(jsonDecode(text));
        directs.add(_directRow());
        return f.reply(r, directs.last);
      }
      if (r.uri.path == Routes.directConversations) {
        return f.reply(r, {'conversations': directs});
      }
      if (r.uri.path == Routes.conversations) {
        return f.reply(r, {'conversations': []});
      }
      if (r.uri.path.endsWith('/sync')) {
        return f.reply(r, {'messages': [], 'hasMore': false});
      }
      return f.reply(r, {});
    };
    final runtime = ClientRuntime();
    try {
      await initializeAndSettleRefresh(runtime);
      runtime.reconnect?.cancel();
      expect(runtime.conversations, isEmpty);

      final id = await runtime.openDirectConversation('bob');
      expect(id, 'direct-1');
      expect(bodies.single, {'accountId': 'bob'});
      expect(runtime.conversations.single.id, 'direct-1');
      expect(runtime.conversations.single.kind, 'direct');
      expect(runtime.conversations.single.title, '私聊');
      expect(runtime.error, isNull);

      // Reopening the same friend never produces a duplicate row; the host
      // stays authoritative for the open itself.
      final again = await runtime.openDirectConversation('bob');
      expect(again, 'direct-1');
      expect(bodies.length, 2);
      expect(runtime.conversations.length, 1);
    } finally {
      runtime.dispose();
      await f.cleanup();
    }
  });

  test('a refused open reports a readable reason and fabricates no row', () async {
    var status = 403;
    final f = await Fixture.create();
    var posts = 0;
    f.secure = jsonEncode(f.session());
    f.serve = (r) async {
      await r.drain<void>();
      if (r.uri.path == Routes.hostInfo) {
        return f.reply(r, {'error': 'forbidden'}, status: 403);
      }
      if (r.method == 'POST' && r.uri.path == Routes.directConversations) {
        posts++;
        if (status == 403) {
          return f.reply(r, {'error': 'forbidden'}, status: 403);
        }
        return f.reply(r, {'error': 'not_found'}, status: 404);
      }
      if (r.uri.path == Routes.directConversations) {
        return f.reply(r, {'conversations': const []});
      }
      if (r.uri.path == Routes.conversations) {
        return f.reply(r, {'conversations': []});
      }
      if (r.uri.path.endsWith('/sync')) {
        return f.reply(r, {'messages': [], 'hasMore': false});
      }
      return f.reply(r, {});
    };
    final runtime = ClientRuntime();
    try {
      await initializeAndSettleRefresh(runtime);
      runtime.reconnect?.cancel();

      await expectLater(
        runtime.openDirectConversation('stranger'),
        throwsA(
          isA<DirectChatOpenException>().having(
            (error) => error.message,
            'message',
            contains('无权限'),
          ),
        ),
      );
      expect(runtime.conversations, isEmpty);

      // A non-friend target is refused by the host with a readable reason too.
      status = 404;
      await expectLater(
        runtime.openDirectConversation('ghost'),
        throwsA(
          isA<DirectChatOpenException>().having(
            (error) => error.message,
            'message',
            contains('好友'),
          ),
        ),
      );
      expect(runtime.conversations, isEmpty);
      expect(posts, 2);
    } finally {
      runtime.dispose();
      await f.cleanup();
    }
  });

  test('an unauthenticated session refuses before any request', () async {
    final f = await Fixture.create();
    var posts = 0;
    f.serve = (r) async {
      await r.drain<void>();
      if (r.method == 'POST' && r.uri.path == Routes.directConversations) {
        posts++;
      }
      return f.reply(r, {'error': 'unavailable'}, status: 503);
    };
    final runtime = ClientRuntime();
    try {
      await runtime.initialize();
      runtime.reconnect?.cancel();
      expect(runtime.authenticated, isFalse);

      await expectLater(
        runtime.openDirectConversation('bob'),
        throwsA(
          isA<DirectChatOpenException>().having(
            (error) => error.message,
            'message',
            contains('连接宿主'),
          ),
        ),
      );
      expect(posts, 0);
      expect(runtime.conversations, isEmpty);
    } finally {
      runtime.dispose();
      await f.cleanup();
    }
  });

  test('an unknown open failure asks for a refresh without fabricating a row', () async {
    final f = await Fixture.create();
    f.secure = jsonEncode(f.session());
    f.serve = (r) async {
      await r.drain<void>();
      if (r.uri.path == Routes.hostInfo) {
        return f.reply(r, {'error': 'forbidden'}, status: 403);
      }
      if (r.method == 'POST' && r.uri.path == Routes.directConversations) {
        return f.reply(r, {'error': 'unavailable'}, status: 503);
      }
      if (r.uri.path == Routes.directConversations) {
        return f.reply(r, {'conversations': const []});
      }
      if (r.uri.path == Routes.conversations) {
        return f.reply(r, {'conversations': []});
      }
      if (r.uri.path.endsWith('/sync')) {
        return f.reply(r, {'messages': [], 'hasMore': false});
      }
      return f.reply(r, {});
    };
    final runtime = ClientRuntime();
    try {
      await initializeAndSettleRefresh(runtime);
      runtime.reconnect?.cancel();

      await expectLater(
        runtime.openDirectConversation('bob'),
        throwsA(
          isA<DirectChatOpenException>().having(
            (error) => error.message,
            'message',
            contains('刷新会话'),
          ),
        ),
      );
      expect(runtime.conversations, isEmpty);
    } finally {
      runtime.dispose();
      await f.cleanup();
    }
  });

  test('a late open response after logout publishes nothing', () async {
    final f = await Fixture.create();
    final started = Completer<void>();
    final release = Completer<void>();
    f.secure = jsonEncode(f.session());
    f.serve = (r) async {
      await r.drain<void>();
      if (r.uri.path == Routes.hostInfo) {
        return f.reply(r, {'error': 'forbidden'}, status: 403);
      }
      if (r.method == 'POST' && r.uri.path == Routes.directConversations) {
        started.complete();
        await release.future;
        try {
          await f.reply(r, _directRow());
        } catch (_) {}
        return;
      }
      if (r.uri.path == Routes.directConversations) {
        return f.reply(r, {'conversations': const []});
      }
      if (r.uri.path == Routes.conversations) {
        return f.reply(r, {'conversations': []});
      }
      if (r.uri.path.endsWith('/sync')) {
        return f.reply(r, {'messages': [], 'hasMore': false});
      }
      return f.reply(r, {});
    };
    final runtime = ClientRuntime();
    try {
      await initializeAndSettleRefresh(runtime);
      runtime.reconnect?.cancel();
      final work = runtime.openDirectConversation('bob');
      await started.future;
      await nativeLogout();
      release.complete();
      expect(await work, isNull);
      expect(runtime.conversations.where((c) => c.id == 'direct-1'), isEmpty);
    } finally {
      if (!release.isCompleted) release.complete();
      runtime.dispose();
      await f.cleanup();
    }
  });
}
