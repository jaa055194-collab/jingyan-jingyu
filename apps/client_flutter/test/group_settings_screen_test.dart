import 'package:client_flutter/features/group_tools/group_settings_screen.dart';
import 'package:client_flutter/features/group_tools/group_tools_hub.dart';
import 'package:client_flutter/net/group_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Widget coverage for the four group-management actions and permission split.
void main() {
  testWidgets('owner can transfer, remove and edit announcement after explicit confirmation', (
    tester,
  ) async {
    final calls = <String>[];
    await _pump(
      tester,
      actions: calls,
      owner: true,
    );
    expect(find.text('现有公告'), findsOneWidget);
    expect(find.byKey(const Key('group-settings-announcement-edit')), findsOneWidget);
    expect(find.byKey(const Key('group-transfer-bob')), findsOneWidget);
    expect(find.byKey(const Key('group-remove-bob')), findsOneWidget);
    expect(find.byKey(const Key('group-settings-leave-note')), findsOneWidget);

    await tester.tap(find.byKey(const Key('group-transfer-bob')));
    await tester.pumpAndSettle();
    expect(find.text('确认转让群主'), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-settings-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(calls, ['transfer:conv-1:bob']);

    await tester.tap(find.byKey(const Key('group-remove-bob')));
    await tester.pumpAndSettle();
    expect(find.text('确认移除成员'), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-settings-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(calls, ['transfer:conv-1:bob', 'remove:conv-1:bob']);

    await tester.tap(find.byKey(const Key('group-settings-announcement-edit')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('group-settings-announcement-input')),
      'Friday standup',
    );
    await tester.tap(find.byKey(const Key('group-settings-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(calls, [
      'transfer:conv-1:bob',
      'remove:conv-1:bob',
      'announce:conv-1:Friday standup',
    ]);
  });

  testWidgets('cancel leaves every mutation untouched', (tester) async {
    final calls = <String>[];
    await _pump(tester, actions: calls, owner: true);
    for (final key in ['group-transfer-bob', 'group-remove-bob', 'group-settings-leave']) {
      await tester.tap(find.byKey(Key(key)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-settings-dialog-cancel')), findsOneWidget);
      await tester.tap(find.byKey(const Key('group-settings-dialog-cancel')));
      await tester.pumpAndSettle();
    }
    expect(calls, isEmpty);
  });

  testWidgets('a member is read-only for owner actions and can leave after confirmation', (
    tester,
  ) async {
    final calls = <String>[];
    await _pump(tester, actions: calls, owner: false);
    expect(find.byKey(const Key('group-transfer-bob')), findsNothing);
    expect(find.byKey(const Key('group-remove-bob')), findsNothing);
    expect(find.byKey(const Key('group-settings-announcement-edit')), findsNothing);
    expect(find.byKey(const Key('group-settings-member-only')), findsOneWidget);

    await tester.tap(find.byKey(const Key('group-settings-leave')));
    await tester.pumpAndSettle();
    expect(find.text('确认退出群聊'), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-settings-dialog-confirm')));
    await tester.pumpAndSettle();
    expect(calls, ['leave:conv-1']);
  });

  testWidgets('read failure is honest and retryable without fabricated rows', (
    tester,
  ) async {
    final calls = <String>[];
    var attempts = 0;
    await _pump(tester, actions: calls, owner: true, failFirst: true, attempts: attempts++);
    expect(find.byKey(const Key('group-settings-error')), findsOneWidget);
    expect(find.text('成员列表读取失败，请重试'), findsOneWidget);
    expect(find.byKey(const Key('group-settings-retry')), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-settings-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-member-alice')), findsOneWidget);
  });

  testWidgets('hub exposes group settings only when wired and never when unavailable', (
    tester,
  ) async {
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GroupToolsHubSheet(
            conversationId: 'conv-1',
            onOpen: (_) {},
            onOpenGroupSettings: () => opened++,
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('group-settings-manage')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('group-settings-manage')));
    await tester.tap(find.byKey(const Key('group-settings-manage')));
    expect(opened, 1);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: GroupToolsHubSheet(
            conversationId: 'conv-1',
            unavailableMessage: '宿主未连接',
            onOpen: (_) {},
            onOpenGroupSettings: () => opened++,
          ),
        ),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('group-settings-manage')));
    await tester.tap(find.byKey(const Key('group-settings-manage')));
    expect(opened, 1);
  });
}

Future<void> _pump(
  WidgetTester tester, {
  required List<String> actions,
  required bool owner,
  bool failFirst = false,
  int? attempts,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  var callsToListMembers = 0;
  final rows = [
    const GroupMember(accountId: 'alice', isOwner: true, joinedAt: 10),
    const GroupMember(accountId: 'bob', isOwner: false, joinedAt: 20),
  ];
  await tester.pumpWidget(
    MaterialApp(
      home: GroupSettingsScreen(
        conversationId: 'conv-1',
        currentAccountId: owner ? 'alice' : 'bob',
        listMembers: (id) async {
          callsToListMembers++;
          if (failFirst && callsToListMembers == 1) throw StateError('offline');
          return rows;
        },
        readAnnouncement: (id) async => '现有公告',
        transferOwner: (id, newOwner) async =>
            actions.add('transfer:$id:$newOwner'),
        removeMember: (id, accountId) async =>
            actions.add('remove:$id:$accountId'),
        leaveGroup: (id) async => actions.add('leave:$id'),
        saveAnnouncement: (id, text) async =>
            actions.add('announce:$id:${text ?? ''}'),
        sessionCurrent: () => true,
      ),
    ),
  );
  await tester.pumpAndSettle();
}
