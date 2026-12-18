/// M2 独立验收（verify-m2）：撤回早于原文（stream 通道）与已读只在实际可见时推进。
///
/// 使用真实 `ClientRuntime` + 真实回环 HTTP/WebSocket 宿主替身：
/// * 宿主在 WebSocket 上先发 `message.revision`（撤回）再发 `message.event`
///   （携带撤回前正文的原文），客户端不得让旧正文留下或复活；
/// * 同步页返回的 `revisions` 可以包含超出本页扫描上界的 seq（行尚未入缓存），
///   修订游标不得因此越过未合并的撤回；
/// * 已读：未真正可见（应用未恢复 / 聊天界面不可见）时打开会话、收到消息都不得
///   推进本机已读或发送回执；可见打开并收到新消息时应推进并补送回执。
@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _conv = 'gap-group';
const _other = 'other-group';

Map<String, Object?> _message(
  String conv,
  int seq, {
  String sender = 'friend',
  Map<String, Object?>? body,
  int revision = 0,
}) => {
  'conversationId': conv,
  'seq': seq,
  'messageId': '$conv-$seq',
  'senderId': sender,
  'kind': 'text',
  'body': body ?? {'text': 'Synthetic $conv message $seq'},
  'sentAt': '2026-12-15T00:00:00Z',
  if (revision > 0) 'revision': revision,
};

class _Host {
  _Host(this.fixture);

  final Fixture fixture;
  final pages = <String, List<Map<String, Object?>>>{};
  final revisions = <String, List<Map<String, Object?>>>{};
  final acks = <(String, int)>[];
  final syncRequests = <(String, int, int)>[];

  /// 可选：按查询参数自定义某会话的差集页。
  final syncOverride =
      <String, Map<String, Object?> Function(Map<String, String> query)>{};

