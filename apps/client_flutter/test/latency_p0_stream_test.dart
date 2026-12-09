import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

/// P0-2/P0-3 client half: the host event stream delivers a canonical row and an
/// ephemeral AI reply preview, while the foreground read stays the fallback.
const _direct = 'direct-ai';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('the stream handshakes, answers pings and delivers a canonical row',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    // Only the stream may deliver in this test: no foreground read, no refresh.
    runtime.setChatVisible(false);
    final reads = host.syncReads;

    await _waitFor(() => host.hellos.isNotEmpty);
    final hello = host.hellos.single;
    expect(hello['payload'], isA<Map>());
    final payload = hello['payload'] as Map;
    expect(payload['accountId'], 'alice');
    expect(payload['deviceId'], 'phone');
    expect(payload['lastSeq'], isA<Map>());

    host.sendFrame(
      PingFrame(id: 'hb-1', at: DateTime.utc(2026, 12, 8)),
    );
    await _waitFor(() => host.pongs.contains('hb-1'));

    host.sendFrame(
      MessageEventFrame(
        id: 'peer-1',
        at: DateTime.utc(2026, 12, 8),
        conversationId: _direct,
        seq: 1,
        messageId: 'peer-1',
        senderId: 'ai-1',
        kind: MessageKind.text,
        body: const {'text': '你好，我在。'},
        sentAt: DateTime.utc(2026, 12, 8),
      ),
    );
    await _waitFor(
      () => runtime.messages.any((row) => row.text == '你好，我在。'),
    );

    expect(runtime.messages.single.text, '你好，我在。');
    expect(host.syncReads, reads, reason: 'the push needs no history read');
  });

  test('a pushed row for an unknown conversation is left to the refresh',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);

    host.sendFrame(
      MessageEventFrame(
        id: 'other-1',
        at: DateTime.utc(2026, 12, 8),
        conversationId: 'not-visible',
        seq: 1,
        messageId: 'other-1',
        senderId: 'ai-1',
        kind: MessageKind.text,
        body: const {'text': '不该出现的行'},
        sentAt: DateTime.utc(2026, 12, 8),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(runtime.messages, isEmpty);
    expect(runtime.shell.messagesFor('not-visible'), isEmpty);
  });

  test('a streamed AI reply preview appends and ends with its canonical row',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(_delta('req-1', 'ai-1', '我在想', done: false));
    await _waitFor(
      () => runtime.messages.any((row) => row.text == '我在想'),
    );
    host.sendRaw(_delta('req-1', 'ai-1', '……', done: false));
    await _waitFor(
      () => runtime.messages.any((row) => row.text == '我在想……'),
    );
    final draft = runtime.messages.singleWhere((row) => row.aiDraft);
    expect(draft.outgoing, isFalse);
    expect(draft.status, 'AI 正在回复');
    // Preview text is never cached and never queued for sending.
    expect(runtime.shell.outbox.items, isEmpty);
    expect(runtime.shell.messagesFor(_direct), isEmpty);

    host.sendFrame(
      MessageEventFrame(
        id: 'ai-1',
        at: DateTime.utc(2026, 12, 8),
        conversationId: _direct,
        seq: 1,
        messageId: 'ai-1',
        senderId: 'ai-1',
        kind: MessageKind.text,
        body: const {'text': '我在想……'},
        sentAt: DateTime.utc(2026, 12, 8),
      ),
    );
    await _waitFor(() => !runtime.messages.any((row) => row.aiDraft));
    expect(runtime.messages.single.text, '我在想……');
    expect(runtime.messages.single.aiDraft, isFalse);
  });

  test('a start frame shows one waiting row before the first token', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(_delta('req-thinking', 'ai-1', '', done: false));
    await _waitFor(() => runtime.messages.any((row) => row.aiDraft));
    expect(runtime.messages, hasLength(1));
    final row = runtime.messages.single;
    expect(row.text, '…');
    expect(row.status, 'AI 正在思考');
    expect(row.aiDraft, isTrue);
    expect(row.aiDraftFailed, isFalse);
  });

  test('a terminal frame without an error removes the preview', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(_delta('req-done', 'ai-1', '完整回复', done: false));
    await _waitFor(() => runtime.messages.any((row) => row.aiDraft));
    host.sendRaw(_delta('req-done', 'ai-1', '', done: true));
    await _waitFor(() => !runtime.messages.any((row) => row.aiDraft));
    expect(runtime.messages, isEmpty);
  });

  test('deltas then an error frame keep a failed row with the partial text',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(_delta('req-error', 'ai-1', '半句', done: false));
    await _waitFor(() => runtime.messages.any((row) => row.aiDraft));
    host.sendRaw(
      _delta(
        'req-error',
        'ai-1',
        '',
        done: true,
        errorCode: 'modelUnavailable',
      ),
    );
    await _waitFor(
      () => runtime.messages.any((row) => row.aiDraftFailed),
    );
    expect(runtime.messages, hasLength(1));
    final row = runtime.messages.single;
    expect(row.text, '半句');
    expect(row.status, '回复失败：模型服务暂时不可用');
    expect(row.aiDraft, isTrue);
    // The host never re-dispatches a failed reply, so no retry is offered.
    expect(row.retryable, isFalse);
    expect(runtime.shell.outbox.items, isEmpty);
  });

  test('an error frame with no prior delta shows the reason as its text',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(
      _delta(
        'req-empty',
        'ai-1',
        '',
        done: true,
        errorCode: 'modelUnavailable',
      ),
    );
    await _waitFor(() => runtime.messages.any((row) => row.aiDraftFailed));
    expect(runtime.messages, hasLength(1));
    final row = runtime.messages.single;
    expect(row.text, '模型服务暂时不可用');
    expect(row.status, '回复失败');
    expect(row.aiDraft, isTrue);
  });

  test('a new attempt removes the previous failed draft', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.setChatVisible(false);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.sendRaw(
      _delta('req-old', 'ai-1', '', done: true, errorCode: 'internal'),
    );
    await _waitFor(() => runtime.messages.any((row) => row.aiDraftFailed));
    host.sendRaw(_delta('req-new', 'ai-1', '', done: false));
    await _waitFor(
      () => runtime.messages.any((row) => row.status == 'AI 正在思考'),
    );
    expect(runtime.messages, hasLength(1));
    expect(runtime.messages.single.aiDraftFailed, isFalse);
    expect(runtime.messages.single.id, 'ai-draft-req-new');
  });

  test('a dropped stream reconnects with backoff and polling keeps working',
      () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    await _waitFor(() => host.hellos.isNotEmpty);

    host.closeStreams();
    await _waitFor(() => host.hellos.length >= 2, timeout: const Duration(seconds: 8));

    // The fallback read still delivers while the stream is being restored.
    runtime.setChatVisible(true);
    host.appendPeerRow('轮询兜底');
    await _waitFor(
      () => runtime.messages.any((row) => row.text == '轮询兜底'),
      timeout: const Duration(seconds: 6),
    );
  });
}

