import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/chat/peer_identity.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _Model extends TestShellModel {
  _Model() {
    connectedAccountId = 'owner';
    online = true;
    queuedCount = 0;
    selectedConversationId = 'ai';
    conversations = const [
      ShellConversation(
        id: 'friend',
        kind: 'direct',
        title: '私聊',
        preview: '明天的周会',
        peer: ShellPeer(accountId: 'friend-id', defaultName: '阿鱼'),
      ),
      ShellConversation(
        id: 'ai',
        kind: 'direct',
        title: '私聊',
        preview: '一起散步吧',
        peer: ShellPeer(
          accountId: 'partner-id',
          defaultName: '海鲸',
          remark: '小鲸',
          isAi: true,
        ),
      ),
      ShellConversation(id: 'g', kind: 'group', title: '周末徒步'),
    ];
    messages = [
      for (var i = 0; i < 45; i++)
        ShellMessage(
          id: 'm$i',
          text: '历史记录 $i',
          outgoing: i % 3 == 0,
          sentAt: DateTime(2026, 1, 1, 12, i),
        ),
      const ShellMessage(
        id: 'pending',
        text: '正在回复',
        aiDraft: true,
        status: '生成中',
      ),
    ];
  }

  @override
  String? selectedAttachmentName;
  int sends = 0;
  int attachmentSends = 0;
  @override
  Future<void> sendSelectedAttachment() async {
    attachmentSends++;
  }

  @override
  Future<void> sendMessage() async {
    sends++;
    await super.sendMessage();
  }

  @override
  bool get supportsVoiceRecording => true;
  @override
  bool get supportsFlashPhoto => true;
  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == 'ai' ? 'partner-id' : null;
}

