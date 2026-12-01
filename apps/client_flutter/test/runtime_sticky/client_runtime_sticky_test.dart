import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../runtime_auth_test.dart' show Fixture;

Future<void> _replyJson(
  HttpRequest request,
  Object? body, {
  int status = 200,
}) async {
  request.response.statusCode = status;
  request.response.headers.contentType = ContentType.json;
  request.response.write(jsonEncode(body));
  await request.response.close();
}

const _ai = 'ai-1';
const _notesPath = '/api/v1/ai-profiles/$_ai/sticky-notes';

Map<String, Object?> _noteJson() => {
  'id': 'sticky-1',
  'aiAccountId': _ai,
  'conversationId': 'owner-ai-direct',
  'kind': 'todo',
  'text': '周五交报告',
  'quote': '周五要交报告',
  'sourceMessageIds': ['message-1'],
  'status': 'confirmed',
  'revision': 2,
  'boardRevision': 3,
  'dueAt': '2026-12-05T02:00:00.000Z',
  'utcOffsetMinutes': 480,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': null,
  'upgradedCommitmentId': null,
  'reminderDeliveredAt': null,
};

class _StickyHost {
  _StickyHost(this.fixture);
  final Fixture fixture;
  bool online = true;
  bool ownAiVisible = true;
  final deleteBodies = <Map<String, Object?>>[];
  final operations = <String, Map<String, Object?>>{};
  var boardRevision = 3;

  static Future<_StickyHost> start({bool signedIn = true}) async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _StickyHost(fixture);
    if (signedIn) fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<void> serve(HttpRequest request) async {
    final method = request.method;
    final path = request.uri.path;
    final body = method == 'DELETE'
        ? await utf8.decoder.bind(request).join()
        : null;
    if (body == null) await request.drain<void>();
    if (!online) {
      return fixture.reply(request, {'error': 'unavailable'}, status: 503);
    }
    if (path == Routes.hostInfo) {
      return fixture.reply(request, {'error': 'forbidden'}, status: 403);
    }
    if (path == Routes.conversations) {
      return fixture.reply(request, {
        'conversations': [
          {
            'id': 'group-1',
            'name': '群聊',
            'kind': 'group',
            'ownerAccountId': 'alice',
            'historyVisibility': 'all',
          },
        ],
      });
    }
    if (path == Routes.directConversations) {
      return fixture.reply(request, {
        'conversations': [
          {
            'id': 'direct-ai',
            'kind': 'direct',
            'accountLow': 'alice',
            'accountHigh': _ai,
            'createdAt': '2026-11-29T02:00:00.000Z',
          },
          {
            'id': 'direct-friend',
            'kind': 'direct',
            'accountLow': 'alice',
            'accountHigh': 'friend',
            'createdAt': '2026-11-29T02:00:00.000Z',
          },
        ],
      });
    }
    if (method == 'GET' && path.endsWith('/sync')) {
      return fixture.reply(request, {
        'messages': <Object?>[],
        'hasMore': false,
      });
    }
    if (path == Routes.ownAiAccounts) {
      return _replyJson(
        request,
        ownAiVisible
            ? <Object?>[
                {'accountId': _ai, 'displayName': '小鲸', 'disabled': false},
              ]
            : <Object?>[],
      );
    }
    if (path == _notesPath && method == 'GET') {
      return fixture.reply(request, {
        'items': boardRevision == 3 ? [_noteJson()] : <Object?>[],
        'boardRevision': boardRevision,
      });
    }
    if (path == _notesPath && method == 'DELETE') {
      final json = (jsonDecode(body!) as Map).cast<String, Object?>();
      deleteBodies.add(json);
      final id = json['clientOperationId'] as String;
      final existing = operations[id];
      if (existing != null) return fixture.reply(request, existing);
      if (json['expectedBoardRevision'] != boardRevision) {
        return fixture.reply(request, {'error': 'conflict'}, status: 409);
      }
      boardRevision++;
      final result = <String, Object?>{
        'clearedCount': 1,
        'boardRevision': boardRevision,
        'applied': true,
      };
      operations[id] = result;
      return fixture.reply(request, result);
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

Future<void> _open(ClientRuntime runtime) async {
  await runtime.initialize();
  runtime.reconnect?.cancel();
  await runtime.refreshConversations();
  await runtime.loadOwnAi();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'runtime creates a partitioned sticky board only for a signed-in own AI',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _StickyHost.start();
      final runtime = ClientRuntime();
      try {
        await _open(runtime);
        expect(runtime.authenticated, isTrue);
        expect(runtime.online, isTrue);
        expect(runtime.ownAiAccounts.map((ai) => ai.accountId), [_ai]);
        final repo = runtime.stickyRepositoryFor(_ai);
        expect(repo, isNotNull);
        final board = await repo!.load();
        expect(board.items.single.text, '周五交报告');
        expect(repo.offline, isFalse);
        expect(runtime.stickyApiFor(_ai), isNotNull);
        expect(runtime.stickyRepositoryFor('ai-other'), isNull);
        expect(runtime.stickyRepositoryFor('bad/id'), isNull);
        expect(runtime.stickyAiForConversation('direct-ai'), _ai);
        expect(runtime.stickyAiForConversation('direct-friend'), isNull);
        expect(runtime.stickyAiForConversation('group-1'), isNull);
        expect(runtime.stickyAiForConversation('missing'), isNull);

        // A deleted/disabled AI removes the proof and board access immediately.
        host.ownAiVisible = false;
        await runtime.loadOwnAi();
        expect(runtime.ownAiAccounts, isEmpty);
        expect(runtime.stickyRepositoryFor(_ai), isNull);
        expect(runtime.stickyAiForConversation('direct-ai'), isNull);
      } finally {
        runtime.dispose();
      }
    },
  );

  test(
    'persisted offline clear replays once after a runtime relaunch',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      final host = await _StickyHost.start();
      final first = ClientRuntime();
      try {
        await _open(first);
        final repo = first.stickyRepositoryFor(_ai)!;
        await repo.load();
        host.online = false;
        final pending = await repo.clearAll();
        expect(pending.pendingClear, isTrue);
        expect(repo.pendingClearCount, 1);
      } finally {
        first.dispose();
      }
      expect(host.deleteBodies, isEmpty);

      host.online = true;
      final second = ClientRuntime();
      try {
        await _open(second);
        expect(second.online, isTrue);
        final repo = second.stickyRepositoryFor(_ai);
        expect(repo, isNotNull);
        // The automatic refresh after session restore replays the persisted
        // queue; an explicit refresh must not duplicate it.
        await second.refreshConversations();
        final board = await repo!.load();
        expect(repo.pendingClearCount, 0);
        expect(board.items, isEmpty);
        expect(host.deleteBodies, hasLength(1));
        expect(host.deleteBodies.single['expectedBoardRevision'], 3);
        expect(
          host.deleteBodies.single['clientOperationId'],
          matches(RegExp(r'^[A-Za-z0-9_-]{1,64}$')),
        );
        await second.refreshConversations();
        expect(host.deleteBodies, hasLength(1));
      } finally {
        second.dispose();
      }
    },
  );

