import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A group chat with a long enough history that the reversed list scrolls.
class _ScrollModel extends TestShellModel {
  _ScrollModel({int history = 30}) {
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

  void receivePeerMessage(String text) {
    messages = [
      ...messages,
      ShellMessage(id: 'peer-${messages.length}', text: text),
    ];
    notifyListeners();
  }
}

/// The host acknowledges a send but the canonical row only reaches this device
/// on a later history sync, as with the real runtime: the send future returns
/// before the row is in [messages].
class _DelayedCanonicalModel extends _ScrollModel {
  _DelayedCanonicalModel({super.history});

  @override
  Future<void> sendMessage() async {
    updateDraft('');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  void deliverCanonical(String text) {
    messages = [
      ...messages,
      ShellMessage(
        id: 'canonical-${messages.length}',
        text: text,
        outgoing: true,
      ),
    ];
    notifyListeners();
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

Finder get _messageList =>
    find.descendant(of: find.byType(ChatPane), matching: find.byType(ListView));

/// The reversed message list is the only vertical scrollable pointing up.
Finder get _messageScrollable => find.descendant(
  of: find.byType(ChatPane),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is Scrollable && widget.axisDirection == AxisDirection.up,
  ),
);

double _listOffset(WidgetTester tester) =>
    tester.state<ScrollableState>(_messageScrollable).position.pixels;

Future<void> _scrollIntoHistory(WidgetTester tester) async {
  await tester.drag(_messageList, const Offset(0, 470));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('sending reveals the newest message without manual scrolling', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _ScrollModel();
    await _pumpChat(tester, model);
    expect(find.text('历史消息 30').hitTestable(), findsOneWidget);

    await _scrollIntoHistory(tester);
    expect(find.text('历史消息 30').hitTestable(), findsNothing);
    expect(_listOffset(tester), greaterThan(200));

    await tester.enterText(find.byKey(const Key('composer')), '刚发出的最新消息');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();

    expect(find.text('刚发出的最新消息').hitTestable(), findsOneWidget);
    expect(_listOffset(tester), 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a user scrolled into history is not yanked by an update', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _ScrollModel();
    await _pumpChat(tester, model);
    await _scrollIntoHistory(tester);
    final scrolled = _listOffset(tester);
    expect(scrolled, greaterThan(200));

    // An unrelated rebuild (draft input) must keep the viewport in place.
    model.updateDraft('一段未发送的草稿');
    await tester.pumpAndSettle();
    expect(_listOffset(tester), scrolled);

    // A message from someone else must not pull the user out of history.
    model.receivePeerMessage('对方发来的新消息');
    await tester.pumpAndSettle();
    expect(_listOffset(tester), greaterThan(200));
    expect(find.text('对方发来的新消息').hitTestable(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first message replaces the empty state immediately', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _ScrollModel(history: 0);
    await _pumpChat(tester, model);
    expect(find.text('还没有消息'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('composer')), '第一条消息');
    await tester.pumpAndSettle();
    expect(find.text('还没有消息'), findsOneWidget);

    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(find.text('还没有消息'), findsNothing);
    expect(_messageList, findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.text('第一条消息').hitTestable(), findsOneWidget);
    expect(_listOffset(tester), 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a new message follows the newest edge when the user is near it',
    (tester) async {
      _setViewport(tester);
      final model = _ScrollModel();
      await _pumpChat(tester, model);

      await tester.drag(_messageList, const Offset(0, 24));
      await tester.pumpAndSettle();
      final near = _listOffset(tester);
      expect(near, greaterThan(0));
      expect(near, lessThan(48));

      model.receivePeerMessage('贴近最新端时收到的消息');
      await tester.pumpAndSettle();
      expect(_listOffset(tester), 0);
      expect(find.text('贴近最新端时收到的消息').hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'a send from history returns to the newest edge when the row is synced later',
    (tester) async {
      _setViewport(tester);
      final model = _DelayedCanonicalModel(history: 30);
      await _pumpChat(tester, model);
      await _scrollIntoHistory(tester);
      expect(_listOffset(tester), greaterThan(200));

      await tester.enterText(find.byKey(const Key('composer')), '稍后同步的最新消息');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();

      // The send returns before the canonical row exists, but the viewport must
      // already be at the newest edge so the row is visible when it arrives.
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pump();
      expect(_listOffset(tester), 0);

      model.deliverCanonical('稍后同步的最新消息');
      await tester.pumpAndSettle();
      expect(find.text('稍后同步的最新消息').hitTestable(), findsOneWidget);
      expect(_listOffset(tester), 0);
      expect(tester.takeException(), isNull);
    },
  );
}
