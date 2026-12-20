import 'dart:async';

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
  final List<({String conversationId, String messageId, int seq, int revision})>
  located =
      <({String conversationId, String messageId, int seq, int revision})>[];
  final List<({String conversationId, String messageId, int seq, int revision})>
  failed =
      <({String conversationId, String messageId, int seq, int revision})>[];
  final List<({String conversationId, String messageId, int seq})>
  historyLoads =
      <({String conversationId, String messageId, int seq})>[];
  Future<bool> Function(String conversationId, String messageId, int seq)?
  onLoadHistory;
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

  @override
  void chatLocatedTarget(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {
    located.add((
      conversationId: conversationId,
      messageId: messageId,
      seq: seq,
      revision: revision,
    ));
  }

  @override
  void chatLocateFailed(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {
    failed.add((
      conversationId: conversationId,
      messageId: messageId,
      seq: seq,
      revision: revision,
    ));
  }

  @override
  Future<bool> loadMessageHistoryAround({
    required String conversationId,
    required String messageId,
    required int seq,
  }) async {
    historyLoads.add((
      conversationId: conversationId,
      messageId: messageId,
      seq: seq,
    ));
    final loader = onLoadHistory;
    if (loader == null) return false;
    return loader(conversationId, messageId, seq);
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
    expect(
      model.located.single,
      (
        conversationId: 'g',
        messageId: 'history-3',
        seq: 3,
        revision: 1,
      ),
      reason: 'the pane reports the target as shown only once it is on screen',
    );
    expect(model.failed, isEmpty);
    expect(model.historyLoads, isEmpty,
        reason: 'an already-loaded target needs no history load');
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);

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
    expect(model.located.single.messageId, 'history-40');
    expect(model.located.single.seq, 40);
    expect(model.failed, isEmpty);
    expect(find.byKey(const Key('message-locate-history-40')), findsNothing);
  });

  testWidgets(
      'an unavailable target shows the notice and keeps the read position',
      (tester) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);
    await tester.drag(
      find.descendant(of: find.byType(ChatPane), matching: find.byType(ListView)),
      const Offset(0, 470),
    );
    await tester.pumpAndSettle();
    final before = _listOffset(tester);
    expect(before, greaterThan(48));

    model.newestEdgeReports.clear();
    model.open(messageId: 'history-not-loaded', seq: 999);
    await _settleLocate(tester);

    expect(model.historyLoads.single, (
      conversationId: 'g',
      messageId: 'history-not-loaded',
      seq: 999,
    ));
    expect(model.located, isEmpty);
    expect(model.failed.single.messageId, 'history-not-loaded');
    expect(model.failed.single.seq, 999);
    expect(model.failed.single.revision, 1);
    expect(model.newestEdgeReports, isEmpty,
        reason: 'a failed locate never reports or jumps to the newest edge');
    expect(_listOffset(tester), before,
        reason: 'the current list position is preserved');
    expect(find.byKey(const Key('message-locate-unavailable')), findsOneWidget);
    expect(find.text('原消息暂不可查看'), findsOneWidget);
    expect(
      find.byKey(const Key('message-locate-unavailable-detail')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('message-locate-history-not-loaded')),
      findsNothing,
    );
  });

  testWidgets('a missing target is loaded from bounded history then revealed',
      (tester) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);
    model.onLoadHistory = (conversationId, messageId, seq) async {
      model.messages = [
        ShellMessage(id: 'history-backfill', text: '补拉回来的原消息'),
        ...model.messages,
      ];
      model.notifyListeners();
      return true;
    };
    model.newestEdgeReports.clear();
    model.open(messageId: 'history-backfill', seq: 1);
    await _settleLocate(tester);

    expect(model.historyLoads, hasLength(1));
    expect(find.text('补拉回来的原消息').hitTestable(), findsOneWidget);
    expect(
      find.byKey(const Key('message-locate-history-backfill')),
      findsOneWidget,
    );
    expect(model.located.single.messageId, 'history-backfill');
    expect(model.failed, isEmpty);
    expect(model.newestEdgeReports, isEmpty);
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);
    expect(_listOffset(tester), greaterThan(48));
  });

  testWidgets('a recalled target is not shown and keeps the read position',
      (tester) async {
    _setViewport(tester);
    final model = _LocateModel();
    model.messages = [
      const ShellMessage(id: 'history-recalled', text: '消息已撤回', recalled: true),
      ...model.messages,
    ];
    await _pumpChat(tester, model);
    await tester.drag(
      find.descendant(of: find.byType(ChatPane), matching: find.byType(ListView)),
      const Offset(0, 470),
    );
    await tester.pumpAndSettle();
    final before = _listOffset(tester);
    model.newestEdgeReports.clear();
    model.open(messageId: 'history-recalled', seq: 1);
    await _settleLocate(tester);

    expect(model.historyLoads, isEmpty);
    expect(model.located, isEmpty);
    expect(model.failed.single.messageId, 'history-recalled');
    expect(model.newestEdgeReports, isEmpty);
    expect(_listOffset(tester), before);
    expect(find.byKey(const Key('message-locate-unavailable')), findsOneWidget);
    expect(
      find.byKey(const Key('message-locate-history-recalled')),
      findsNothing,
    );
  });

  testWidgets('a failure at the newest edge holds until the user returns',
      (tester) async {
    _setViewport(tester);
    final model = _LocateModel();
    await _pumpChat(tester, model);
    model.newestEdgeReports.clear();
    model.open(messageId: 'history-missing', seq: 900);
    await _settleLocate(tester);
    expect(model.failed, hasLength(1));
    expect(model.newestEdgeReports, isEmpty,
        reason: 'the failure itself never releases the read position');
    expect(find.byKey(const Key('message-locate-unavailable')), findsOneWidget);

    // Leaving the newest edge and coming back is a real return: the notice is
    // cleared and the newest edge is reported so the read ceiling is released.
    final position = tester.state<ScrollableState>(_messageScrollable).position;
    position.jumpTo(200);
    await tester.pump();
    expect(model.newestEdgeReports, isEmpty);
    position.jumpTo(0);
    await tester.pump();
    expect(model.newestEdgeReports, ['g']);
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);
  });

  testWidgets('a newer locate supersedes one waiting on history', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    final pending = Completer<bool>();
    model.onLoadHistory = (conversationId, messageId, seq) {
      if (messageId == 'history-missing') return pending.future;
      return Future<bool>.value(false);
    };
    await _pumpChat(tester, model);
    model.open(messageId: 'history-missing', seq: 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(model.historyLoads.single.messageId, 'history-missing');

    model.open(messageId: 'history-3', seq: 3);
    await _settleLocate(tester);
    expect(model.located.single.messageId, 'history-3');
    expect(find.byKey(const Key('message-locate-history-3')), findsOneWidget);

    pending.complete(false);
    // A few frames are enough for the superseded loop to resume and bail; do
    // not advance past the highlight timeout on the active locate.
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(model.failed, isEmpty,
        reason: 'the superseded locate reports nothing');
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);
    expect(find.byKey(const Key('message-locate-history-3')), findsOneWidget);
  });

  testWidgets('a conversation switch mid-locate cancels without a notice', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    model.conversations = const [
      ShellConversation(id: 'g', title: 'QA-Group', kind: 'group'),
      ShellConversation(id: 'other', title: 'Other', kind: 'group'),
    ];
    final pending = Completer<bool>();
    model.onLoadHistory = (_, _, _) => pending.future;
    await _pumpChat(tester, model);
    model.open(messageId: 'history-missing', seq: 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(model.historyLoads, hasLength(1));

    model.messages = [const ShellMessage(id: 'other-1', text: '另一个会话')];
    model.selectedConversationId = 'other';
    model.notifyListeners();
    await tester.pump();
    pending.complete(true);
    await _settleLocate(tester);

    expect(model.located, isEmpty);
    expect(model.failed, isEmpty);
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);
    expect(find.text('另一个会话').hitTestable(), findsOneWidget);
  });

  testWidgets('an account switch mid-locate cancels without a notice', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    final pending = Completer<bool>();
    model.onLoadHistory = (_, _, _) => pending.future;
    await _pumpChat(tester, model);
    model.open(messageId: 'history-missing', seq: 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(model.historyLoads, hasLength(1));

    model.connectedAccountId = 'bob';
    model.notifyListeners();
    await tester.pump();
    pending.complete(true);
    await _settleLocate(tester);

    expect(model.located, isEmpty);
    expect(model.failed, isEmpty);
    expect(find.byKey(const Key('message-locate-unavailable')), findsNothing);
  });

  testWidgets('a new message during the locate reveal waits for the target', (
    tester,
  ) async {
    _setViewport(tester);
    final model = _LocateModel();
    final pending = Completer<bool>();
    model.onLoadHistory = (conversationId, messageId, seq) async {
      final ok = await pending.future;
      if (ok) {
        model.messages = [
          const ShellMessage(id: 'history-backfill', text: '补拉的原消息'),
          ...model.messages,
        ];
      }
      return ok;
    };
    await _pumpChat(tester, model);
    model.newestEdgeReports.clear();
    model.open(messageId: 'history-backfill', seq: 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(model.historyLoads, hasLength(1));

    // A new message arrives at the newest edge while the locate is pending.
    model.messages = [
      ...model.messages,
      const ShellMessage(
        id: 'history-41',
        text: '定位期间到达的新消息',
        outgoing: true,
      ),
    ];
    model.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(model.newestEdgeReports, isEmpty,
        reason: 'the pending locate never releases the read ceiling');
    expect(model.located, isEmpty);

    pending.complete(true);
    await _settleLocate(tester);
    expect(model.located.single.messageId, 'history-backfill');
    expect(
      find.byKey(const Key('message-locate-history-backfill')),
      findsOneWidget,
    );
    expect(model.newestEdgeReports, isEmpty,
        reason: 'showing an older target does not reach the newest edge');
    expect(model.failed, isEmpty);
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