Future<void> _pump(
  WidgetTester tester,
  _Model model, {
  bool overview = false,
  double scale = 1,
  ValueChanged<String>? onOpen,
  Future<void> Function(BuildContext, String, String)? onDsh,
}) async {
  tester.view.physicalSize = const Size(320, 740);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(scale),
          disableAnimations: true,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (context, _) => overview
              ? ConversationList(
                  model: model,
                  onSelected: (id) => model.selectConversation(id),
                )
              : ChatPane(
                  model: model,
                  onBack: () {},
                  onOpenCompanion: onOpen,
                  onOpenDshAssistant: onDsh,
                ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'overview finds real remarks, default names and previews and clears on identity change',
    (tester) async {
      final model = _Model();
      await _pump(tester, model, overview: true);
      expect(find.byKey(const Key('chat-pinned-companion')), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('小鲸')).dy,
        lessThan(tester.getTopLeft(find.text('阿鱼')).dy),
      );
      await tester.tap(find.byTooltip('搜索会话'));
      await tester.pumpAndSettle();
      final field = find.byKey(const Key('conversation-search-field'));
      for (final query in ['鲸', '海鲸', '散步']) {
        await tester.enterText(field, query);
        await tester.pumpAndSettle();
        expect(find.text('小鲸'), findsOneWidget);
        expect(find.text('阿鱼'), findsNothing);
      }
      await tester.enterText(field, '不存在');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的会话'), findsOneWidget);
      model.connectedAccountId = 'another-owner';
      model.notifyListeners();
      await tester.pumpAndSettle();
      expect(field, findsNothing);
      expect(find.text('周末徒步'), findsOneWidget);
    },
  );

  testWidgets(
    'DSH opens once, without sending, and returns to the same draft, attachment and history offset',
    (tester) async {
      final model = _Model()..selectedAttachmentName = 'note.txt';
      final opened = <String>[];
      final requests = <(String, String)>[];
      final gate = Completer<void>();
      await _pump(
        tester,
        model,
        onOpen: opened.add,
        onDsh: (context, id, ai) async {
          requests.add((id, ai));
          await gate.future;
          if (!context.mounted) return;
          await Navigator.of(context).push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  Scaffold(appBar: AppBar(title: const Text('DSH 工作区'))),
            ),
          );
        },
      );
      await tester.tap(find.byKey(const Key('chat-companion-profile')));
      expect(opened, ['partner-id']);
      await tester.enterText(find.byKey(const Key('composer')), '已经写好的正文');
      await tester.pumpAndSettle();
      final controller = tester
          .widget<ListView>(find.byType(ListView))
          .controller!;
      controller.jumpTo(350);
      await tester.pumpAndSettle();
      final before = controller.offset;
      final history = model.messages;
      final pane = tester.state(find.byType(ChatPane));
      final assistant = find.byKey(const Key('chat-intent-assistant'));
      final send = find.widgetWithIcon(IconButton, Icons.send);
      final sendBeforeRebuild = tester.widget<IconButton>(send).onPressed!;
      final sendAttachmentBeforeRebuild = tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '发送附件'))
          .onPressed!;
      await tester.tap(assistant);
      await tester.tap(assistant);
      sendBeforeRebuild();
      sendAttachmentBeforeRebuild();
      await tester.pumpAndSettle();
      expect(requests, [('ai', 'partner-id')]);
      expect(find.byKey(const Key('chat-dsh-opening')), findsOneWidget);
      expect(tester.widget<IconButton>(send).onPressed, isNull);
      expect(model.sends, 0);
      expect(model.attachmentSends, 0);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('DSH 工作区'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat-dsh-opening')), findsNothing);
      expect(tester.state(find.byType(ChatPane)), same(pane));
      expect(tester.widget<IconButton>(send).onPressed, isNotNull);
      expect(model.sends, 0);
      expect(model.draft, '已经写好的正文');
      expect(model.selectedAttachmentName, 'note.txt');
      expect(model.attachmentSends, 0);
      expect(identical(model.messages, history), isTrue);
      expect(controller.offset, before);
      expect(model.selectedConversationId, 'ai');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('missing DSH does not send or insert a template', (tester) async {
    final model = _Model()..drafts['ai'] = '保留这段话';
    await _pump(tester, model);
    await tester.tap(find.text('助手'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无法使用本机 DSH 助手'), findsOneWidget);
    expect(model.sends, 0);
    expect(model.draft, '保留这段话');
    expect(find.text('列清单'), findsNothing);
  });

  testWidgets('late DSH failure cannot interrupt the next account', (
    tester,
  ) async {
    final model = _Model();
    final first = Completer<void>();
    final second = Completer<void>();
    final owners = <String?>[];
    await _pump(
      tester,
      model,
      onDsh: (context, id, ai) {
        owners.add(model.connectedAccountId);
        return owners.length == 1 ? first.future : second.future;
      },
    );
    await tester.tap(find.text('助手'));
    await tester.pumpAndSettle();
    model.connectedAccountId = 'another-owner';
    model.updateDraft('新账号草稿');
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chat-dsh-opening')), findsNothing);
    await tester.tap(find.text('助手'));
    await tester.pumpAndSettle();
    expect(owners, ['owner', 'another-owner']);
    first.completeError(StateError('old workspace'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无法使用本机 DSH 助手'), findsNothing);
    expect(find.byKey(const Key('chat-dsh-opening')), findsOneWidget);
    second.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chat-dsh-opening')), findsNothing);
    expect(model.draft, '新账号草稿');
    expect(model.sends, 0);
  });

  testWidgets(
    'a selected starter is editable before send and is scoped to the original peer',
    (tester) async {
      final model = _Model()..drafts['ai'] = '项目会议';
      await _pump(tester, model);
      expect(find.byTooltip('任务模板与聊天开场白'), findsOneWidget);
      await tester.tap(find.byKey(const Key('chat-intent-tools')));
      await tester.pumpAndSettle();
      expect(model.draft, '项目会议');
      await tester.tap(find.text('列清单'));
      await tester.pumpAndSettle();
      expect(model.draft, '帮我把下面的内容整理成待办清单。\n项目会议');
      expect(model.messages.last.id, 'pending');
      await tester.tap(find.byKey(const Key('chat-intent-tools')));
      await tester.pumpAndSettle();
      await model.selectConversation('friend');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('聊聊今天'));
      await tester.tap(find.text('聊聊今天'));
      await tester.pumpAndSettle();
      expect(model.draft, isEmpty);
      expect(find.text('陪伴'), findsNothing);
      expect(find.text('助手'), findsNothing);
      await model.selectConversation('g');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat-intent-tools')), findsNothing);
    },
  );

  testWidgets(
    'AI messages use grouped reply portraits and soft outgoing colors at large type',
    (tester) async {
      final model = _Model()
        ..messages = const [
          ShellMessage(id: 'sent', text: '天气好吗？', outgoing: true),
          ShellMessage(id: 'first', text: '太阳出来了。'),
          ShellMessage(id: 'last', text: '要一起出门吗？'),
        ];
      await _pump(tester, model, scale: 2);
      expect(find.byKey(const Key('chat-reply-avatar-first')), findsNothing);
      expect(find.byKey(const Key('chat-reply-avatar-last')), findsOneWidget);
      final bubble = tester.widget<Container>(
        find.byKey(const Key('message-bubble-sent')),
      );
      expect(
        (bubble.decoration! as ShapeDecoration).color,
        JyPalette.light.signalSoft,
      );
      expect(
        tester.getSize(find.byKey(const Key('chat-intent-assistant'))).height,
        greaterThanOrEqualTo(48),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
