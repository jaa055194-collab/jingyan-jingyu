import 'dart:async';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/moments/moments_offline.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// The main 动态 destination is the FR-26/27 moments feed. Since the offline
/// phase it is backed by the account-scoped [OfflineMomentsRepository]: online it
/// reads the host through the canned connection below, offline it serves the
/// encrypted cache without needing a live transport. That is exactly what the
/// shell wiring must exercise without opening a socket.
class _CannedConnection extends HostConnection {
  _CannedConnection({this.waitForFeed})
    : super(Uri.parse('http://canned.invalid'), 'fixture');

  final Future<void>? waitForFeed;
  final reads = <(String, Map<String, String>)>[];

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    expect(path, '/api/v1/moments');
    expect(maxResponseBytes, greaterThan(0));
    reads.add((path, query));
    await waitForFeed;
    return {
      'moments': [
        {
          'id': 'moment-1',
          'authorId': 'owner',
          'authorName': '小鲸',
          'visibility': 'friends',
          'text': '宿主返回的动态正文',
          'topics': ['旅行'],
          'seq': 1,
          'createdAt': '2026-11-20T08:00:00.000Z',
          'likeCount': 2,
          'commentCount': 0,
          'likedByMe': false,
          'attachmentId': null,
          'generated': false,
          'generatedLabel': null,
        },
      ],
      'hasMore': false,
      'nextAfterSeq': 1,
    };
  }
}

/// Minimal in-memory [ClientPersistence] so the real repository can cache the
/// feed without touching a device store.
class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async =>
      snapshot == null ? null : Map<String, Object?>.of(snapshot!);

  @override
  Future<void> write(Map<String, Object?> value) async =>
      snapshot = Map<String, Object?>.of(value);
}

class _ConnectedShell extends ClientRuntime {
  _ConnectedShell(HostConnection idle) {
    connection = idle;
    offlineMoments = _repository();
  }

  final storageDouble = _MemoryPersistence();

  @override
  OfflineMomentsRepository? offlineMoments;

  /// The shell must not consult [connection] to decide whether the moments tab
  /// is usable; this flag only drives the repository's own online check.
  bool onlineForRepository = true;

  OfflineMomentsRepository _repository({String owner = 'owner'}) =>
      OfflineMomentsRepository(
        storage: storageDouble,
        ownerId: owner,
        api: () {
          final live = connection;
          return live == null
              ? throw const FormatException('离线')
              : MomentsApi(live);
        },
        isOnline: () => onlineForRepository && connection != null,
      );

  @override
  bool get ready => true;
  @override
  bool get busy => false;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool locked = false;
  @override
  bool get online => onlineForRepository;
  @override
  String? get error => null;
  @override
  String? connectedAccountId = 'owner';
  @override
  Object? ownAiSessionContext = Object();

  void interrupt(String interruption) {
    switch (interruption) {
      case 'logout':
        connectedAccountId = null;
        offlineMoments = null;
      case 'account':
        connectedAccountId = 'replacement-owner';
        offlineMoments = _repository(owner: 'replacement-owner');
      case 'session':
        ownAiSessionContext = Object();
    }
    notifyListeners();
  }

  @override
  String? get selectedConversationId => null;
  @override
  List<ShellConversation> get conversations => const [];
  @override
  List<ShellMessage> get messages => const [];
  @override
  int get queuedCount => 0;
  @override
  String get draft => '';
  @override
  bool get aiConsentGranted => false;
  @override
  bool get appLockEnabled => false;
  @override
  bool get hideNotificationBody => false;
  @override
  bool get autoStart => false;
  @override
  ThemeMode get themeMode => ThemeMode.system;
  @override
  double get fontScale => 1;
  @override
  String? get roomPreview => null;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
}

