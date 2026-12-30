import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _read = 'read-group';
const _unread = 'unread-group';

/// The host already owns ack persistence and clamping; this test host only
/// records what the client actually sent so the client contract stays explicit.
class _Host {
  _Host(this.fixture, this.pages);
  final Fixture fixture;
  final Map<String, List<Map<String, Object?>>> pages;
  final acks = <(String, Object?)>[];
  final syncs = <(String, int)>[];
  final posts = <(String, Object?)>[];

  /// Set to hold an ack response open so a test can race a lock against it.
  Future<void> Function()? beforeAckReply;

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
      // R3/N2: received receipts are background delivery evidence; they are
      // neither message posts nor read ACKs and must not inflate the
      // `posts`/`acks` assertions below.
      if (path == Routes.pushReceipts) {
        return fixture.reply(request, _pushReceiptResults(body));
      }
      posts.add((path, body));
      if (path.endsWith('/ack')) {
        acks.add((path, body));
        await beforeAckReply?.call();
        final requested = (body as Map)['seq'];
        return fixture.reply(request, {
          'acknowledgedSeq': requested is int ? requested : 0,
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
            {'id': _read, 'name': 'A Read'},
            {'id': _unread, 'name': 'B Unread'},
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
      case '/api/v1/conversations/$_read/sync':
        return _sync(request, _read);
      case '/api/v1/conversations/$_unread/sync':
        return _sync(request, _unread);
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }

  Future<void> _sync(HttpRequest request, String conversation) async {
    final cursor = int.parse(request.uri.queryParameters['afterSeq']!);
    syncs.add((conversation, cursor));
    final rows = pages[conversation] ?? const <Map<String, Object?>>[];
    return fixture.reply(request, {
      'messages': [
        for (final row in rows)
          if ((row['seq']! as int) > cursor) row,
      ],
      'hasMore': false,
    });
  }
}

/// Acknowledges a background `/push/receipts` batch as recorded without
/// touching the test's `posts`/`acks` ledgers (R3/N2).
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

Map<String, Object?> _message(
  String conversation,
  int seq, {
  String sender = 'friend',
}) => {
  'conversationId': conversation,
  'seq': seq,
  'messageId': '$conversation-$seq',
  'senderId': sender,
  'kind': 'text',
  'body': {'text': 'Synthetic $conversation message $seq'},
  'sentAt': '2026-11-19T00:00:00Z',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  /// The host receipt is deliberately fire-and-forget so it cannot delay
  /// opening a conversation. Poll the observable outcome instead of sleeping a
  /// fixed time, which is flaky when the suite runs alongside other work.
  Future<void> waitFor(bool Function() condition, {String? reason}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out waiting${reason == null ? '' : ' for $reason'}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Waits until no further ack is expected; used to prove silence.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 300));

  test('unread counts cached messages above the read position', () async {
    final host = await _Host.start({
      _read: [_message(_read, 1), _message(_read, 2)],
      _unread: [
        _message(_unread, 1),
        _message(_unread, 2),
        _message(_unread, 3),
      ],
    });
    final runtime = await host.open();
    expect(runtime.conversations.map((c) => c.id), [_read, _unread]);
    expect(runtime.conversations.first.unread, 2);
    expect(runtime.conversations.last.unread, 3);
    expect(host.acks, isEmpty);

    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.acks.isNotEmpty, reason: 'the read receipt');
    await waitFor(
      () => runtime.shell.pendingReadReceiptFor(_read) == 0,
      reason: 'the acknowledged receipt checkpoint',
    );
    expect(runtime.shell.readSeqFor(_read), 2);
    expect(runtime.conversations.first.unread, 0);
    expect(runtime.conversations.last.unread, 3);
    expect(host.acks, hasLength(1));
    expect(host.acks.single.$1, '/api/v1/conversations/$_read/ack');
    expect(host.acks.single.$2, {'seq': 2});
    expect(host.posts, hasLength(1));
  });

