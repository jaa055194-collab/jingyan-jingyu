import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/chat/peer_identity.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

ShellConversation _withRemark(ShellConversation conversation, String remark) {
  final ShellPeer peer = conversation.peer!;
  return ShellConversation(
    id: conversation.id,
    title: conversation.title,
    preview: conversation.preview,
    unread: conversation.unread,
    kind: conversation.kind,
    ownerAccountId: conversation.ownerAccountId,
    lastActivityAt: conversation.lastActivityAt,
    peer: ShellPeer(
      accountId: peer.accountId,
      defaultName: peer.defaultName,
      remark: remark,
      isAi: peer.isAi,
    ),
  );
}

/// A signed-in shell with one friend chat, one own-AI chat and one group. The
/// two direct rows carry only the neutral host title; the peer identity is
/// what must name them.
class _PeerModel extends TestShellModel {
  _PeerModel({String? selected}) {
    connectedAccountId = 'alice';
    online = true;
    queuedCount = 0;
    conversations = const <ShellConversation>[
      ShellConversation(
        id: 'friend',
        title: '私聊',
        preview: '周六的展我买到票了！',
        kind: 'direct',
        peer: ShellPeer(accountId: 'bob', defaultName: '林雾'),
      ),
      ShellConversation(
        id: 'ai',
        title: '私聊',
        preview: '明早有雨，出门记得带伞。',
        kind: 'direct',
        peer: ShellPeer(accountId: 'ai-1', defaultName: '米粒', isAi: true),
      ),
      ShellConversation(
        id: 'group',
        title: '周末徒步小队',
        preview: '阿哲：集合时间改到 7:30',
        kind: 'group',
      ),
    ];
    selectedConversationId = selected;
    messages = const <ShellMessage>[
      ShellMessage(id: 'm1', text: '周六见', outgoing: false),
    ];
  }

  final List<(String, String)> remarkWrites = <(String, String)>[];

  /// When set, the double refuses every save with this final copy.
  String? refusal;

  @override
  Future<void> setPeerRemark(String accountId, String remark) async {
    final String? problem = peerRemarkError(remark.trim());
    if (problem != null) throw FormatException(problem);
    if (refusal != null) throw FormatException(refusal!);
    remarkWrites.add((accountId, remark.trim()));
    conversations = <ShellConversation>[
      for (final ShellConversation conversation in conversations)
        conversation.peer?.accountId == accountId
            ? _withRemark(conversation, remark.trim())
            : conversation,
    ];
    notifyListeners();
  }
}

