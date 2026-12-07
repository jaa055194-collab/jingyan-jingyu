import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture;
import 'support/offline_phase_fixture.dart';

const _owner = 'alice';
const _friend = 'bob';

/// Counts read-aloud playback attempts. The offline phase must not reach any
/// audio path; an overridden counter is the cheapest honest witness in a
/// headless test (the native channel fake never plays sound either).
class _CountingRuntime extends ClientRuntime {
  _CountingRuntime({super.localVault});

  int voiceCalls = 0;

  @override
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    voiceCalls++;
  }

  @override
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    voiceCalls++;
  }
}

Map<String, Object?> _momentJson({
  required String id,
  required String authorId,
  required String authorName,
  required String text,
  required int seq,
  String visibility = 'self',
}) => {
  'id': id,
  'authorId': authorId,
  'authorName': authorName,
  'visibility': visibility,
  'text': text,
  'topics': const <String>[],
  'seq': seq,
  'createdAt': '2026-11-20T08:00:00.000Z',
  'likeCount': 0,
  'commentCount': 0,
  'likedByMe': false,
  'attachmentId': null,
  'generated': false,
  'generatedLabel': null,
};

/// Synthetic host for the moments phase. It can be switched offline without
/// closing the socket, which is what lets one test relaunch the runtime against
/// the same device snapshot while the host answers 503.
class _MomentsHost {
  _MomentsHost(this.fixture);

  final Fixture fixture;
  bool online = true;

  /// Server-side feed, newest first.
  final feed = <Map<String, Object?>>[
    _momentJson(
      id: 'moment-owner-1',
      authorId: _owner,
      authorName: '小鲸',
      text: '本人动态',
      seq: 1,
    ),
    _momentJson(
      id: 'moment-friend-1',
      authorId: _friend,
      authorName: '好友',
      text: '好友动态',
      seq: 2,
      visibility: 'friends',
    ),
  ];

  final posts = <Map<String, Object?>>[];
  final postsByClientId = <String, Map<String, Object?>>{};
  var _nextMoment = 1;
  var _nextSeq = 3;

  static Future<_MomentsHost> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _MomentsHost(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<void> serve(HttpRequest request) async {
    final method = request.method;
    final path = request.uri.path;
    String? body;
    if (method == 'POST' || method == 'PUT') {
      body = await utf8.decoder.bind(request).join();
    } else {
      await request.drain<void>();
    }
    if (!online) {
      return replyJson(request, {'error': 'unavailable'}, status: 503);
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return replyJson(request, {'error': 'forbidden'}, status: 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return replyJson(request, {'conversations': <Object?>[]});
    }
    if (method == 'GET' && path == Routes.ownAiAccounts) {
      return replyJson(request, <Object?>[]);
    }
    if (method == 'GET' && path == Routes.moments) {
      return replyJson(request, {
        'moments': feed,
        'hasMore': false,
        'nextAfterSeq': null,
      });
    }
    if (method == 'POST' && path == Routes.moments) {
      final json = (jsonDecode(body!) as Map).cast<String, Object?>();
      final clientId = json['clientMomentId'];
      if (clientId is String) {
        final existing = postsByClientId[clientId];
        if (existing != null) return replyJson(request, existing);
      }
      final row = _momentJson(
        id: 'moment-server-${_nextMoment++}',
        authorId: _owner,
        authorName: '小鲸',
        text: json['text'] as String,
        seq: _nextSeq++,
        visibility: json['visibility'] as String? ?? 'self',
      );
      feed.insert(0, row);
      posts.add(json);
      if (clientId is String) postsByClientId[clientId] = row;
      return replyJson(request, row);
    }
    if (method == 'DELETE' && path.startsWith(Routes.moments)) {
      request.response.statusCode = 200;
      await request.response.close();
      return;
    }
    return replyJson(request, {'error': 'not_found'}, status: 404);
  }
}

Future<void> _openAndRefresh(ClientRuntime runtime) async {
  await runtime.initialize();
  runtime.reconnect?.cancel();
  await runtime.refreshConversations();
}

/// Lets both the widget-test frame queue and the repository's real-event-loop
/// futures progress. The runtime and its encrypted storage are created inside
/// [WidgetTester.runAsync], so cached reads resolve on the real microtask loop
/// while the page rebuild needs a pumped frame.
Future<void> _pumpFor(
  WidgetTester tester, {
  int rounds = 20,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'offline moments show only the cached own rows and replay once',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _MomentsHost.start();
      final first = _CountingRuntime();
      try {
        await _openAndRefresh(first);
        expect(first.authenticated, isTrue);
        expect(first.online, isTrue);
        expect(first.offlineMoments, isNotNull);

        // One online read seeds the encrypted cache with the owner's rows only.
        final onlineFeed = await first.offlineMoments!.loadFeed();
        expect(onlineFeed.moments.map((moment) => moment.authorId), [
          _owner,
          _friend,
        ]);
        final cached = jsonEncode(await first.storage.read());
        expect(cached, contains('本人动态'));
        expect(cached, isNot(contains('好友动态')));
        expect(cached, isNot(contains(_friend)));
      } finally {
        first.dispose();
      }

      // The host is unreachable, but the device snapshot still has the account
      // and the encrypted moments cache.
      host.online = false;
      final second = _CountingRuntime();
      try {
        await _openAndRefresh(second);
        expect(second.authenticated, isTrue);
        expect(second.online, isFalse);
        expect(second.offlineMoments, isNotNull);
        final offlineFeed = await second.offlineMoments!.loadFeed();
        expect(offlineFeed.moments, hasLength(1));
        expect(offlineFeed.moments.single.authorId, _owner);
        expect(offlineFeed.moments.single.text, '本人动态');
        expect(second.offlineMoments!.offline, isTrue);
        expect(second.offlineMoments!.cachedAt, isNotNull);

        // Publishing offline is a complete local operation with a pending row.
        final pending = await second.offlineMoments!.create(
          text: '离线发布',
          visibility: MomentVisibility.self,
        );
        expect(pending.text, '离线发布');
        expect(second.offlineMoments!.pendingCount, 1);
        expect(second.offlineMoments!.isPending(pending.id), isTrue);
        expect(pending.authorId, _owner);
        expect(second.error, isNull);
        expect(host.posts, isEmpty);

        // Reconnecting replays the queue exactly once with the client id.
        host.online = true;
        await second.refreshConversations();
        expect(second.online, isTrue);
        expect(host.posts, hasLength(1));
        expect(host.posts.single['clientMomentId'], pending.id);
        expect(host.posts.single['text'], '离线发布');
        expect(second.offlineMoments!.pendingCount, 0);
        expect(second.offlineMoments!.isPending(pending.id), isFalse);

        // A repeated refresh must not replay the already acknowledged write.
        await second.refreshConversations();
        expect(host.posts, hasLength(1));
        expect(second.voiceCalls, 0, reason: 'offline phase must stay silent');
      } finally {
        second.dispose();
      }
    },
  );

  test(
    'moments cache is account scoped and absent without a session',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final host = await _MomentsHost.start();
      host.fixture.secure = null;
      final runtime = _CountingRuntime();
      try {
        await runtime.initialize();
        runtime.reconnect?.cancel();
        expect(runtime.authenticated, isFalse);
        expect(runtime.offlineMoments, isNull);
        expect(runtime.offlineWorld, isNull);
        await runtime.refreshConversations();
        expect(runtime.offlineMoments, isNull);
      } finally {
        runtime.dispose();
      }
      expect(host.posts, isEmpty);
    },
  );

