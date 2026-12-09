import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// P0-1/P0-3 rendering: the pending echo, the AI reply preview and the failed
/// send's retry must all be visible states of the real chat pane.
class _PendingModel extends TestShellModel {
  _PendingModel() {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'g', title: '私聊', kind: 'direct'),
    ];
    selectedConversationId = 'g';
    messages = const [
      ShellMessage(id: 'canonical-1', text: '对方的消息'),
      ShellMessage(
        id: 'echo-1',
        text: '我刚发的消息',
        outgoing: true,
        status: '发送中',
        pending: true,
        clientMsgId: 'c-1',
      ),
      ShellMessage(
        id: 'ai-draft-req-1',
        text: 'AI 正在写的回复',
        status: 'AI 正在回复',
        aiDraft: true,
      ),
      ShellMessage(
        id: 'ai-draft-req-2',
        text: '半句',
        status: '回复失败：模型服务暂时不可用',
        aiDraft: true,
        aiDraftFailed: true,
      ),
      ShellMessage(
        id: 'c-2',
        text: '发送失败的消息',
        outgoing: true,
        status: '发送失败',
        retryable: true,
        clientMsgId: 'c-2',
      ),
    ];
  }

  final retried = <String>[];

  @override
  Future<void> retryFailedMessage(String clientMsgId) async {
    retried.add(clientMsgId);
  }
}

void main() {
  testWidgets('a pending echo renders at once with its sending state', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _PendingModel();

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

    expect(find.text('我刚发的消息'), findsOneWidget);
    expect(find.byKey(const Key('message-status-echo-1')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('message-status-echo-1'))).data,
      '发送中',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the AI reply preview renders as an incoming draft', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _PendingModel();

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

    expect(find.text('AI 正在写的回复'), findsOneWidget);
    expect(
      find.byKey(const Key('ai-draft-progress-ai-draft-req-1')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('message-status-ai-draft-req-1')))
          .data,
      'AI 正在回复',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed AI reply draft shows its reason and no progress marker',
      (
    tester,
  ) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _PendingModel();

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

    expect(find.text('半句'), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('message-status-ai-draft-req-2')))
          .data,
      '回复失败：模型服务暂时不可用',
    );
    expect(
      find.byKey(const Key('ai-draft-progress-ai-draft-req-2')),
      findsNothing,
    );
    // A streaming draft keeps its marker; only a finished failure drops it.
    expect(
      find.byKey(const Key('ai-draft-progress-ai-draft-req-1')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed send offers a retry that reuses its clientMsgId', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(392, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final model = _PendingModel();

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

    final retry = find.byKey(const Key('message-retry-c-2'));
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();

    expect(model.retried, ['c-2']);
    expect(tester.takeException(), isNull);
  });
}
