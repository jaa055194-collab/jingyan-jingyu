/// M2 独立验收（verify-m2）：隐藏闪照缺号与已证明删除缺号的客户端合并、
/// 分页中断后的恢复、旧快照回补与修订的交互。
///
/// 用真实 `ClientRuntime` + 真实回环 HTTP 宿主替身（差集响应包含
/// `nextAfterSeq` / `deletedSeqs` / `revisions`），不依赖实现方测试的夹具。
@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'runtime_auth_test.dart' show Fixture;

const _conversation = 'gap-group';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('同页隐藏闪照与已证明删除：可见行各一次，游标提交到扫描上界', () async {
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        // 2、4 是隐藏闪照，3 是已证明删除；可见行只有 1、5。
        0 => _page([_message(1), _message(5)], scanned: 5, deleted: [3]),
        5 => _page(const [], scanned: 5),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final first = await host.open();
    expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [1, 5]);
    expect(first.shell.lastSeqFor(_conversation), 5);
    expect(host.requests, [0]);
    first.dispose();

    final restored = await host.open();
    expect(host.requests.skip(1), [5]);
    expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [1, 5]);
    expect(restored.shell.lastSeqFor(_conversation), 5);
    expect(host.posts, 0);
  });

  test('删除序号与后续可见行在同一游标上推进', () async {
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        0 => _page([_message(1)], hasMore: true),
        // 2、3 已证明删除，4 可见：同一页里越过删除缺号。
        1 => _page([_message(4)], deleted: [2, 3]),
        4 => _page(const []),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final client = await host.open();
    expect(client.shell.messagesFor(_conversation).map((m) => m.seq), [1, 4]);
    expect(client.shell.lastSeqFor(_conversation), 4);
    expect(host.requests, [0, 1]);
    client.dispose();

    final restored = await host.open();
    expect(host.requests, [0, 1, 4]);
    expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [1, 4]);
    expect(host.posts, 0);
  });

  test('分页中途失败：已提交页不回退，重启后从断点补齐且没有重复行', () async {
    var broken = true;
    final host = await _Host.start((cursor) {
      if (broken && cursor == 1) throw const HttpException('page dropped');
      return switch (cursor) {
        0 => _page([_message(1)], hasMore: true),
        1 => _page([_message(2), _message(3)]),
        3 => _page(const []),
        _ => throw StateError('Unexpected cursor $cursor'),
      };
    });
    final first = await host.open();
    // 刷新在第 2 页失败：第一页已经原子提交，之后绝不回退游标。
    expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [1]);
    expect(first.shell.lastSeqFor(_conversation), 1);
    first.dispose();

    broken = false;
    final restored = await host.open();
    expect(restored.shell.messagesFor(_conversation).map((m) => m.seq), [
      1,
      2,
      3,
    ]);
    expect(restored.shell.lastSeqFor(_conversation), 3);
    expect(host.requests, [0, 1, 1]);
    expect(host.posts, 0);
  });

  test('旧快照：游标已覆盖但行被跳过，且修订游标已越过该行的撤回', () async {
    final recallFor3 = _message(3, body: const {'recalled': true}, revision: 5);
    final host = await _Host.start(
      (cursor) => switch (cursor) {
        0 => _page([_message(1)], hasMore: true),
        // 3 在宿主端已撤回（当前状态），4 可见；扫描上界 4；修订游标到 5。
        1 => {
          'messages': [recallFor3, _message(4)],
          'hasMore': false,
          'nextAfterSeq': 4,
          'revisions': [recallFor3],
        },
        4 => _page(const [], scanned: 4),
        _ => throw StateError('Unexpected cursor $cursor'),
      },
    );
    final first = await host.open();
    expect(first.shell.messagesFor(_conversation).map((m) => m.seq), [1, 3, 4]);
    expect(first.shell.revisionFor(_conversation), 5);
    first.dispose();

    // 复刻旧版本留下的快照：游标 4、缓存只有 1 和 4（3 被旧构建跳过），
    // 修订游标已经是 5（撤回不会再被 afterRevision 增量重放），且没有回补标记。
    final file = await _accountSnapshot(host.fixture);
    final snapshot = jsonDecode(await file.readAsString()) as Map;
    final shell = snapshot['shell'] as Map;
    shell['messages'] = [
      for (final raw in shell['messages'] as List)
        if ((raw as Map)['payload']['seq'] != 3) raw,
    ];
    shell.remove('syncGapRepair');
    await file.writeAsString(jsonEncode(snapshot), flush: true);

    final repaired = await host.open();
    expect(repaired.shell.pendingGapRepair, isFalse);
    final rows = repaired.shell.messagesFor(_conversation);
    expect(rows.map((m) => m.seq), [1, 3, 4]);
    expect(rows.singleWhere((m) => m.seq == 3).body, {
      'recalled': true,
    }, reason: '回补必须带来撤回终态，而不是撤回前的旧正文');
    expect(
      jsonEncode(rows.map((m) => m.body).toList()),
      isNot(contains('Synthetic message 3')),
    );
    expect(repaired.shell.lastSeqFor(_conversation), 4);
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

Map<String, Object?> _message(
  int seq, {
  Map<String, Object?>? body,
  int revision = 0,
}) => {
  'conversationId': _conversation,
  'seq': seq,
  'messageId': '$_conversation-$seq',
  'senderId': 'friend',
  'kind': 'text',
  'body': body ?? {'text': 'Synthetic message $seq'},
  'sentAt': '2026-12-15T00:00:00Z',
  if (revision > 0) 'revision': revision,
};

Map<String, Object?> _page(
  List<Map<String, Object?>> messages, {
  int? scanned,
  List<int> deleted = const <int>[],
  bool hasMore = false,
}) => {
  'messages': messages,
  'hasMore': hasMore,
  'nextAfterSeq': ?scanned,
  if (deleted.isNotEmpty) 'deletedSeqs': deleted,
};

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
        final Map<String, Object?> response;
        try {
          response = await page(cursor);
        } on HttpException {
          return fixture.reply(request, {'error': 'unavailable'}, status: 503);
        }
        return fixture.reply(request, response);
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}
