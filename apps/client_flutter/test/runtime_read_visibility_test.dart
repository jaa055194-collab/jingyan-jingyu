import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _chat = 'visible-chat';
const _other = 'other-chat';

/// M2 已读只在实际可见时推进：选择、后台/隐藏同步、可见新消息、恢复前台。
Map<String, Object?> _message(String conversation, int seq) => {
  'conversationId': conversation,
  'seq': seq,
  'messageId': '$conversation-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': {'text': 'message $seq'},
  'sentAt': '2026-11-19T00:00:00Z',
};

class _Host {
  _Host(this.fixture, this.pages);

  final Fixture fixture;
  final Map<String, List<Map<String, Object?>>> pages;
  final acks = <(String, int)>[];

  static Future<_Host> start(
    Map<String, List<Map<String, Object?>>> pages,
  ) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    fixture.secure = jsonEncode(fixture.session());
    final host = _Host(fixture, pages);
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
    final path = request.uri.path;
    if (request.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      if (path.endsWith('/ack')) {
        acks.add((path.split('/')[4], (body as Map)['seq'] as int));
        return fixture.reply(request, {'acknowledgedSeq': body['seq']});
      }
      return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
    await request.drain<void>();
    switch (path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {
          'conversations': [
            {'id': _chat, 'name': 'Visible Chat'},
            {'id': _other, 'name': 'Other Chat'},
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
    }
    if (path.startsWith('/api/v1/conversations/') && path.endsWith('/sync')) {
      final conversation = path.split('/')[4];
      final after = int.parse(request.uri.queryParameters['afterSeq']!);
      final rows = pages[conversation] ?? const <Map<String, Object?>>[];
      return fixture.reply(request, {
        'messages': [
          for (final row in rows)
            if ((row['seq']! as int) > after) row,
        ],
        'hasMore': false,
      });
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

Future<void> _waitFor(bool Function() condition, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 250));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'selection alone is not reading: only a visible chat advances and reports',
    () async {
      final host = await _Host.start({
        _chat: [_message(_chat, 1), _message(_chat, 2)],
        _other: <Map<String, Object?>>[],
      });
      final runtime = await host.open();

      // A headless selection (chat surface not on screen) must not read.
      await runtime.selectConversation(_chat);
      await _settle();
      expect(runtime.shell.readSeqFor(_chat), 0);
      expect(host.acks, isEmpty);

      // The chat actually becomes visible: read and receipt advance once.
      runtime.setChatVisible(true);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 2);
      await _waitFor(() => host.acks.length == 1);
      expect(host.acks.single, (_chat, 2));

      // Backgrounded: new rows sync in, but read must not move.
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.pages[_chat]!.add(_message(_chat, 3));
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_chat) == 3);
      expect(runtime.shell.readSeqFor(_chat), 2);
      expect(host.acks, hasLength(1));

      // Even an explicit selection while backgrounded is not visible reading.
      await runtime.selectConversation(_chat);
      await _settle();
      expect(runtime.shell.readSeqFor(_chat), 2);
      expect(host.acks, hasLength(1));

      // Resuming with the chat on screen catches up to what the user can see.
      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 3);
      await _waitFor(() => host.acks.length == 2);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);
      expect(host.acks.last, (_chat, 3));
    },
  );

  test(
    'a row arriving while the chat is visible advances read and receipt',
    () async {
      final host = await _Host.start({
        _chat: [_message(_chat, 1)],
        _other: <Map<String, Object?>>[],
      });
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_chat);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 1);
      await _waitFor(() => host.acks.length == 1);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);

      host.pages[_chat]!.add(_message(_chat, 2));
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_chat) == 2);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 2);
      await _waitFor(() => host.acks.length == 2);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);
      expect(host.acks.last, (_chat, 2));
      expect(runtime.conversations.firstWhere((c) => c.id == _chat).unread, 0);
    },
  );

  test(
    'a hidden conversation keeps its unread while another chat is visible',
    () async {
      final host = await _Host.start({
        _chat: [_message(_chat, 1)],
        _other: <Map<String, Object?>>[],
      });
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_chat);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 1);
      await _waitFor(() => host.acks.length == 1);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);

      host.pages[_other]!.add(_message(_other, 1));
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_other) == 1);
      expect(runtime.shell.readSeqFor(_other), 0);
      expect(runtime.conversations.firstWhere((c) => c.id == _other).unread, 1);
      expect(host.acks, hasLength(1));
    },
  );

  test(
    'hiding and re-showing the chat controls reading of new arrivals',
    () async {
      final host = await _Host.start({
        _chat: [_message(_chat, 1)],
        _other: <Map<String, Object?>>[],
      });
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_chat);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 1);
      await _waitFor(() => host.acks.length == 1);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);

      runtime.setChatVisible(false);
      host.pages[_chat]!.add(_message(_chat, 2));
      await runtime.refreshConversations();
      await _waitFor(() => runtime.shell.lastSeqFor(_chat) == 2);
      expect(runtime.shell.readSeqFor(_chat), 1);
      expect(host.acks, hasLength(1));
      expect(runtime.conversations.firstWhere((c) => c.id == _chat).unread, 1);

      // Becoming visible again reads the already-cached row and reports it.
      runtime.setChatVisible(true);
      await _waitFor(() => runtime.shell.readSeqFor(_chat) == 2);
      await _waitFor(() => host.acks.length == 2);
      await _waitFor(() => runtime.shell.pendingReadReceiptFor(_chat) == 0);
      expect(host.acks.last, (_chat, 2));
    },
  );
}