  test(
    'owner+own-AI direct proof is restored offline after relaunch',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _StickyHost.start();
      final first = ClientRuntime();
      try {
        await _open(first);
        expect(first.stickyAiForConversation('direct-ai'), _ai);
        final repo = first.stickyRepositoryFor(_ai)!;
        expect((await repo.load()).items, hasLength(1));
        final persisted = (await first.storage.read())!['stickyDirectMembers'];
        expect(persisted, isA<Map>());
        final memberRows = jsonEncode(persisted);
        expect(memberRows, contains('direct-ai'));
        expect(memberRows, isNot(contains('direct-friend')));
        expect(memberRows, isNot(contains('group-1')));
      } finally {
        first.dispose();
      }

      host.online = false;
      final second = ClientRuntime();
      try {
        await _open(second);
        expect(second.online, isFalse);
        expect(second.ownAiAccounts.map((ai) => ai.accountId), [_ai]);
        expect(second.stickyAiForConversation('direct-ai'), _ai);
        expect(second.stickyAiForConversation('direct-friend'), isNull);
        expect(second.stickyAiForConversation('group-1'), isNull);
        final repo = second.stickyRepositoryFor(_ai);
        expect(repo, isNotNull);
        final board = await repo!.load();
        expect(board.offline, isTrue);
        expect(board.items.single.text, '周五交报告');
      } finally {
        second.dispose();
      }
    },
  );

  testWidgets(
    'offline relaunch renders the cached canonical chat sticky banner',
    timeout: const Timeout(Duration(minutes: 3)),
    (tester) async {
      final host = (await tester.runAsync(_StickyHost.start))!;
      final first = ClientRuntime();
      await tester.runAsync(() => _open(first));
      await tester.runAsync(() => first.stickyRepositoryFor(_ai)!.load());
      first.dispose();
      host.online = false;

      final second = ClientRuntime();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        second.dispose();
      });
      await tester.runAsync(() => _open(second));
      await tester.runAsync(() => second.selectConversation('direct-ai'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPane(model: second)),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(
          const Duration(milliseconds: 10),
        ));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byKey(const Key('chat-sticky-banner')), findsOneWidget);
      expect(find.text('周五交报告'), findsOneWidget);
      expect(find.textContaining('共 1 条'), findsOneWidget);
    },
  );

  test(
    'persisted member proof for another owner is rejected after switch',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _StickyHost.start();
      final first = ClientRuntime();
      try {
        await _open(first);
        await writeClientSection(first.storage, 'stickyDirectMembers', {
          'version': 1,
          'ownerAccountId': 'bob',
          'conversations': {
            'direct-ai': ['bob', _ai],
          },
        });
      } finally {
        first.dispose();
      }

      host.online = false;
      final second = ClientRuntime();
      try {
        await _open(second);
        expect(second.authenticated, isTrue);
        expect(second.online, isFalse);
        expect(second.stickyAiForConversation('direct-ai'), isNull);
        expect(second.stickyRepositoryFor(_ai), isNotNull);
      } finally {
        second.dispose();
      }
    },
  );

  test(
    'unauthenticated runtime exposes no sticky cache or board API',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _StickyHost.start(signedIn: false);
      final runtime = ClientRuntime();
      try {
        await runtime.initialize();
        runtime.reconnect?.cancel();
        expect(runtime.authenticated, isFalse);
        expect(runtime.stickyRepositoryFor(_ai), isNull);
        expect(runtime.stickyApiFor(_ai), isNull);
        expect(host.deleteBodies, isEmpty);
      } finally {
        runtime.dispose();
      }
    },
  );
}