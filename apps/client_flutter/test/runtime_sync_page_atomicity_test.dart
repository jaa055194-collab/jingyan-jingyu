import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _conversation = 'gap-group';

/// P0-01: a page whose hidden flash rows leave a real sequence gap must commit
/// every visible row together with the page's scanned cursor.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a filtered page stores every visible row and survives a restart',
    () async {
      final host = await _Host.start(
        (cursor) => switch (cursor) {
          0 => _page([_message(1)], hasMore: true),
          1 => _page([_message(3), _message(4)], scanned: 4),
          4 => _page(const [], scanned: 4),
          _ => throw StateError('Unexpected cursor $cursor'),
        },
      );
      final first = await host.open();
      expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [
        1,
        3,
        4,
      ]);
      expect(first.shell.lastSeqFor(_conversation), 4);
      expect(host.requests, [0, 1]);
      first.dispose();

      // The host still holds row 4; a restart must not ask for it again and
      // must still show it from the snapshot.
      final restored = await host.open();
      expect(host.requests.skip(2), [4]);
      expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [
        1,
        3,
        4,
      ]);
      expect(restored.shell.lastSeqFor(_conversation), 4);
      expect(host.posts, 0);
    },
  );

  test('a page with several gaps keeps every visible row once', () async {
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        0 => _page([_message(2), _message(5), _message(7)], scanned: 7),
        7 => _page(const [], scanned: 7),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final client = await host.open();
    expect(client.shell.messagesFor(_conversation).map((m) => m.seq), [
      2,
      5,
      7,
    ]);
    expect(client.shell.lastSeqFor(_conversation), 7);
    expect(host.posts, 0);
  });

  test('a fully hidden page commits its scanned cursor', () async {
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        0 => _page([_message(1)], hasMore: true),
        1 => _page(const [], scanned: 6),
        6 => _page(const [], scanned: 6),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final first = await host.open();
    expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [1]);
    expect(first.shell.lastSeqFor(_conversation), 6);
    expect(host.requests, [0, 1]);
    first.dispose();

    final restored = await host.open();
    expect(host.requests.skip(2), [6]);
    expect(restored.shell.lastSeqFor(_conversation), 6);
    expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [1]);
    expect(host.posts, 0);
  });

  test(
    'a scan cap that still has data reports more and keeps advancing',
    () async {
      final host = await _Host.start(
        (cursor) => switch (cursor) {
          0 => _page(const [], scanned: 4, hasMore: true),
          4 => _page([_message(6)], scanned: 6),
          6 => _page(const [], scanned: 6),
          _ => throw StateError('Unexpected cursor $cursor'),
        },
      );
      final client = await host.open();
      expect(host.requests, [0, 4]);
      expect(client.shell.messagesFor(_conversation).map((m) => m.seq), [6]);
      expect(client.shell.lastSeqFor(_conversation), 6);
      expect(host.posts, 0);
    },
  );

  test(
    'a pagination interruption resumes from the committed page on restart',
    () async {
      var failTail = true;
      final host = await _Host.start((cursor) {
        if (failTail && cursor == 4) {
          return {'error': 'unavailable'};
        }
        return switch (cursor) {
          0 => _page([_message(1)], hasMore: true),
          1 => _page([_message(3), _message(4)], scanned: 4, hasMore: true),
          4 => _page([_message(5)], scanned: 5),
          5 => _page(const [], scanned: 5),
          _ => throw StateError('Unexpected cursor $cursor'),
        };
      });
      final first = await host.open();
      // The tail page failed: only the finished pages are committed, with every
      // visible row exactly once and no hidden row invented.
      expect(first.online, isFalse);
      expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [
        1,
        3,
        4,
      ]);
      expect(first.shell.lastSeqFor(_conversation), 4);
      first.dispose();

      failTail = false;
      final restored = await host.open();
      expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [
        1,
        3,
        4,
        5,
      ]);
      expect(restored.shell.lastSeqFor(_conversation), 5);
      // First run resumed 0 → 1 → 4 and failed on the tail; the restart resumes
      // exactly at the committed cursor 4 and finishes in one page.
      expect(host.requests, [0, 1, 4, 4]);
      expect(host.posts, 0);
    },
  );

  test('a pre-fix snapshot backfills the row an older build skipped', () async {
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        0 => _page([_message(1)], hasMore: true),
        1 => _page([_message(3), _message(4)], scanned: 4),
        3 => _page([_message(4)], scanned: 4),
        4 => _page(const [], scanned: 4),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final first = await host.open();
    expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [1, 3, 4]);
    first.dispose();

    // Reproduce the pre-fix snapshot on disk: the cursor already covers row 4
    // but the row itself was dropped, and the backfill marker is absent.
    final file = await _accountSnapshot(host.fixture);
    final snapshot = jsonDecode(await file.readAsString()) as Map;
    final shell = snapshot['shell'] as Map;
    shell['messages'] = [
      for (final raw in shell['messages'] as List)
        if ((raw as Map)['payload']['seq'] != 4) raw,
    ];
    shell.remove('syncGapRepair');
    expect(shell.containsKey('syncGapRepair'), isFalse);
    await file.writeAsString(jsonEncode(snapshot), flush: true);

    final repaired = await host.open();
    expect(repaired.shell.pendingGapRepair, isFalse);
    expect(repaired.shell.messagesFor(_conversation).map((m) => m.seq), [
      1,
      3,
      4,
    ]);
    expect(repaired.shell.lastSeqFor(_conversation), 4);
    expect(host.requests, [0, 1, 1, 3, 4]);

    // The repair is one-time: the next launch only runs the ordinary sync.
    repaired.dispose();
    final restored = await host.open();
    expect(host.requests, [0, 1, 1, 3, 4, 4]);
    expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [
      1,
      3,
      4,
    ]);
    expect(host.posts, 0);
  });
}