  testWidgets(
    'offline shell shows the cached own feed, offline banner and pending label',
    timeout: const Timeout(Duration(minutes: 3)),
    (tester) async {
      final host = (await tester.runAsync(_MomentsHost.start))!;
      final vault = MemoryVault();
      _CountingRuntime? runtime;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        final active = runtime;
        if (active != null) active.dispose();
      });

      // Online once to seed the encrypted cache through the real repository,
      // then relaunch the same account snapshot while the host answers 503.
      await tester.runAsync(() async {
        final first = _CountingRuntime(localVault: vault);
        await _openAndRefresh(first);
        await first.offlineMoments!.loadFeed();
        first.dispose();
        host.online = false;
        final second = _CountingRuntime(localVault: vault);
        await _openAndRefresh(second);
        runtime = second;
      });
      final model = runtime!;
      expect(model.authenticated, isTrue);
      expect(model.online, isFalse);

      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.pump();
      await tester.tap(find.text('动态'));
      await _pumpFor(tester);

      expect(find.byKey(const Key('moments-feed')), findsOneWidget);
      expect(find.text('本人动态'), findsOneWidget);
      expect(find.text('好友动态'), findsNothing);
      expect(find.byKey(const Key('moments-offline-banner')), findsOneWidget);
      expect(find.textContaining('离线：显示本机加密缓存'), findsOneWidget);

      // Publishing offline through the real compose sheet must create a local
      // pending row, not a host POST.
      await tester.tap(find.byKey(const Key('moments-open-compose')));
      await _pumpFor(tester);
      await tester.enterText(
        find.byKey(const Key('moments-compose-text')),
        '离线发布',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('moments-compose-submit')));
      await _pumpFor(tester);

      expect(find.text('离线发布'), findsOneWidget);
      expect(find.text('待同步'), findsOneWidget);
      expect(find.textContaining('1 条动态待联网同步'), findsOneWidget);
      expect(model.offlineMoments!.pendingCount, 1);
      expect(host.posts, isEmpty);
      expect(model.voiceCalls, 0, reason: 'offline moments UI stays silent');
    },
  );
}
