import 'package:client_flutter/app/notifications/notification_tap.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A group chat with a long enough history that the reversed list scrolls.
class _LocateModel extends TestShellModel {
  _LocateModel({int history = 40}) {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: 'QA-Group', kind: 'group'),
    ];
    selectedConversationId = 'g';
    messages = [
      for (var number = 1; number <= history; number++)
        ShellMessage(
          id: 'history-$number',
          text: '历史消息 $number',
          outgoing: number.isEven,
        ),
    ];
  }

  NotificationOpenRequest? request;
  final List<String> newestEdgeReports = <String>[];
  int _revision = 0;

  void open({required String messageId, required int seq}) {
    _revision++;
    request = NotificationOpenRequest(
      conversationId: 'g',
      revision: _revision,
      messageId: messageId,
      seq: seq,
    );
    notifyListeners();
  }

  @override
  NotificationOpenRequest? get notificationOpenRequest => request;

  @override
  void chatReachedNewestEdge(String conversationId) {
    newestEdgeReports.add(conversationId);
  }
}

void _setViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpChat(WidgetTester tester, ShellViewModel model) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (_, _) => ChatPane(model: model),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder get _messageScrollable => find.descendant(
  of: find.byType(ChatPane),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is Scrollable && widget.axisDirection == AxisDirection.up,
  ),
);

double _listOffset(WidgetTester tester) =>
    tester.state<ScrollableState>(_messageScrollable).position.pixels;

void main() {
  testWidgets('a tapped older message is revealed and highlighted', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);
    expect(find.text('历史消息 3').hitTestable(), findsNothing);

    model.newestEdgeReports.clear();
    model.open(messageId: 'history-3', seq: 3);
    await _settleLocate(tester);

    expect(find.text('历史消息 3').hitTestable(), findsOneWidget);
    expect(find.byKey(const Key('message-locate-history-3')), findsOneWidget);
    expect(_listOffset(tester), greaterThan(48));
    expect(model.newestEdgeReports, isEmpty,
        reason: 'an older locate never releases the read ceiling');

    // The highlight is temporary and does not stay on screen.
    await tester.pump(const Duration(milliseconds: 1700));
    await tester.pump();
    expect(find.byKey(const Key('message-locate-history-3')), findsNothing);
  });

  testWidgets('a tapped newest message stays at the newest edge', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);

    model.newestEdgeReports.clear();
    model.open(messageId: 'history-40', seq: 40);
    await _settleLocate(tester);

    expect(find.text('历史消息 40').hitTestable(), findsOneWidget);
    expect(_listOffset(tester), 0);
    expect(model.newestEdgeReports, contains('g'));
    expect(find.byKey(const Key('message-locate-history-40')), findsNothing);
  });

  testWidgets('an unknown target falls back to the newest edge honestly', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);
    await tester.drag(
      find.descendant(of: find.byType(ChatPane), matching: find.byType(ListView)),
      const Offset(0, 470),
    );
    await tester.pumpAndSettle();
    expect(_listOffset(tester), greaterThan(48));

    model.newestEdgeReports.clear();
    model.open(messageId: 'history-not-loaded', seq: 999);
    await _settleLocate(tester);

    expect(_listOffset(tester), 0);
    expect(model.newestEdgeReports, contains('g'));
    expect(find.byKey(const Key('message-locate-history-not-loaded')),
        findsNothing);
  });

  testWidgets('each published revision is consumed once', (tester) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);

    model.open(messageId: 'history-3', seq: 3);
    await _settleLocate(tester);
    final offset = _listOffset(tester);
    expect(offset, greaterThan(48));

    // An unrelated rebuild must not replay the consumed locate.
    model.updateDraft('一段草稿');
    await tester.pump();
    expect(_listOffset(tester), offset);
    expect(find.byKey(const Key('message-locate-history-3')), findsOneWidget);
  });
}

/// Pumps enough frames for the bounded locate loop to finish, without
/// advancing past the temporary highlight.
Future<void> _settleLocate(WidgetTester tester) async {
  for (var frame = 0; frame < 60; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}
