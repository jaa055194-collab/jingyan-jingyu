import 'dart:async';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// The main 动态 destination is now the FR-26/27 moments feed. This double
/// implements the exact bounded-read the moments API uses, so the shell wiring
/// runs for real without opening a socket (widget tests use fake async).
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
        },
      ],
      'hasMore': false,
      'nextAfterSeq': 1,
    };
  }
}

class _ConnectedShell extends ClientRuntime {
  _ConnectedShell(HostConnection live) {
    connection = live;
  }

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
  bool get online => true;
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
      case 'account':
        connectedAccountId = 'replacement-owner';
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

  testWidgets('with a live connection the 动态 tab loads the host feed', (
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

  for (final interruption in ['logout', 'account', 'session']) {
    testWidgets(
      'a changed session clears the loaded 动态 feed on $interruption',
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
        expect(find.text('宿主返回的动态正文'), findsNothing);
        expect(connection.reads, hasLength(1), reason: 'no implicit reload');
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
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('宿主返回的动态正文'), findsNothing);
      expect(connection.reads, hasLength(1));
      expect(tester.takeException(), isNull);
    });
  }
}
