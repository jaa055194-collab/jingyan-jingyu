import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/scheduled_messages_scope.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A group chat whose header has every optional action available.
class _HeaderModel extends TestShellModel {
  _HeaderModel() {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(
        id: 'g',
        title: 'QA-Group-一个很长的群聊名称用于验证省略号',
        kind: 'group',
      ),
    ];
    selectedConversationId = 'g';
    messages = const [ShellMessage(id: 'm1', text: '一条历史消息', outgoing: true)];
  }

  final operationsContext = Object();
  final transport = HostConnection(
    Uri.parse('http://127.0.0.1:1'),
    'test-token',
  );

  @override
  bool get canAddMembersToSelectedGroup => true;
  @override
  bool get supportsChatPins => true;
  @override
  Object? get messageOperationsContext => operationsContext;

  @override
  ScheduledMessagesScope? scheduledMessagesScope(String conversationId) =>
      conversationId == 'g'
      ? ScheduledMessagesScope(
          transport: transport,
          conversationId: conversationId,
          isCurrent: () => true,
          canContactHost: () => true,
        )
      : null;
}

Future<void> _pumpHeader(
  WidgetTester tester,
  _HeaderModel model, {
  required double width,
  double textScale = 1,
  List<String>? openedVoiceRooms,
}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (_, _) => ChatPane(
                model: model,
                onBack: () {},
                onOpenVoiceRoom: (context, conversationId) async {
                  openedVoiceRooms?.add(conversationId);
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

const _collapsedActions = [
  'open-scheduled-messages',
  'open-chat-pins',
  'add-group-member',
  'open-voice-room',
];

void main() {
  for (final width in [320.0, 392.0]) {
    testWidgets('group header stays readable at $width logical pixels', (
      tester,
    ) async {
      final model = _HeaderModel();
      final opened = <String>[];
      await _pumpHeader(tester, model, width: width, openedVoiceRooms: opened);
      expect(tester.takeException(), isNull);

      final title = tester.widget<Text>(find.byKey(const Key('chat-title')));
      expect(title.maxLines, 1);
      expect(title.overflow, TextOverflow.ellipsis);
      final status = tester.widget<Text>(find.byKey(const Key('chat-status')));
      expect(status.maxLines, 1);
      expect(status.data, '已连接');

      // The high-value entry stays directly reachable; the rest is collapsed.
      expect(
        find.byKey(const Key('open-group-tools')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('chat-more-actions')).hitTestable(),
        findsOneWidget,
      );
      for (final key in _collapsedActions) {
        expect(find.byKey(Key(key)), findsNothing, reason: '$key is collapsed');
      }

      await tester.tap(find.byKey(const Key('chat-more-actions')));
      await tester.pumpAndSettle();
      for (final key in _collapsedActions) {
        expect(
          find.byKey(Key(key)),
          findsOneWidget,
          reason: '$key must stay reachable from 更多',
        );
      }
      await tester.tap(find.byKey(const Key('open-voice-room')));
      await tester.pumpAndSettle();
      expect(opened, ['g']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('320 px with large text still does not overflow the header', (
    tester,
  ) async {
    final model = _HeaderModel();
    await _pumpHeader(tester, model, width: 320, textScale: 2);
    expect(tester.takeException(), isNull);
    expect(
      tester.widget<Text>(find.byKey(const Key('chat-title'))).maxLines,
      1,
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('chat-status'))).maxLines,
      1,
    );
    expect(
      find.byKey(const Key('chat-more-actions')).hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('a wide pane keeps every action inline', (tester) async {
    final model = _HeaderModel();
    await _pumpHeader(tester, model, width: 900);
    expect(find.byKey(const Key('chat-more-actions')), findsNothing);
    for (final key in ['open-group-tools', ..._collapsedActions]) {
      expect(
        find.byKey(Key(key)).hitTestable(),
        findsOneWidget,
        reason: '$key fits on a wide pane',
      );
    }
    expect(tester.takeException(), isNull);
  });
}
