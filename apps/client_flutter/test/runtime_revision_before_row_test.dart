import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _chat = 'revision-chat';
const _channel = MethodChannel('jingyu/platform');

/// M2「撤回早于原文」端到端：流式修订先于原文、差集修订超出本页扫描上界、
/// 以及撤回行不得把旧正文带进通知预览。
Map<String, Object?> _row(
  int seq, {
  Map<String, Object?>? body,
  int? revision,
}) => {
  'conversationId': _chat,
  'seq': seq,
  'messageId': 'm-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': body ?? {'text': 'secret-$seq'},
  'sentAt': '2026-12-15T00:00:00Z',
  'revision': ?revision,
};

class _Host {
  _Host(this.fixture, this.page);

  final Fixture fixture;
  final Map<String, Object?> Function(int afterSeq, int afterRevision) page;
  final requests = <(int, int)>[];
  final platformCalls = <MethodCall>[];
  final _sockets = <WebSocket>[];
  final hellos = <Map<String, Object?>>[];
  bool online = true;

  static Future<_Host> start(
    Map<String, Object?> Function(int afterSeq, int afterRevision) page,
  ) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    fixture.secure = jsonEncode(fixture.session());
    final host = _Host(fixture, page);
    fixture.serve = host.serve;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          host.platformCalls.add(call);
          switch (call.method) {
            case 'initialize':
              return <String, Object?>{
                'platform': 'android',
                'notificationPermission': true,
              };
            case 'getDataDirectory':
              return fixture.root.path;
            case 'readSession':
              return fixture.secure;
            case 'hasPin':
              return false;
            case 'storeSession':
              fixture.secure = (call.arguments as Map)['json'] as String;
              return null;
            case 'clearSession':
              fixture.secure = null;
              return null;
            case 'setForegroundService':
              return true;
            case 'showMessageNotification':
              return true;
            case 'cancelMessageNotifications':
              return null;
            default:
              return null;
          }
        });
    addTearDown(host.closeStreams);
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

  void closeStreams() {
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
  }

  void sendRaw(Map<String, Object?> frame) {
    final raw = jsonEncode(frame);
    for (final socket in _sockets) {
      socket.add(raw);
    }
  }

  void sendRevision(int seq, Map<String, Object?> body, int revision) {
    sendRaw({
      'v': protocolVersion,
      'type': 'message.revision',
      'id': 'rev-$seq-$revision',
      'at': '2026-12-15T00:00:00.000Z',
      'payload': _row(seq, body: body, revision: revision),
    });
  }

  void sendMessage(int seq, Map<String, Object?> body) {
    sendRaw({
      'v': protocolVersion,
      'type': 'message.event',
      'id': 'event-$seq',
      'at': '2026-12-15T00:00:00.000Z',
      'payload': _row(seq, body: body),
    });
  }

  List<MethodCall> get notifications => platformCalls
      .where((call) => call.method == 'showMessageNotification')
      .toList();

  Future<void> serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((Object? raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        if (frame['type'] == 'hello') {
          hellos.add(Map<String, Object?>.from(frame['payload'] as Map));
          socket.add(
            encodeFrame(
              ReadyFrame(
                id: frame['id'] as String,
                at: DateTime.utc(2026, 12, 15),
                serverTime: DateTime.utc(2026, 12, 15),
                hostVersion: 'test',
              ),
            ),
          );
        }
      });
      return;
    }
    if (!online) {
      await request.drain<void>();
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    await request.drain<void>();
    switch (request.uri.path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {
          'conversations': [
            {'id': _chat, 'name': 'Revision Chat'},
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
      case '/api/v1/conversations/$_chat/sync':
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        final afterRevision = int.parse(
          request.uri.queryParameters['afterRevision'] ?? '0',
        );
        requests.add((after, afterRevision));
        return fixture.reply(request, page(after, afterRevision));
      case '/api/v1/conversations/$_chat/ack':
        return fixture.reply(request, {'acknowledgedSeq': 0});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a streamed recall before the original keeps the terminal tombstone',
    () async {
      final host = await _Host.start(
        (after, afterRevision) => {'messages': <Object?>[], 'hasMore': false},
      );
      final runtime = await host.open();
      await runtime.selectConversation(_chat);
      await _waitFor(() => host.hellos.isNotEmpty, reason: 'stream handshake');

      host.sendRevision(1, const {'recalled': true}, 2);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runtime.shell.messagesFor(_chat), isEmpty);

      host.sendMessage(1, const {'text': 'secret-1'});
      await _waitFor(
        () => runtime.shell.messagesFor(_chat).isNotEmpty,
        reason: 'the original row',
      );
      expect(runtime.shell.messagesFor(_chat).single.body, {'recalled': true});
      // 引用/收藏/复制等投影同样收敛到撤回墓碑，不暴露旧正文。
      expect(runtime.messages.single.recalled, isTrue);
      expect(runtime.messages.single.text, '消息已撤回');
      expect(runtime.messages.single.copyText, isNull);
      expect(runtime.messages.single.favoriteEligible, isFalse);

      // An older edit cannot reopen the recall, and the tombstone survives a
      // restart instead of resurrecting the plaintext.
      host.sendRevision(1, const {'text': 'stale edit'}, 1);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runtime.shell.messagesFor(_chat).single.body, {'recalled': true});
      runtime.dispose();

      final restored = await host.open();
      expect(restored.shell.messagesFor(_chat).single.body, {'recalled': true});
    },
  );

  test('a streamed edit before the original caches the edited body', () async {
    final host = await _Host.start(
      (after, afterRevision) => {'messages': <Object?>[], 'hasMore': false},
    );
    final runtime = await host.open();
    await _waitFor(() => host.hellos.isNotEmpty, reason: 'stream handshake');

    host.sendRevision(1, const {'text': 'edited'}, 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    host.sendMessage(1, const {'text': 'original'});
    await _waitFor(
      () => runtime.shell.messagesFor(_chat).isNotEmpty,
      reason: 'the original row',
    );
    expect(runtime.shell.messagesFor(_chat).single.body, {'text': 'edited'});
    expect(runtime.shell.messagesFor(_chat).single.revision, 2);
  });

  test(
    'a sync revision beyond the page bound wins over a stale row and a restart',
    () async {
      final host = await _Host.start((after, afterRevision) {
        switch (after) {
          case 0:
            return {
              'messages': [_row(1), _row(2), _row(3)],
              'hasMore': true,
              'nextAfterSeq': 3,
              // seq 4 is recalled, but its row is not part of this page.
              'revisions': [
                _row(4, body: const {'recalled': true}, revision: 2),
              ],
            };
          case 3:
            // A stale read still carries the pre-recall plaintext.
            return {
              'messages': [_row(4)],
              'hasMore': false,
            };
          default:
            return {'messages': <Object?>[], 'hasMore': false};
        }
      });
      final runtime = await host.open();
      expect(runtime.shell.messagesFor(_chat).map((row) => row.seq), [
        1,
        2,
        3,
        4,
      ]);
      expect(runtime.shell.messagesFor(_chat).last.body, {'recalled': true});
      expect(runtime.shell.revisionFor(_chat), 2);
      expect(runtime.shell.lastSeqFor(_chat), 4);
      runtime.dispose();

      final restored = await host.open();
      expect(restored.shell.messagesFor(_chat).last.body, {'recalled': true});
      expect(restored.shell.revisionFor(_chat), 2);
      expect(restored.shell.lastSeqFor(_chat), 4);
    },
  );

  test(
    'a recall on a later page cancels the earlier plaintext notification',
    () async {
      final host = await _Host.start((after, afterRevision) {
        if (after == 0) {
          return {
            'messages': [_row(2)],
            'hasMore': true,
            'nextAfterSeq': 2,
          };
        }
        return {
          'messages': <Object?>[],
          'hasMore': false,
          'revisions': [
            _row(2, body: const {'recalled': true}, revision: 2),
          ],
        };
      });
      host.online = false;
      final runtime = await host.open();
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.online = true;
      await runtime.refreshConversations();
      await _waitFor(
        () => runtime.shell.messagesFor(_chat).isNotEmpty,
        reason: 'the synced row',
      );
      expect(runtime.shell.messagesFor(_chat).single.body, {'recalled': true});
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        host.notifications,
        isEmpty,
        reason: 'the later-page recall must suppress the earlier candidate',
      );
    },
  );

  test('a recalled sync row never notifies with its plaintext', () async {
    final host = await _Host.start(
      (after, afterRevision) => {
        'messages': [_row(1)],
        'hasMore': false,
        'revisions': [
          _row(1, body: const {'recalled': true}, revision: 2),
        ],
      },
    );
    host.online = false;
    final runtime = await host.open();
    expect(host.notifications, isEmpty);

    // The row and its recall arrive together while the app is backgrounded.
    runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
    host.online = true;
    await runtime.refreshConversations();
    await _waitFor(
      () => runtime.shell.messagesFor(_chat).isNotEmpty,
      reason: 'the synced row',
    );
    expect(runtime.shell.messagesFor(_chat).single.body, {'recalled': true});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      host.notifications,
      isEmpty,
      reason: 'a recalled row must not preview the removed plaintext',
    );
  });
}
