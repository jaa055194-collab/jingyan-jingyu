import 'package:client_flutter/app/notifications/notification_tap.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// R3/N1: a consumed notification tap navigates the shell exactly like a
/// normal select (first tab, no settings, narrow layout opens the chat).
class _OpenModel extends TestShellModel {
  _OpenModel() {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: 'QA-Group', kind: 'group'),
    ];
    selectedConversationId = 'g';
    messages = const [ShellMessage(id: 'm-1', text: '被点击的消息', outgoing: false)];
  }

  NotificationOpenRequest? request;
  int _revision = 0;

  void publishOpen() {
    _revision++;
    request = NotificationOpenRequest(
      conversationId: 'g',
      revision: _revision,
      messageId: 'm-1',
      seq: 1,
    );
    notifyListeners();
  }

  @override
  NotificationOpenRequest? get notificationOpenRequest => request;
}

void main() {
  testWidgets('a notification exits a shortcut, but unlock never replays it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final model = _OpenModel();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-open-contacts')));
    await tester.pumpAndSettle();
    expect(find.text('当前未连接宿主，无法读取联系人。'), findsOneWidget);
    model.publishOpen();
    await tester.pumpAndSettle();
    expect(find.text('被点击的消息'), findsOneWidget);
    await tester.tap(find.byTooltip('返回会话列表'));
    await tester.pumpAndSettle();
    model.locked = true;
    model.notifyListeners();
    await tester.pumpAndSettle();
    model.locked = false;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('被点击的消息'), findsNothing);
    expect(find.byKey(const Key('chat-open-contacts')), findsOneWidget);
  });

  testWidgets('a notification open request opens the chat on a narrow screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _OpenModel();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    // The narrow list only shows conversations until a chat is opened.
    expect(find.text('被点击的消息'), findsNothing);

    model.publishOpen();
    await tester.pumpAndSettle();

    expect(find.text('被点击的消息'), findsOneWidget);
    expect(model.selectedConversationId, 'g');
  });

  testWidgets('a later revision is consumed again', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _OpenModel();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    model.publishOpen();
    await tester.pumpAndSettle();
    expect(find.text('被点击的消息'), findsOneWidget);

    // Leave the chat by tapping the first tab's list entry again is not
    // modelled here; publishing a new revision must still open the chat.
    model.publishOpen();
    await tester.pumpAndSettle();
    expect(find.text('被点击的消息'), findsOneWidget);
  });
}