  WebSocket? socket;
  final streamReady = Completer<void>();

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    fixture.secure = jsonEncode(fixture.session());
    final host = _Host(fixture);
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
    if (path == Routes.stream) {
      final ws = await WebSocketTransformer.upgrade(request);
      socket = ws;
      ws.listen((raw) {
        if (!streamReady.isCompleted) streamReady.complete();
      });
      ws.add(
        encodeFrame(
          ReadyFrame(
            id: 'ready-1',
            at: DateTime.utc(2026, 12, 15),
            serverTime: DateTime.utc(2026, 12, 15),
            hostVersion: 'm2-verify',
          ),
        ),
      );
      return;
    }
    if (request.method == 'POST') {
      final raw = await utf8.decoder.bind(request).join();
      final body = (jsonDecode(raw) as Map).cast<String, Object?>();
      if (path.endsWith('/ack')) {
        final seq = body['seq'];
        acks.add((path, seq is int ? seq : -1));
        return fixture.reply(request, {
          'acknowledgedSeq': seq is int ? seq : 0,
        });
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
            {'id': _conv, 'name': 'A Group', 'historyVisibility': 'all'},
            {'id': _other, 'name': 'B Group', 'historyVisibility': 'all'},
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
      case '/api/v1/conversations/$_conv/sync':
        return _sync(request, _conv);
      case '/api/v1/conversations/$_other/sync':
        return _sync(request, _other);
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  Future<void> _sync(HttpRequest request, String conversation) async {
    final query = request.uri.queryParameters;
    final cursor = int.tryParse(query['afterSeq'] ?? '0') ?? 0;
    final revision = int.tryParse(query['afterRevision'] ?? '0') ?? 0;
    syncRequests.add((conversation, cursor, revision));
    final override = syncOverride[conversation];
    if (override != null) {
      return fixture.reply(request, override(query));
    }
    return fixture.reply(request, {
      'messages': [
        for (final row in pages[conversation] ?? const <Map<String, Object?>>[])
          if ((row['seq']! as int) > cursor) row,
      ],
      'hasMore': false,
      'revisions': [
        for (final row
            in revisions[conversation] ?? const <Map<String, Object?>>[])
          if ((row['revision']! as int) > revision) row,
      ],
    });
  }

  Future<void> sendStream(Frame frame) async {
    await streamReady.future.timeout(const Duration(seconds: 10));
    final ws = socket;
    if (ws == null) throw StateError('stream not connected');
    ws.add(encodeFrame(frame));
  }

  Future<void> sendRecall(
    String conv,
    int seq, {
    required int revision,
    String sender = 'friend',
  }) => sendStream(
    MessageRevisionFrame(
      id: '$conv-r$seq',
      at: DateTime.utc(2026, 12, 15, 0, 0, 1),
      conversationId: conv,
      seq: seq,
      messageId: '$conv-$seq',
      senderId: sender,
      kind: MessageKind.text,
      body: const {'recalled': true},
      sentAt: DateTime.utc(2026, 12, 15),
      revision: revision,
    ),
  );

  Future<void> sendEvent(
    String conv,
    int seq, {
    String sender = 'friend',
    Map<String, Object?>? body,
  }) => sendStream(
    MessageEventFrame(
      id: '$conv-e$seq',
      at: DateTime.utc(2026, 12, 15, 0, 0, 2),
      conversationId: conv,
      seq: seq,
      messageId: '$conv-$seq',
      senderId: sender,
      kind: MessageKind.text,
      body: body ?? {'text': 'Synthetic $conv message $seq'},
      sentAt: DateTime.utc(2026, 12, 15),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  Future<void> waitFor(
    bool Function() condition, {
    String? reason,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Map<String, Object?> bodyOf(ClientRuntime runtime, String conv, int seq) =>
      runtime.shell.messagesFor(conv).singleWhere((row) => row.seq == seq).body;

  group('撤回早于原文', () {
    test('stream 撤回先于原文：原文到达时直接落为撤回终态', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1)];
      final runtime = await host.open();
      await host.streamReady.future.timeout(const Duration(seconds: 10));

      await host.sendRecall(_conv, 2, revision: 2);
      // 给撤回事件先被处理的机会，再发原文（真实宿主中可能是迟到的 append）。
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await host.sendEvent(_conv, 2, body: {'text': 'secret plaintext'});

      await waitFor(
        () => runtime.shell.messagesFor(_conv).any((row) => row.seq == 2),
        reason: 'the late original row',
      );
      expect(bodyOf(runtime, _conv, 2), {
        'recalled': true,
      }, reason: '先到的撤回不能被迟到的原文覆盖成旧正文');
      expect(
        jsonEncode(
          runtime.shell.messagesFor(_conv).map((m) => m.body).toList(),
        ),
        isNot(contains('secret plaintext')),
      );

      // 重启后依然不能复活旧正文。
      runtime.dispose();
      final restored = await host.open();
      expect(bodyOf(restored, _conv, 2), {'recalled': true});
    });

    test('同步页修订超出本页扫描上界：游标不得越过未合并的撤回', () async {
      final host = await _Host.start();
      host.pages[_conv] = [
        _message(_conv, 1),
        _message(_conv, 2),
        _message(_conv, 3),
      ];
      final recallFor3 = _message(
        _conv,
        3,
        body: const {'recalled': true},
        revision: 5,
      );
      // 第一页只返回 1、2（例如分页中断/临时页大小），但修订页已经带回了 seq 3
      // 的撤回（seq 3 在扫描上界之外，行尚未入缓存）。
      var firstPage = true;
      host.syncOverride[_conv] = (query) {
        if (firstPage) {
          firstPage = false;
          return {
            'messages': [_message(_conv, 1), _message(_conv, 2)],
            'hasMore': false,
            'revisions': [recallFor3],
          };
        }
        final cursor = int.parse(query['afterSeq']!);
        final revision = int.parse(query['afterRevision']!);
        return {
          'messages': [
            for (final row in host.pages[_conv]!)
              if ((row['seq']! as int) > cursor) row,
          ],
          'hasMore': false,
          'revisions': revision >= 5
              ? const <Map<String, Object?>>[]
              : [recallFor3],
        };
      };
      final runtime = await host.open();
      expect(runtime.shell.revisionFor(_conv), 5, reason: '同步页的修订游标按宿主返回推进');

      // 迟到的实时原文（撤回前正文）到达 seq 3。
      await host.streamReady.future.timeout(const Duration(seconds: 10));
      await host.sendEvent(_conv, 3, body: {'text': 'stale plaintext 3'});
      await waitFor(
        () => runtime.shell.messagesFor(_conv).any((row) => row.seq == 3),
        reason: 'the late row 3',
      );
      expect(bodyOf(runtime, _conv, 3), {
        'recalled': true,
      }, reason: '修订游标已到 5，afterRevision 增量补不回被丢弃的撤回');

      // 重启后宿主不再重发 rev 5（afterRevision 已到 5），缓存仍须是终态。
      runtime.dispose();
      final restored = await host.open();
      expect(bodyOf(restored, _conv, 3), {'recalled': true});
      expect(
        jsonEncode(
          restored.shell.messagesFor(_conv).map((m) => m.body).toList(),
        ),
        isNot(contains('stale plaintext 3')),
      );
    });
  });

  group('已读只在实际可见时推进', () {
    test('应用未恢复时打开会话不推进本机已读、不发回执', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1), _message(_conv, 2)];
      final runtime = await host.open();
      expect(runtime.conversations.first.unread, 2);

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await runtime.selectConversation(_conv);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(runtime.shell.readSeqFor(_conv), 0);
      expect(runtime.shell.pendingReadReceiptFor(_conv), 0);
      expect(host.acks, isEmpty);
      expect(runtime.conversations.first.unread, 2);
    });

    test('聊天界面不可见时打开会话不推进已读、不发回执', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1), _message(_conv, 2)];
      final runtime = await host.open();
      runtime.setChatVisible(false);
      await runtime.selectConversation(_conv);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(runtime.shell.readSeqFor(_conv), 0);
      expect(host.acks, isEmpty);
      expect(runtime.conversations.first.unread, 2);
    });

    test('可见打开时收到新消息：推进本机已读并补送回执', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1)];
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_conv);
      await waitFor(
        () => host.acks.length == 1 && runtime.shell.readSeqFor(_conv) == 1,
        reason: 'the initial read receipt',
      );

      await host.streamReady.future.timeout(const Duration(seconds: 10));
      await host.sendEvent(_conv, 2);
      await waitFor(
        () => runtime.shell.messagesFor(_conv).any((row) => row.seq == 2),
        reason: 'the visible arrival',
      );
      await waitFor(
        () =>
            runtime.shell.readSeqFor(_conv) == 2 &&
            runtime.shell.pendingReadReceiptFor(_conv) == 0 &&
            host.acks.length == 2,
        reason: 'visible arrival to advance read and send its receipt',
      );
      expect(host.acks.last.$2, 2);
      expect(runtime.conversations.first.unread, 0);
    });

    test('聊天界面不可见时收到新消息不推进已读、不发回执', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1)];
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_conv);
      await waitFor(
        () => host.acks.length == 1 && runtime.shell.readSeqFor(_conv) == 1,
        reason: 'the initial read receipt',
      );

      runtime.setChatVisible(false);
      await host.streamReady.future.timeout(const Duration(seconds: 10));
      await host.sendEvent(_conv, 2);
      await waitFor(
        () => runtime.shell.messagesFor(_conv).any((row) => row.seq == 2),
        reason: 'the hidden arrival',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(runtime.shell.readSeqFor(_conv), 1);
      expect(runtime.shell.pendingReadReceiptFor(_conv), 0);
      expect(host.acks, hasLength(1));
      expect(runtime.conversations.first.unread, 1);
    });

    test('后台同步收到新消息不推进已读；恢复前台可见后推进并补送', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1)];
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_conv);
      await waitFor(
        () => host.acks.length == 1 && runtime.shell.readSeqFor(_conv) == 1,
        reason: 'the initial read receipt',
      );

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      host.pages[_conv] = [_message(_conv, 1), _message(_conv, 2)];
      await runtime.refreshConversations();
      await waitFor(
        () => runtime.shell.messagesFor(_conv).any((row) => row.seq == 2),
        reason: 'the background sync arrival',
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(runtime.shell.readSeqFor(_conv), 1, reason: '后台不可见时不得推进已读');
      expect(host.acks, hasLength(1));
      expect(runtime.conversations.first.unread, 1);

      runtime.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await waitFor(
        () =>
            runtime.shell.readSeqFor(_conv) == 2 &&
            runtime.shell.pendingReadReceiptFor(_conv) == 0 &&
            host.acks.length == 2,
        reason: 'resume to advance the visible chat and send its receipt',
      );
      expect(host.acks.last.$2, 2);
      expect(runtime.conversations.first.unread, 0);
    });

    test('未打开的会话仅同步仍显示未读，且没有回执', () async {
      final host = await _Host.start();
      host.pages[_conv] = [_message(_conv, 1)];
      host.pages[_other] = [_message(_other, 1), _message(_other, 2)];
      final runtime = await host.open();
      runtime.setChatVisible(true);
      await runtime.selectConversation(_conv);
      await waitFor(
        () => host.acks.length == 1,
        reason: 'the selected conversation receipt',
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(runtime.conversations.firstWhere((c) => c.id == _other).unread, 2);
      expect(runtime.shell.readSeqFor(_other), 0);
      expect(host.acks.every((ack) => ack.$1.endsWith('/$_conv/ack')), isTrue);
    });
  });
}
