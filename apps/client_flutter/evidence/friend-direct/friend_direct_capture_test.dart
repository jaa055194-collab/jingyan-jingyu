import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for opening a direct chat from the contacts tab.
///
/// The same driver runs on the baseline revision (Before: a friend row offers
/// no private-chat action) and on the fixed revision (After: the row opens the
/// direct conversation through the shell's own navigation). The runtime fake
/// only uses APIs that exist on both revisions; `openDirectConversation` has no
/// super member on the baseline, which is exactly why the baseline shows no
/// entry at all.
class _Connection extends HostConnection {
  _Connection() : super(Uri.parse('http://fixture.invalid'), 'fixture-token');

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async => const [
    {
      'accountId': 'fixture-alice',
      'displayName': 'Fixture Alice',
      'state': 'friends',
    },
  ];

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
  String? _selected;

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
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

void main() {
  testWidgets('contacts direct chat entry before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final connection = _Connection();
    addTearDown(connection.close);
    final runtime = _Runtime(connection);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: WhaleChatApp(model: runtime)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('联系人'));
    await tester.pumpAndSettle();

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('friend-direct-$stage-$name.png'),
      );
    }

    await capture('contacts');
    if (stage != 'after') return;

    final entry = find.byKey(const Key('contact-open-direct-fixture-alice'));
    expect(entry, findsOneWidget);
    expect(tester.widget<IconButton>(entry).onPressed, isNotNull);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(runtime.opens, ['fixture-alice']);
    expect(runtime.selections, ['direct-fixture-alice']);
    await capture('chat');
    expect(find.byKey(const Key('chat-title')), findsOneWidget);
  });
}