Future<void> _pumpList(WidgetTester tester, _PeerModel model) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (_, _) =>
              ConversationList(model: model, onSelected: (_) {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpChat(
  WidgetTester tester,
  _PeerModel model, {
  double width = 390,
}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (_, _) => ChatPane(model: model, onBack: () {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

JyAvatar _rowAvatar(WidgetTester tester, String id) => tester.widget<JyAvatar>(
  find.descendant(of: find.byKey(ValueKey(id)), matching: find.byType(JyAvatar)),
);

String _headerTitle(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const Key('chat-title'))).data!;

void main() {
  testWidgets('direct rows show the peer default name, never the bare label', (
    tester,
  ) async {
    await _pumpList(tester, _PeerModel());

    expect(find.text('林雾'), findsOneWidget);
    expect(find.text('米粒'), findsOneWidget);
    expect(find.text('私聊'), findsNothing);
    // The friend is a person monogram, the own AI keeps the AI glyph.
    expect(_rowAvatar(tester, 'friend').kind, JyAvatarKind.person);
    expect(_rowAvatar(tester, 'friend').label, '林');
    expect(_rowAvatar(tester, 'ai').kind, JyAvatarKind.ai);
    expect(_rowAvatar(tester, 'group').kind, JyAvatarKind.group);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a chat with no known peer keeps the neutral title', (
    tester,
  ) async {
    final _PeerModel model = _PeerModel(selected: 'group');
    await _pumpChat(tester, model);

    expect(_headerTitle(tester), '周末徒步小队');
    expect(find.byKey(const Key('open-peer-remark')), findsNothing);
  });

  testWidgets('the chat header names the peer and offers the remark editor', (
    tester,
  ) async {
    await _pumpChat(tester, _PeerModel(selected: 'friend'));

    expect(_headerTitle(tester), '林雾');
    expect(
      tester.widget<JyAvatar>(find.byType(JyAvatar).first).label,
      '林雾',
    );
    expect(
      find.byKey(const Key('open-peer-remark')).hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('an own-AI chat shows the persona card name with the AI glyph', (
    tester,
  ) async {
    await _pumpChat(tester, _PeerModel(selected: 'ai'));

    expect(_headerTitle(tester), '米粒');
    expect(
      tester.widget<JyAvatar>(find.byType(JyAvatar).first).kind,
      JyAvatarKind.ai,
    );
  });

  testWidgets('a remark replaces the default name and clearing restores it', (
    tester,
  ) async {
    final _PeerModel model = _PeerModel(selected: 'friend');
    await _pumpChat(tester, model);

    await tester.tap(find.byKey(const Key('open-peer-remark')));
    await tester.pumpAndSettle();
    expect(find.text('设置备注'), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('peer-remark-default-name')))
          .data,
      '林雾',
    );
    expect(find.text('备注只保存在这台设备上，只有你能看到；清空后恢复默认名称。'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('peer-remark-input')), '老林');
    await tester.tap(find.byKey(const Key('peer-remark-save')));
    await tester.pumpAndSettle();

    expect(find.text('设置备注'), findsNothing);
    expect(model.remarkWrites, <(String, String)>[('bob', '老林')]);
    expect(_headerTitle(tester), '老林');

    // The list row of the same chat follows, still without the neutral label.
    await _pumpList(tester, model);
    expect(find.text('老林'), findsOneWidget);
    expect(find.text('林雾'), findsNothing);
    expect(find.text('私聊'), findsNothing);

    await _pumpChat(tester, model);
    await tester.tap(find.byKey(const Key('open-peer-remark')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byKey(const Key('peer-remark-input'))).controller!.text,
      '老林',
    );
    await tester.tap(find.byKey(const Key('peer-remark-clear')));
    await tester.pumpAndSettle();

    expect(model.remarkWrites.last, ('bob', ''));
    expect(_headerTitle(tester), '林雾');
  });

  testWidgets('the editor itself bounds the remark to the accepted length', (
    tester,
  ) async {
    final _PeerModel model = _PeerModel(selected: 'friend');
    await _pumpChat(tester, model);

    await tester.tap(find.byKey(const Key('open-peer-remark')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('peer-remark-input')),
      'x' * (peerRemarkMaxCharacters + 6),
    );
    await tester.tap(find.byKey(const Key('peer-remark-save')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('peer-remark-error')), findsNothing);
    expect(model.remarkWrites.single.$1, 'bob');
    expect(model.remarkWrites.single.$2.length, peerRemarkMaxCharacters);
    expect(_headerTitle(tester).length, peerRemarkMaxCharacters);
  });

  testWidgets('a refused save keeps the dialog open with the reason', (
    tester,
  ) async {
    final _PeerModel model = _PeerModel(selected: 'friend')
      ..refusal = '备注保存失败，请稍后重试';
    await _pumpChat(tester, model);

    await tester.tap(find.byKey(const Key('open-peer-remark')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('peer-remark-input')), '老林');
    await tester.tap(find.byKey(const Key('peer-remark-save')));
    await tester.pumpAndSettle();

    expect(find.text('设置备注'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('peer-remark-error'))).data,
      '备注保存失败，请稍后重试',
    );
    expect(model.remarkWrites, isEmpty);
    expect(_headerTitle(tester), '林雾');

    model.refusal = null;
    await tester.tap(find.byKey(const Key('peer-remark-save')));
    await tester.pumpAndSettle();
    expect(find.text('设置备注'), findsNothing);
    expect(model.remarkWrites.single, ('bob', '老林'));
    expect(_headerTitle(tester), '老林');
  });

  testWidgets('the remark editor stays reachable on a narrow pane', (
    tester,
  ) async {
    await _pumpChat(tester, _PeerModel(selected: 'ai'), width: 320);

    expect(
      find.byKey(const Key('open-peer-remark')).hitTestable(),
      findsOneWidget,
    );
    expect(_headerTitle(tester), '米粒');
    expect(tester.takeException(), isNull);
  });
}
