import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/inbox/inbox_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/notification_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Stands in for the runtime-issued session/lock/account epoch.
class _Session extends ChangeNotifier {
  Object? token = Object();
}

NotificationItem _request(String refId, {String status = 'pending'}) =>
    NotificationItem(
      kind: 'friendRequest',
      title: '好友邀请',
      status: status,
      createdAt: '2026-11-18T00:00:00.000Z',
      refId: refId,
    );

NotificationItem _notice(String refId) => NotificationItem(
  kind: 'systemNotice',
  title: '系统通知',
  status: 'unread',
  createdAt: '2026-11-19T08:30:00.000Z',
  refId: refId,
);

Future<void> _pumpInbox(
  WidgetTester tester, {
  required List<NotificationItem> items,
  Future<void> Function(String accountId)? accept,
  Future<void> Function(String accountId)? deny,
  _Session? session,
  Size size = const Size(390, 844),
  double textScale = 1,
  Brightness brightness = Brightness.light,
  bool reduceMotion = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final live = session ?? _Session();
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
        body: InboxScreen(
          loadNotifications: () async => items,
          acceptFriend: accept,
          denyFriend: deny,
          actionContext: () => live.token,
          actionChanges: live,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _confirm(WidgetTester tester, Key actionKey) async {
  await tester.tap(find.byKey(actionKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('inbox-confirm-ok')));
  await tester.pumpAndSettle();
}

void main() {
  group('decision focus', () {
    testWidgets(
      'the first pending invite is the one decision focus; the rest stay listed',
      (tester) async {
        await _pumpInbox(
          tester,
          items: [_request('acct-a'), _request('acct-b'), _notice('sys-1')],
          accept: (_) async {},
          deny: (_) async {},
        );

        // Exactly one proposal carries the why/impact text and its decision.
        expect(find.byKey(const Key('inbox-focus-why')), findsOneWidget);
        expect(find.byKey(const Key('inbox-focus-impact')), findsOneWidget);
        expect(find.text('待你决定'), findsOneWidget);
        expect(find.textContaining('接受后你们会成为好友'), findsOneWidget);
        expect(find.byKey(const Key('notification-acct-a')), findsOneWidget);
        expect(find.byKey(const Key('inbox-accept-acct-a')), findsOneWidget);

        // The other request is still actionable in the open list, and the
        // read-only notice keeps its honest host status.
        expect(find.byKey(const Key('notification-acct-b')), findsOneWidget);
        expect(find.byKey(const Key('inbox-accept-acct-b')), findsOneWidget);
        expect(find.byKey(const Key('notification-sys-1')), findsOneWidget);
        expect(find.byKey(const Key('inbox-accept-sys-1')), findsNothing);
        expect(find.text('其余待处理'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('read-only inboxes never fabricate a decision focus', (
      tester,
    ) async {
      await _pumpInbox(tester, items: [_request('acct-a')]);

      // No callbacks and no live epoch: the row is metadata only, even though
      // the host status says pending.
      expect(find.byKey(const Key('inbox-focus-why')), findsNothing);
      expect(find.byKey(const Key('inbox-accept-acct-a')), findsNothing);
      expect(find.byKey(const Key('notification-acct-a')), findsOneWidget);
      expect(find.text('pending'), findsOneWidget);
      expect(find.text('待处理'), findsOneWidget);
    });

    testWidgets('settling an invitation moves it to history and says it once', (
      tester,
    ) async {
      final accepted = <String>[];
      await _pumpInbox(
        tester,
        items: [_request('acct-a')],
        accept: (String id) async => accepted.add(id),
        deny: (_) async {},
      );

      await _confirm(tester, const Key('inbox-accept-acct-a'));

      expect(accepted, <String>['acct-a']);
      expect(find.text('已接受'), findsOneWidget);
      expect(find.byKey(const Key('inbox-all-done')), findsOneWidget);
      expect(find.byKey(const Key('inbox-accept-acct-a')), findsNothing);
      expect(find.byKey(const Key('notification-acct-a')), findsOneWidget);
      // No repeated celebration: another settle frame adds nothing.
      await tester.pump(const Duration(seconds: 2));
      expect(find.byKey(const Key('inbox-all-done')), findsOneWidget);
      expect(find.text('已接受'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a refused action is honest and is never re-offered', (
      tester,
    ) async {
      await _pumpInbox(
        tester,
        items: [_request('acct-a')],
        accept: (_) async => throw const HostRequestException(
          Failure(FailureCode.forbidden, 'forbidden'),
        ),
        deny: (_) async {},
      );

      await _confirm(tester, const Key('inbox-accept-acct-a'));

      expect(find.text('未认证或无权限处理邀请；不会自动重试'), findsOneWidget);
      expect(find.text('已接受'), findsNothing);
      expect(find.byKey(const Key('inbox-accept-acct-a')), findsNothing);
      expect(find.byKey(const Key('inbox-all-done')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('v3 constraints', () {
    testWidgets('200% text keeps both decisions reachable', (tester) async {
      await _pumpInbox(
        tester,
        size: const Size(360, 740),
        textScale: 2,
        items: [_request('acct-a'), _request('acct-b')],
        accept: (_) async {},
        deny: (_) async {},
      );

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('inbox-accept-acct-a')), findsOneWidget);
      expect(find.byKey(const Key('inbox-deny-acct-a')), findsOneWidget);
      // The rest of the list stays reachable by scrolling instead of being
      // squeezed out of the page.
      await tester.scrollUntilVisible(
        find.byKey(const Key('inbox-accept-acct-b')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const Key('inbox-accept-acct-b')), findsOneWidget);
    });

    testWidgets('reduced motion settles at once after a decision', (
      tester,
    ) async {
      await _pumpInbox(
        tester,
        reduceMotion: true,
        items: [_request('acct-a'), _request('acct-b')],
        accept: (_) async {},
        deny: (_) async {},
      );

      await _confirm(tester, const Key('inbox-accept-acct-a'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('已接受'), findsOneWidget);
      expect(find.byKey(const Key('inbox-accept-acct-b')), findsOneWidget);
    });

    testWidgets('the refresh stays disabled while a host write is in flight', (
      tester,
    ) async {
      final gate = Completer<void>();
      await _pumpInbox(
        tester,
        items: [_request('acct-a')],
        accept: (_) => gate.future,
        deny: (_) async {},
      );

      await tester.tap(find.byKey(const Key('inbox-accept-acct-a')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('inbox-confirm-ok')));
      await tester.pump();

      expect(
        tester
            .widget<TextButton>(find.byKey(const Key('inbox-refresh')))
            .onPressed,
        isNull,
      );
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('已接受'), findsOneWidget);
    });
  });
}
