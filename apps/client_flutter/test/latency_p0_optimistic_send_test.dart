import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

/// P0-1 client half: the sender's own bubble must appear at once and be
/// replaced by exactly one canonical row, never duplicated or lost.
const _direct = 'direct-ai';
const _text = '延迟修复测试消息';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('own bubble is rendered before the host acknowledges the send', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.updateDraft(_text);

    final send = runtime.sendMessage();

    // Nothing has been awaited yet: the local echo is already in the list.
    final echo = runtime.messages.singleWhere((row) => row.text == _text);
    expect(echo.outgoing, isTrue);
    expect(echo.pending, isTrue);
    expect(echo.status, '发送中');
    expect(host.submissions, isEmpty);

    // The host now holds the send; the row is still local and unconfirmed.
    await host.waitForSubmit();
    expect(
      runtime.messages.singleWhere((row) => row.text == _text).pending,
      isTrue,
    );

    host.releaseAck();
    await send;

    expect(runtime.error, isNull);
    expect(runtime.messages.where((row) => row.text == _text), hasLength(1));
    final row = runtime.messages.singleWhere((r) => r.text == _text);
    expect(row.pending, isFalse);
    expect(row.status, '已发送');
    expect(row.id, 'canonical-1');
  });

  test('a host that acknowledges without a row still reconciles by sync',
      () async {
    final host = await _Host.start();
    host.acknowledgeWithoutRow = true;
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.updateDraft(_text);

    final send = runtime.sendMessage();
    expect(
      runtime.messages.singleWhere((row) => row.text == _text).pending,
      isTrue,
    );
    await host.waitForSubmit();
    host.releaseAck();
    await send;

    expect(runtime.error, isNull);
    expect(host.syncReads, greaterThan(0));
    final rows = runtime.messages.where((row) => row.text == _text);
    expect(rows, hasLength(1));
    expect(rows.single.pending, isFalse);
    expect(rows.single.id, 'canonical-1');
  });

  test('an offline send keeps one queued row and no duplicate echo', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    host.online = false;
    await runtime.refreshConversations();
    expect(runtime.online, isFalse);

    runtime.updateDraft(_text);
    await runtime.sendMessage();

    final rows = runtime.messages.where((row) => row.text == _text);
    expect(rows, hasLength(1));
    expect(rows.single.status, '等待补传');
    expect(rows.single.pending, isTrue);
    expect(runtime.queuedCount, 1);
    expect(host.submissions, isEmpty);
  });

  test('a permanently failed send shows a retry that keeps its clientMsgId',
      () async {
    final host = await _Host.start();
    host.failSubmit = true;
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.updateDraft(_text);

    await runtime.sendMessage();

    final failed = runtime.messages.singleWhere((row) => row.text == _text);
    expect(failed.status, '发送失败');
    expect(failed.retryable, isTrue);
    expect(failed.clientMsgId, isNotNull);
    expect(runtime.shell.outbox.items, isEmpty);

    host.failSubmit = false;
    final retry = runtime.retryFailedMessage(failed.clientMsgId!);
    await host.waitForSubmit();
    host.releaseAck();
    await retry;

    expect(runtime.error, isNull);
    expect(host.submissions, hasLength(2));
    expect(
      host.submissions.first,
      host.submissions.last,
      reason: 'a retry must reuse the host idempotency key',
    );
    final rows = runtime.messages.where((row) => row.text == _text);
    expect(rows, hasLength(1));
    expect(rows.single.pending, isFalse);
    expect(rows.single.status, '已发送');
  });

  test('a mention send shows its bubble at once and still reconciles', () async {
    final host = await _Host.start(group: true);
    final runtime = await host.open();
    await runtime.selectConversation(_direct);
    runtime.updateDraft(_text);

    final send = runtime.sendMentionedMessage(
      conversationId: _direct,
      expectedDraft: _text,
      aiAccountId: 'ai-1',
    );
    final echo = runtime.messages.singleWhere((row) => row.text == _text);
    expect(echo.pending, isTrue);
    expect(echo.status, '发送中');

    await host.waitForSubmit();
    host.releaseAck();
    await send;

    expect(runtime.error, isNull);
    expect(runtime.messages.where((row) => row.text == _text), hasLength(1));
    expect(
      runtime.messages.singleWhere((r) => r.text == _text).pending,
      isFalse,
    );
  });
}

class _Host {
  _Host(this.fixture);

  final Fixture fixture;
  bool online = true;
  bool failSubmit = false;
  bool acknowledgeWithoutRow = false;
  bool group = false;
  final submissions = <String>[];
  final _messages = <String, Map<String, Object?>>{};
  final _holds = <Completer<void>>[];
  final _waiters = <Completer<void>>[];
  int syncReads = 0;

  static Future<_Host> start({bool group = false}) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture)..group = group;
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
    expect(runtime.online, isTrue);
    return runtime;
  }

  /// Completes when the host has received the next send submission.
  Future<void> waitForSubmit() {
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future.timeout(const Duration(seconds: 10));
  }

  /// Lets a held acknowledgement finish, as the host does once its own work is
  /// done.
  void releaseAck() {
    for (final hold in _holds) {
      if (!hold.isCompleted) hold.complete();
    }
    _holds.clear();
  }

  Future<void> serve(HttpRequest request) async {
    if (!online) {
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        return fixture.reply(request, {
          'conversations': [
            if (group)
              {'id': _direct, 'name': '群聊', 'ownerAccountId': 'alice'},
          ],
        });
      case ('GET', Routes.directConversations):
        return fixture.reply(request, {
          'conversations': [
            if (!group)
              {'id': _direct, 'accountLow': 'ai-1', 'accountHigh': 'alice'},
          ],
        });
      case ('POST', '/api/v1/conversations/$_direct/messages'):
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final id = body['clientMsgId'] as String;
        submissions.add(id);
        for (final waiter in _waiters) {
          if (!waiter.isCompleted) waiter.complete();
        }
        _waiters.clear();
        if (failSubmit) {
          return fixture.reply(request, {
            'error': 'invalid_argument',
          }, status: 400);
        }
        final row = _messages.putIfAbsent(id, () {
          final seq = _messages.length + 1;
          return {
            'conversationId': _direct,
            'messageId': 'canonical-$seq',
            'seq': seq,
            'senderId': 'alice',
            'kind': body['kind'],
            'body': body['body'],
            'sentAt': '2026-12-08T00:00:00Z',
          };
        });
        final hold = Completer<void>();
        _holds.add(hold);
        await hold.future;
        return fixture.reply(request, {
          if (!acknowledgeWithoutRow) 'message': row,
          'duplicate': false,
        });
      case ('GET', '/api/v1/conversations/$_direct/sync'):
        syncReads++;
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        return fixture.reply(request, {
          'messages': _messages.values
              .where((row) => (row['seq'] as int) > after)
              .toList(),
          'hasMore': false,
        });
      case ('POST', '/api/v1/conversations/$_direct/ack'):
        return fixture.reply(request, {});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}