String _delta(
  String requestId,
  String senderId,
  String delta, {
  required bool done,
  String? errorCode,
}) =>
    jsonEncode({
      'v': protocolVersion,
      'type': 'ai.reply.delta',
      'id': requestId,
      'at': DateTime.utc(2026, 12, 8).toIso8601String(),
      'payload': {
        'conversationId': _direct,
        'requestId': requestId,
        'senderId': senderId,
        'delta': delta,
        'done': done,
        'errorCode': ?errorCode,
      },
    });

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

class _Host {
  _Host(this.fixture);

  final Fixture fixture;
  final _rows = <String, List<Map<String, Object?>>>{};
  final hellos = <Map<String, Object?>>[];
  final pongs = <String>[];
  final _sockets = <WebSocket>[];
  int syncReads = 0;

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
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
    expect(runtime.online, isTrue);
    return runtime;
  }

  void sendFrame(Frame frame) {
    for (final socket in _sockets) {
      socket.add(encodeFrame(frame));
    }
  }

  void sendRaw(String raw) {
    for (final socket in _sockets) {
      socket.add(raw);
    }
  }

  void closeStreams() {
    for (final socket in _sockets) {
      socket.close();
    }
    _sockets.clear();
  }

  void appendPeerRow(String text) {
    final rows = _rows.putIfAbsent(_direct, () => []);
    rows.add({
      'conversationId': _direct,
      'messageId': 'poll-${rows.length + 1}',
      'seq': rows.length + 1,
      'senderId': 'ai-1',
      'kind': MessageKind.text.wire,
      'body': {'text': text},
      'sentAt': '2026-12-08T00:00:00Z',
    });
  }

  Future<void> serve(HttpRequest request) async {
    if (WebSocketTransformer.isUpgradeRequest(request) &&
        request.uri.path == Routes.stream) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.listen((raw) {
        if (raw is! String) return;
        final Map<String, Object?> frame;
        try {
          frame = Map<String, Object?>.from(jsonDecode(raw) as Map);
        } on Object {
          return;
        }
        switch (frame['type']) {
          case 'hello':
            hellos.add(frame);
            socket.add(
              encodeFrame(
                ReadyFrame(
                  id: frame['id'] as String,
                  at: DateTime.utc(2026, 12, 8),
                  serverTime: DateTime.utc(2026, 12, 8),
                  hostVersion: 'test',
                ),
              ),
            );
          case 'pong':
            pongs.add(frame['id'] as String);
        }
      });
      return;
    }
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        return fixture.reply(request, {'conversations': []});
      case ('GET', Routes.directConversations):
        return fixture.reply(request, {
          'conversations': [
            {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
        syncReads++;
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        return fixture.reply(request, {
          'messages': [
            for (final row in _rows[_direct] ?? const <Map<String, Object?>>[])
              if ((row['seq'] as int) > after) row,
          ],
          'hasMore': false,
        });
      case ('POST', '/api/v1/conversations/$_direct/messages'):
        return fixture.reply(request, {'duplicate': false});
      case ('POST', '/api/v1/conversations/$_direct/ack'):
        return fixture.reply(request, {});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}