Future<File> _accountSnapshot(Fixture fixture) async {
  final files = await Directory('${fixture.root.path}/accounts')
      .list()
      .where(
        (entry) =>
            entry is File &&
            entry.path.endsWith('.json') &&
            !entry.path.endsWith('index.json'),
      )
      .toList();
  return files.single as File;
}

Map<String, Object?> _message(int seq) => {
  'conversationId': _conversation,
  'seq': seq,
  'messageId': '$_conversation-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': {'text': 'Synthetic message $seq'},
  'sentAt': '2026-12-15T00:00:00Z',
};

Map<String, Object?> _page(
  List<Map<String, Object?>> messages, {
  int? scanned,
  bool hasMore = false,
}) => {'messages': messages, 'hasMore': hasMore, 'nextAfterSeq': ?scanned};

/// Acknowledges a background `/push/receipts` batch as recorded without
/// touching the test's `posts`/`requests` ledgers (R3/N2).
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
  _Host(this.fixture, this.page);

  final Fixture fixture;
  final FutureOr<Map<String, Object?>> Function(int cursor) page;
  final requests = <int>[];
  var posts = 0;

  static Future<_Host> start(
    FutureOr<Map<String, Object?>> Function(int cursor) page,
  ) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    fixture.secure = jsonEncode(fixture.session());
    final host = _Host(fixture, page);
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
    // R3/N2: background push receipts are delivery evidence, not message posts
    // or read ACKs; acknowledge them without inflating `posts`.
    if (request.method == 'POST' && request.uri.path == Routes.pushReceipts) {
      try {
        final body = jsonDecode(await utf8.decoder.bind(request).join());
        return await fixture.reply(request, _pushReceiptResults(body));
      } catch (_) {
        return;
      }
    }
    final isAck = request.method == 'POST' && request.uri.path.endsWith('/ack');
    if (isAck) {
      try {
        await request.drain<void>();
      } catch (_) {
        return;
      }
      return fixture.reply(request, {'acknowledgedSeq': 0});
    }
    await request.drain<void>();
    if (request.method != 'GET') {
      posts++;
      return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
    switch (request.uri.path) {
      case Routes.hostInfo:
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case Routes.conversations:
        return fixture.reply(request, {
          'conversations': [
            {
              'id': _conversation,
              'name': 'A Group',
              'historyVisibility': 'all',
            },
          ],
        });
      case Routes.directConversations:
        return fixture.reply(request, {'conversations': []});
      case '/api/v1/conversations/$_conversation/sync':
        final cursor = int.parse(request.uri.queryParameters['afterSeq']!);
        requests.add(cursor);
        return fixture.reply(request, await page(cursor));
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}
