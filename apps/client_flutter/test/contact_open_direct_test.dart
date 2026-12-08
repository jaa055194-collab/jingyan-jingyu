import 'dart:async';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/contacts/contacts_screen.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

FriendContact _friend() => const FriendContact(
  accountId: 'acct-a',
  displayName: 'Alice',
  state: FriendState.friends,
);

FriendContact _pending() => const FriendContact(
  accountId: 'acct-b',
  displayName: 'Bob',
  state: FriendState.incomingPending,
);

void main() {
  testWidgets(
    'friend rows expose a private-chat entry that opens the direct chat',
    (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ContactsScreen(
              loadFriends: () async => [_friend(), _pending()],
              openDirectChat: (accountId) async {
                opened.add(accountId);
                return 'direct-$accountId';
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Only friends carry the entry; a pending request row does not.
      expect(find.byKey(const Key('contact-open-direct-acct-a')), findsOneWidget);
      expect(find.byKey(const Key('contact-open-direct-acct-b')), findsNothing);
      // A friend-only list keeps the plain list until the user picks someone,
      // so the focal primary action is not on the page yet.
      expect(find.byKey(const Key('contact-open-direct')), findsNothing);

      await tester.tap(find.byKey(const Key('contacts-friend-acct-a')));
      await tester.pumpAndSettle();

      // The focal card's primary action uses the exact contract key.
      expect(find.byKey(const Key('contact-open-direct')), findsOneWidget);
      await tester.tap(find.byKey(const Key('contact-open-direct')));
      await tester.pumpAndSettle();
      expect(opened, ['acct-a']);
    },
  );

  testWidgets('the entry is disabled with the page hint while unwired', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContactsScreen(loadFriends: () async => [_friend()]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contact-open-direct-acct-a')))
          .onPressed,
      isNull,
    );
    expect(find.textContaining('私聊需要已认证且在线的宿主连接'), findsOneWidget);

    await tester.tap(find.byKey(const Key('contacts-friend-acct-a')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('contact-open-direct')))
          .onPressed,
      isNull,
    );
    expect(find.textContaining('私聊'), findsWidgets);
  });

  testWidgets('a refused open reports an honest reason and never navigates', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContactsScreen(
            loadFriends: () async => [_friend()],
            openDirectChat: (_) async => throw const DirectChatOpenException(
              '未认证或无权限与该好友私聊；不会自动重试',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('contact-open-direct-acct-a')));
    await tester.pumpAndSettle();

    expect(find.textContaining('未认证或无权限'), findsOneWidget);
    expect(find.textContaining('宿主不支持'), findsNothing);
    // The page stays on the contacts surface; the entry recovers for retry.
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contact-open-direct-acct-a')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('unknown open failures hide details and never fabricate success', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContactsScreen(
            loadFriends: () async => [_friend()],
            openDirectChat: (_) async => throw const FormatException('secret'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('contact-open-direct-acct-a')));
    await tester.pumpAndSettle();

    expect(find.textContaining('响应无效'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
  });

  testWidgets('the entry is disabled while an open is in flight', (tester) async {
    final gate = Completer<String?>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContactsScreen(
            loadFriends: () async => [_friend()],
            openDirectChat: (_) => gate.future,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('contact-open-direct-acct-a')));
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contact-open-direct-acct-a')))
          .onPressed,
      isNull,
    );

    gate.complete('direct-acct-a');
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contact-open-direct-acct-a')))
          .onPressed,
      isNotNull,
    );
  });
}