  test('opening a conversation sends exactly one visible-head ack', () async {
    final host = await _Host.start({
      _read: [_message(_read, 1), _message(_read, 2)],
      _unread: const [],
    });
    final runtime = await host.open();
    expect(runtime.conversations.first.unread, 2);

    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.acks.isNotEmpty, reason: 'the read receipt');
    expect(host.acks, hasLength(1));
    expect(host.acks.single.$1, '/api/v1/conversations/$_read/ack');
    expect(host.acks.single.$2, {'seq': 2});

    // Re-selecting at the head sends nothing more.
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await settle();
    await waitFor(
      () => runtime.shell.pendingReadReceiptFor(_read) == 0,
      reason: 'the acknowledged receipt checkpoint',
    );
    expect(host.acks, hasLength(1));
    expect(runtime.conversations.first.unread, 0);
  });

  test('a message arriving after startup counts as unread', () async {
    final host = await _Host.start({
      _read: [_message(_read, 1)],
      _unread: const [],
    });
    final runtime = await host.open();
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(
      () => runtime.conversations.first.unread == 0,
      reason: 'the initial read position',
    );
    await waitFor(
      () => runtime.shell.pendingReadReceiptFor(_read) == 0,
      reason: 'the acknowledged receipt checkpoint',
    );
    expect(runtime.conversations.first.unread, 0);

    // A live row is new information; it stays unread until an explicit reopen.
    await runtime.shell.acceptMessage(
      MessageEventFrame(
        id: 'live-2',
        at: DateTime.utc(2026, 11, 20),
        conversationId: _read,
        seq: 2,
        messageId: '$_read-2',
        senderId: 'friend',
        kind: MessageKind.text,
        body: const {'text': 'live'},
        sentAt: DateTime.utc(2026, 11, 20),
      ),
    );
    expect(runtime.conversations.first.unread, 1);
    expect(runtime.shell.readSeqFor(_read), 1);
  });

  test('re-tapping an open chat clears new arrivals with one ack', () async {
    final host = await _Host.start({
      _read: [_message(_read, 1)],
      _unread: const [],
    });
    final runtime = await host.open();
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(() => host.acks.length == 1, reason: 'the first receipt');
    expect(host.acks, hasLength(1));
    expect(runtime.conversations.first.unread, 0);

    // A message arrives while the chat is already open.
    await runtime.shell.acceptMessage(
      MessageEventFrame(
        id: 'live-2',
        at: DateTime.utc(2026, 11, 20),
        conversationId: _read,
        seq: 2,
        messageId: '$_read-2',
        senderId: 'friend',
        kind: MessageKind.text,
        body: const {'text': 'live'},
        sentAt: DateTime.utc(2026, 11, 20),
      ),
    );
    expect(runtime.conversations.first.unread, 1);

    // Explicitly tapping the conversation again clears it and reports the new
    // head exactly once; further taps at the head stay silent.
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(
      () => host.acks.length == 2 && runtime.conversations.first.unread == 0,
      reason: 'the re-tap receipt and cleared badge',
    );
    await waitFor(
      () => runtime.shell.pendingReadReceiptFor(_read) == 0,
      reason: 'the acknowledged receipt checkpoint',
    );
    expect(runtime.conversations.first.unread, 0);
    expect(host.acks, hasLength(2));
    expect(host.acks.last.$2, {'seq': 2});

    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await settle();
    expect(host.acks, hasLength(2));
  });

  test('own messages never count as unread', () async {
    final host = await _Host.start({
      // 'alice' is the connected account in the fixture session.
      _read: [_message(_read, 1, sender: 'alice')],
      _unread: [_message(_unread, 1)],
    });
    final runtime = await host.open();
    expect(runtime.connectedAccountId, 'alice');
    expect(runtime.conversations.first.unread, 0);
    expect(runtime.conversations.last.unread, 1);
  });

  test('empty conversation opens without inventing unread or an ack', () async {
    final host = await _Host.start({_read: const [], _unread: const []});
    final runtime = await host.open();
    expect(runtime.conversations.every((c) => c.unread == 0), isTrue);

    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await settle();
    expect(runtime.shell.readSeqFor(_read), 0);
    expect(host.acks, isEmpty);
  });

  test('ack failure is silent, keeps reading usable, and only retries on a later refresh', () async {
    final host = await _Host.start({
      _read: [_message(_read, 1)],
      _unread: const [],
    });
    final runtime = await host.open();
    var ackAttempts = 0;
    host.fixture.serve = (request) async {
      if (request.method == 'POST') {
        ackAttempts++;
        await request.drain<void>();
        return host.fixture.reply(request, {
          'error': 'unavailable',
        }, status: 503);
      }
      return host.serve(request);
    };
    runtime.setChatVisible(true);
    await runtime.selectConversation(_read);
    await waitFor(
      () => ackAttempts == 1,
      reason: 'the rejected ack to be attempted',
    );
    expect(ackAttempts, 1);
    expect(runtime.error, isNull);
    expect(runtime.locked, isFalse);
    expect(runtime.conversations.first.unread, 0);
    expect(runtime.shell.readSeqFor(_read), 1);

    // Reading still works after a rejected ack; this test never refreshes, so
    // the pending receipt waits for a later refresh instead of retrying here.
    await runtime.selectConversation(_unread);
    await settle();
    expect(ackAttempts, 1);
    expect(runtime.messages, isEmpty);
  });

  test(
    'lock during the in-flight ack writes nothing further and stays silent',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final host = await _Host.start({
        _read: [_message(_read, 1)],
        _unread: const [],
      });
      final runtime = await host.open();
      await runtime.setAppLock(true, '1234');
      expect(runtime.appLockEnabled, isTrue);
      expect(runtime.locked, isFalse);
      final shellFile = runtime.storageFile!.file;
      // Hold the ack response so the lock lands while the receipt is genuinely
      // in flight; `acks` records it, so this is not vacuous.
      host.beforeAckReply = () async {
        if (!started.isCompleted) started.complete();
        await release.future;
      };
      runtime.setChatVisible(true);
      await runtime.selectConversation(_read);
      await started.future.timeout(const Duration(seconds: 5));
      expect(host.acks, hasLength(1));
      final beforeLock = await shellFile.readAsString();
      // The resume target must already be durable while unlocked. Even a
      // preference write after the lifecycle lock would violate this guard.
      expect(jsonDecode(beforeLock)['lastHostConversation'], _read);
      expect(runtime.shell.readSeqFor(_read), 1);

      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(runtime.locked, isTrue);
      release.complete();
      await settle();
      expect(runtime.error, isNull);
      // While locked no further local write happens; the accepted receipt was
      // remembered in memory, so unlocking clears the pending value through the
      // post-unlock refresh without sending a second receipt.
      expect(await shellFile.readAsString(), beforeLock);
      expect(host.acks, hasLength(1));
      // Let the native PIN check succeed so the post-unlock refresh really runs
      // (the generic fixture answers every unknown channel method with null).
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('jingyu/platform'),
            (call) async => switch (call.method) {
              'unlockPin' => (call.arguments as Map)['pin'] == '1234',
              _ => null,
            },
          );
      await runtime.unlock('1234');
      expect(runtime.error, isNull);
      expect(runtime.locked, isFalse);
      await waitFor(
        () => runtime.shell.pendingReadReceiptFor(_read) == 0,
        reason: 'the accepted receipt to be cleared after unlock',
      );
      await settle();
      expect(host.acks, hasLength(1));
    },
  );
}
