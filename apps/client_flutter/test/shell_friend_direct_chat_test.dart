import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Connection extends HostConnection {
  _Connection() : super(Uri.parse('http://fixture.invalid'), 'fixture-token');

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    expect(method, 'GET');
    expect(path, '/api/v1/friends');
    return const [
      {
        'accountId': 'fixture-alice',
        'displayName': 'Fixture Alice',
        'state': 'friends',
      },
    ];
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    fail('the shell must reuse the runtime transport, not open a second one');
  }
}

class _Runtime extends ClientRuntime {
  _Runtime(HostConnection live) {
    connection = live;
  }

  final opens = <String>[];
  final selections = <String>[];
  bool onlineOverride = true;
  String? _selected;

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => onlineOverride;
  @override
  String? get selectedConversationId => _selected;
  @override
  String? get connectedAccountId => 'fixture-me';
  @override
  Object? get ownAiSessionContext => 'fixture-session';
  @override
  List<ShellConversation> get conversations => const [
    ShellConversation(id: 'direct-fixture-alice', title: '私聊', kind: 'direct'),
  ];

  @override
  Future<String?> openDirectConversation(String accountId) async {
    opens.add(accountId);
    return 'direct-$accountId';
  }

  @override
  Future<void> selectConversation(String id) async {
    _selected = id;
    selections.add(id);
    notifyListeners();
  }
}

class _RefusingRuntime extends _Runtime {
  _RefusingRuntime(super.live);

  @override
  Future<String?> openDirectConversation(String accountId) async =>
      throw const DirectChatOpenException('未认证或无权限与该好友私聊；不会自动重试');
}

void main() {
  testWidgets('contacts private-chat entry opens, selects and shows the chat', (
    tester,
  ) async {
    final connection = _Connection();
    addTearDown(connection.close);
    final runtime = _Runtime(connection);
    await tester.pumpWidget(WhaleChatApp(model: runtime));
    await tester.tap(find.text('联系人'));
    await tester.pumpAndSettle();

    final entry = find.byKey(const Key('contact-open-direct-fixture-alice'));
    expect(entry, findsOneWidget);
    expect(tester.widget<IconButton>(entry).onPressed, isNotNull);

    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(runtime.opens, ['fixture-alice']);
    expect(runtime.selections, ['direct-fixture-alice']);
    // The chat surface shows the opened conversation: the pane header carries
    // its title and live status (wide layout renders list and chat side by side).
    expect(find.byKey(const Key('chat-title')), findsOneWidget);
    expect(find.byKey(const Key('chat-status')), findsOneWidget);
  });

  testWidgets('offline runtime disables the entry with the page hint', (
    tester,
  ) async {
    final connection = _Connection();
    addTearDown(connection.close);
    final runtime = _Runtime(connection)..onlineOverride = false;
    await tester.pumpWidget(WhaleChatApp(model: runtime));
    await tester.tap(find.text('联系人'));
    await tester.pumpAndSettle();

    final entry = find.byKey(const Key('contact-open-direct-fixture-alice'));
    expect(entry, findsOneWidget);
    expect(tester.widget<IconButton>(entry).onPressed, isNull);
    expect(find.textContaining('私聊需要已认证且在线的宿主连接'), findsOneWidget);
    expect(runtime.opens, isEmpty);
  });

  testWidgets('a refused open keeps the contacts tab with an honest reason', (
    tester,
  ) async {
    final connection = _Connection();
    addTearDown(connection.close);
    final runtime = _RefusingRuntime(connection);
    await tester.pumpWidget(WhaleChatApp(model: runtime));
    await tester.tap(find.text('联系人'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('contact-open-direct-fixture-alice')));
    await tester.pumpAndSettle();

    expect(runtime.selections, isEmpty);
    expect(find.textContaining('未认证或无权限'), findsOneWidget);
    // Still on the contacts tab: the dock and its contacts label remain.
    expect(find.text('联系人'), findsWidgets);
    expect(find.byKey(const Key('chat-title')), findsNothing);
  });
}