void main() {
  testWidgets('without a runtime connection the 动态 tab is an honest gap', (
    tester,
  ) async {
    await tester.pumpWidget(WhaleChatApp(model: TestShellModel()));
    await tester.tap(find.text('动态'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('moments-open-compose')), findsNothing);
  });

  testWidgets(
    'a live session without an account-scoped cache keeps the honest unbound gap',
    (tester) async {
      final connection = _CannedConnection();
      addTearDown(connection.close);
      // The guard that D1 accidentally hit: a usable session but no
      // account-scoped repository (e.g. an unopenable local cache) must stay an
      // honest unconnected panel, never a fabricated feed.
      final model = _ConnectedShell(connection)..offlineMoments = null;
      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.tap(find.text('动态'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moments-unbound')), findsOneWidget);
      expect(find.textContaining('当前未连接宿主'), findsOneWidget);
      expect(find.byKey(const Key('moments-open-compose')), findsNothing);
      expect(
        connection.reads,
        isEmpty,
        reason: 'the unbound page must not claim host data',
      );
    },
  );

  testWidgets('with a live repository the 动态 tab loads the host feed', (
    tester,
  ) async {
    final connection = _CannedConnection();
    addTearDown(connection.close);
    final model = _ConnectedShell(connection);
    await tester.pumpWidget(WhaleChatApp(model: model));
    expect(connection.reads, isEmpty, reason: 'no blind load from chat');
    await tester.tap(find.text('动态'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-feed')), findsOneWidget);
    expect(find.text('宿主返回的动态正文'), findsOneWidget);
    expect(find.text('小鲸'), findsOneWidget);
    expect(find.text('#旅行'), findsOneWidget);
    expect(find.textContaining('赞 2'), findsOneWidget);
    expect(connection.reads.single.$2, {'limit': '20'});
  });

  testWidgets('the cached feed is available without any live transport', (
    tester,
  ) async {
    final connection = _CannedConnection();
    addTearDown(connection.close);
    final model = _ConnectedShell(connection);
    // Seed the encrypted-style cache with one online read, then take the
    // transport away: the shell must still open the cached feed.
    await model.offlineMoments!.loadFeed(limit: 20);
    expect(connection.reads, hasLength(1));
    model.onlineForRepository = false;
    model.connection = null;
    model.notifyListeners();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.tap(find.text('动态'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('moments-feed')), findsOneWidget);
    expect(find.text('宿主返回的动态正文'), findsOneWidget);
    expect(
      connection.reads,
      hasLength(1),
      reason: 'offline must not call the host',
    );
  });

  for (final interruption in ['logout', 'account', 'session']) {
    testWidgets(
      'a changed session replaces the loaded 动态 feed on $interruption',
      (tester) async {
        final connection = _CannedConnection();
        addTearDown(connection.close);
        final model = _ConnectedShell(connection);
        await tester.pumpWidget(WhaleChatApp(model: model));
        await tester.tap(find.text('动态'));
        await tester.pumpAndSettle();
        expect(find.text('宿主返回的动态正文'), findsOneWidget);
        model.interrupt(interruption);
        await tester.pumpAndSettle();
        if (interruption == 'logout') {
          // Signed out: the honest unbound state, and no further host read.
          expect(find.byKey(const Key('moments-unbound')), findsOneWidget);
          expect(find.text('宿主返回的动态正文'), findsNothing);
          expect(connection.reads, hasLength(1));
        } else {
          // A new account/session identity rebuilds the page and reads the
          // authoritative feed once instead of keeping the old rows.
          expect(find.text('宿主返回的动态正文'), findsOneWidget);
          expect(connection.reads, hasLength(2));
        }
      },
    );

    testWidgets('an in-flight 动态 read is ignored after $interruption', (
      tester,
    ) async {
      final gate = Completer<void>();
      final connection = _CannedConnection(waitForFeed: gate.future);
      addTearDown(connection.close);
      final model = _ConnectedShell(connection);
      await tester.pumpWidget(WhaleChatApp(model: model));
      await tester.tap(find.text('动态'));
      await tester.pump();
      expect(connection.reads, hasLength(1));
      model.interrupt(interruption);
      await tester.pump();
      if (interruption == 'account') {
        // A different account gets its own repository instance, so the rebuilt
        // page starts its bounded read immediately.
        expect(connection.reads, hasLength(2));
      } else if (interruption == 'session') {
        // The same repository serializes reads: the rebuilt page's read waits
        // for the gated one to finish.
        expect(connection.reads, hasLength(1));
      }
      gate.complete();
      await tester.pumpAndSettle();
      if (interruption == 'logout') {
        expect(find.text('宿主返回的动态正文'), findsNothing);
        expect(connection.reads, hasLength(1));
        expect(find.byKey(const Key('moments-unbound')), findsOneWidget);
      } else {
        expect(find.text('宿主返回的动态正文'), findsOneWidget);
        expect(connection.reads, hasLength(2));
      }
      expect(tester.takeException(), isNull);
    });
  }
}
