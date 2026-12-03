import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/contacts/contacts_screen.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

FriendContact _contact(String id, String name, FriendState state) =>
    FriendContact(accountId: id, displayName: name, state: state);

/// Pumps the contacts page with the real app theme at the same viewport and
/// theme/scaler/reduced-motion settings the v3 evidence renders use.
Future<void> _pumpContacts(
  WidgetTester tester, {
  required Future<List<FriendContact>> Function() load,
  Future<void> Function(String accountId)? accept,
  Future<void> Function(String accountId)? deny,
  Size size = const Size(390, 844),
  double textScale = 1,
  Brightness brightness = Brightness.light,
  bool reduceMotion = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(brightness),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: ContactsScreen(
          loadFriends: load,
          acceptFriend: accept,
          denyFriend: deny,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _contactTile(String id) => find.byKey(Key('contacts-friend-$id'));

void main() {
  group('relation focus', () {
    testWidgets(
      'an incoming request is the single focal contact and owns the actions',
      (tester) async {
        await _pumpContacts(
          tester,
          load: () async => [
            _contact('acct-a', 'Alice', FriendState.friends),
            _contact('acct-b', 'Bob', FriendState.incomingPending),
          ],
          accept: (_) async {},
          deny: (_) async {},
        );

        // The focal subject is Bob, rendered exactly once (its list row moved
        // into the focus instead of being copied next to it).
        expect(_contactTile('acct-b'), findsOneWidget);
        expect(find.text('Bob'), findsOneWidget);
        expect(find.byKey(const Key('contacts-focal-context')), findsOneWidget);
        expect(find.text('对方想添加你为好友；接受后你们会成为好友。'), findsOneWidget);

        // The next action follows the real relation state.
        expect(find.byKey(const Key('friend-accept-acct-b')), findsOneWidget);
        expect(find.byKey(const Key('friend-deny-acct-b')), findsOneWidget);
        expect(find.text('接受'), findsOneWidget);
        expect(find.text('拒绝'), findsOneWidget);

        // Alice stays in the open list, without request actions.
        expect(_contactTile('acct-a'), findsOneWidget);
        expect(find.byKey(const Key('friend-accept-acct-a')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'picking a friend hands the focus over with one finite transition',
      (tester) async {
        await _pumpContacts(
          tester,
          load: () async => [
            _contact('acct-a', 'Alice', FriendState.friends),
            _contact('acct-b', 'Bob', FriendState.incomingPending),
          ],
          accept: (_) async {},
          deny: (_) async {},
        );

        await tester.tap(_contactTile('acct-a'));
        await tester.pumpAndSettle();

        // The focus is now Alice; its row is not duplicated in the list.
        expect(_contactTile('acct-a'), findsOneWidget);
        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('你们已经是好友，可以在「聊天」里继续联系。'), findsOneWidget);
        expect(find.byKey(const Key('contacts-focus-details')), findsOneWidget);
        expect(find.byKey(const Key('friend-accept-acct-a')), findsNothing);

        // Account IDs move into the focal details instead of the default text.
        expect(find.textContaining('Alice'), findsWidgets);
        await tester.tap(find.byKey(const Key('contacts-focus-details')));
        await tester.pumpAndSettle();
        expect(find.textContaining('账号 ID'), findsOneWidget);
        expect(find.textContaining('acct-a'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('accepting settles the relation and returns to the list', (
      tester,
    ) async {
      var loads = 0;
      final accepted = <String>[];
      await _pumpContacts(
        tester,
        load: () async {
          loads++;
          return [
            _contact('acct-a', 'Alice', FriendState.friends),
            _contact(
              'acct-b',
              'Bob',
              loads == 1 ? FriendState.incomingPending : FriendState.friends,
            ),
          ];
        },
        accept: (String id) async => accepted.add(id),
        deny: (_) async {},
      );

      await tester.tap(find.byKey(const Key('friend-accept-acct-b')));
      await tester.pumpAndSettle();

      expect(accepted, <String>['acct-b']);
      expect(loads, 2, reason: 'the host list is reread after success');
      // The settled row is plain now; no request action is offered again.
      expect(find.byKey(const Key('friend-accept-acct-b')), findsNothing);
      expect(find.text('acct-b · 好友'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a read failure keeps the honest state and no focus', (
      tester,
    ) async {
      await _pumpContacts(
        tester,
        load: () async => throw const HostRequestException(
          Failure(FailureCode.forbidden, 'upstream-secret'),
        ),
      );

      expect(find.textContaining('未认证或无权限'), findsOneWidget);
      expect(find.byKey(const Key('contacts-focal-context')), findsNothing);
      expect(find.textContaining('upstream-secret'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('v3 constraints', () {
    testWidgets('200% text keeps the focal action reachable', (tester) async {
      await _pumpContacts(
        tester,
        size: const Size(360, 740),
        textScale: 2,
        load: () async => [
          _contact('acct-a', 'Alice', FriendState.friends),
          _contact('acct-b', 'Bob', FriendState.incomingPending),
        ],
        accept: (_) async {},
        deny: (_) async {},
      );

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('friend-accept-acct-b')), findsOneWidget);
      expect(find.byKey(const Key('friend-deny-acct-b')), findsOneWidget);
      expect(find.byKey(const Key('contacts-search-open')), findsOneWidget);
    });

    testWidgets('reduced motion settles at once', (tester) async {
      await _pumpContacts(
        tester,
        reduceMotion: true,
        load: () async => [
          _contact('acct-a', 'Alice', FriendState.friends),
          _contact('acct-b', 'Bob', FriendState.incomingPending),
        ],
        accept: (_) async {},
        deny: (_) async {},
      );

      await tester.tap(_contactTile('acct-a'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_contactTile('acct-a'), findsOneWidget);
    });

    testWidgets('search keeps every request actionable', (tester) async {
      await _pumpContacts(
        tester,
        load: () async => [
          _contact('acct-a', 'Alice', FriendState.friends),
          _contact('acct-b', 'Bob', FriendState.incomingPending),
        ],
        accept: (_) async {},
        deny: (_) async {},
      );

      await tester.tap(find.byKey(const Key('contacts-search-open')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('contacts-search')),
        'acct-b',
      );
      await tester.pumpAndSettle();

      // Searching hides the focal card; the matched request keeps its actions.
      expect(find.byKey(const Key('contacts-focal-context')), findsNothing);
      expect(_contactTile('acct-b'), findsOneWidget);
      expect(find.byKey(const Key('friend-accept-acct-b')), findsOneWidget);
      expect(_contactTile('acct-a'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
