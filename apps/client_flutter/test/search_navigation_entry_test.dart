import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _NavigationConnection extends HostConnection {
  _NavigationConnection()
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    expect(method, 'GET');
    expect(path, '/api/v1/search');
    if (query?['type'] == 'conversation') {
      return const {
        'type': 'conversation',
        'hits': [
          {'conversationId': 'fixture-chat', 'title': '项目群', 'kind': 'group'},
        ],
        'hasMore': false,
      };
    }
    return const {
      'hits': [
        {
          'conversationId': 'fixture-chat',
          'messageId': 'private-hit',
          'seq': 7,
          'senderId': 'fixture-user',
          'kind': 'text',
          'body': {'text': 'private message fixture'},
          'sentAt': '2026-11-18T02:03:04.000Z',
          'mode': 'scan',
        },
      ],
      'hasMore': false,
    };
  }
}

class _NavigationRuntime extends ClientRuntime {
  _NavigationRuntime() {
    connection = _NavigationConnection();
  }

  final openedConversations = <String>[];
  final openedHits = <(String, String, int)>[];

  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  bool get locked => false;

  @override
  Future<bool> openSearchConversation({
    required String conversationId,
  }) async {
    openedConversations.add(conversationId);
    return true;
  }

  @override
  Future<bool> openSearchHit({
    required String conversationId,
    required String messageId,
    required int seq,
  }) async {
    openedHits.add((conversationId, messageId, seq));
    return true;
  }
}

Future<void> _open(WidgetTester tester, _NavigationRuntime runtime) async {
  await tester.pumpWidget(
    MaterialApp(home: Scaffold(body: DeveloperSettingsScreen(model: runtime))),
  );
  final entry = find.byKey(const Key('open-message-search'));
  await tester.scrollUntilVisible(entry, 300);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester) async {
  await tester.enterText(find.byKey(const Key('search-query')), 'fixture');
  await tester.tap(find.byKey(const Key('search-submit')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('message hit calls runtime locate and leaves the search route', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final runtime = _NavigationRuntime();
    addTearDown(runtime.dispose);
    await _open(tester, runtime);
    expect(find.byType(SearchScreen), findsOneWidget);
    await _submit(tester);
    await tester.tap(find.byKey(const Key('search-act-private-hit')));
    await tester.pumpAndSettle();

    expect(runtime.openedHits, [('fixture-chat', 'private-hit', 7)]);
    expect(find.byType(SearchScreen), findsNothing);
    expect(find.byType(DeveloperSettingsScreen), findsOneWidget);
  });

  testWidgets('conversation hit calls runtime open and leaves the search route', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final runtime = _NavigationRuntime();
    addTearDown(runtime.dispose);
    await _open(tester, runtime);
    await tester.tap(find.byKey(const Key('search-domain-conversation')));
    await tester.pumpAndSettle();
    await _submit(tester);
    await tester.tap(find.byKey(const Key('search-act-fixture-chat')));
    await tester.pumpAndSettle();

    expect(runtime.openedConversations, ['fixture-chat']);
    expect(runtime.openedHits, isEmpty);
    expect(find.byType(SearchScreen), findsNothing);
    expect(find.byType(DeveloperSettingsScreen), findsOneWidget);
  });
}
