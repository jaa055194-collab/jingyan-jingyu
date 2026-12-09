import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/ui/jy_interaction.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:client_flutter/ui/jy_surfaces.dart';
import 'package:client_flutter/ui/jy_tokens.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A same-day fixture time, anchored to local noon instead of "now". Plain
/// "minutes ago" straddles midnight during the first 40 minutes of a day and
/// puts a day boundary between two rows that must stay joined or capsule-free
/// (a real time-of-day failure in CI at 00:38 UTC, unrelated to any source
/// change).
DateTime _minutesAgo(int minutes) {
  final now = DateTime.now();
  return DateTime(
    now.year,
    now.month,
    now.day,
    12,
  ).subtract(Duration(minutes: minutes));
}

/// A direct chat with timestamps, for capsules and grouping.
class _ChatModel extends TestShellModel {
  _ChatModel({List<ShellMessage>? rows, bool online = true}) {
    connectedAccountId = 'owner';
    selectedConversationId = 'a';
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'a', title: '林雾', kind: 'direct'),
      ShellConversation(id: 'g', title: '周末徒步小队', kind: 'group'),
    ];
    messages = rows ?? const [];
    this.online = online;
  }

  void receive(ShellMessage message) {
    messages = [...messages, message];
    notifyListeners();
  }
}

/// The canonical owner↔own-AI direct chat, so the header uses the light core.
class _PartnerModel extends _ChatModel {
  _PartnerModel()
    : super(
        rows: [
          ShellMessage(
            id: 'reply',
            text: '明早有雨，出门记得带伞。',
            senderOwnedAi: true,
            sentAt: _minutesAgo(5),
          ),
        ],
      );

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-xiaojing', displayName: '小鲸', disabled: false),
  ];

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-xiaojing',
        revision: 1,
        enabled: true,
        conversationId: 'a',
      );
}

Future<void> _pumpChat(
  WidgetTester tester,
  ShellViewModel model, {
  double width = 390,
  double height = 844,
  double textScale = 1,
  bool reduceMotion = false,
  bool settle = true,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reduceMotion,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (_, _) => ChatPane(model: model),
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

List<double> _entranceOpacities(WidgetTester tester, String messageId) {
  final item = find.byKey(ValueKey(messageId));
  return tester
      .widgetList<Opacity>(
        find.descendant(of: item, matching: find.byType(Opacity)),
      )
      .map((opacity) => opacity.opacity)
      .toList();
}

void main() {
  group('time capsules and bubble grouping', () {
    testWidgets('capsules separate days and >10 min gaps, never <=5 min', (
      tester,
    ) async {
      final rows = [
        ShellMessage(id: 'm1', text: '第一条', sentAt: _minutesAgo(40)),
        ShellMessage(id: 'm2', text: '紧接着', sentAt: _minutesAgo(37)),
        ShellMessage(id: 'm3', text: '过了很久', sentAt: _minutesAgo(20)),
        ShellMessage(
          id: 'm4',
          text: '跨天了',
          sentAt: DateTime.now().subtract(const Duration(days: 2)),
        ),
      ];
      final model = _ChatModel(rows: rows);
      await _pumpChat(tester, model);

      // m1 opens the known window, m3 is >10 min later, m4 is another day.
      expect(find.byKey(const Key('message-time-m1')), findsOneWidget);
      expect(find.byKey(const Key('message-time-m2')), findsNothing);
      expect(find.byKey(const Key('message-time-m3')), findsOneWidget);
      expect(find.byKey(const Key('message-time-m4')), findsOneWidget);

      // The capsule is centered and uses the quiet caption colour.
      final capsule = find.byKey(const Key('message-time-m1'));
      expect(tester.getCenter(capsule).dx, closeTo(390 / 2, 1));
      final style = tester.widget<Text>(capsule).style!;
      expect(style.color, JyPalette.light.text3);
      expect(style.fontFeatures, isNotEmpty);
      expect(tester.widget<Text>(capsule).data, isNotEmpty);
    });

    testWidgets('joined rows use 4dp while separate segments keep 16dp', (
      tester,
    ) async {
      final model = _ChatModel(
        rows: [
          ShellMessage(id: 'a1', text: '连发一', sentAt: _minutesAgo(40)),
          ShellMessage(id: 'a2', text: '连发二', sentAt: _minutesAgo(39)),
          ShellMessage(id: 'a3', text: '换一段', sentAt: _minutesAgo(20)),
        ],
      );
      await _pumpChat(tester, model);
      final first = tester.getRect(find.byKey(const Key('message-bubble-a1')));
      final second = tester.getRect(find.byKey(const Key('message-bubble-a2')));
      final third = tester.getRect(find.byKey(const Key('message-bubble-a3')));
      expect(second.top - first.bottom, JySpace.xs);
      expect(third.top - second.bottom, greaterThan(JySpace.lg));
    });

    testWidgets('the other side never joins in a group without a sender id', (
      tester,
    ) async {
      final model = _ChatModel(
        rows: [
          ShellMessage(id: 'g1', text: '甲', sentAt: _minutesAgo(40)),
          ShellMessage(id: 'g2', text: '乙', sentAt: _minutesAgo(39)),
        ],
      )..selectedConversationId = 'g';
      await _pumpChat(tester, model);
      final first = tester.getRect(find.byKey(const Key('message-bubble-g1')));
      final second = tester.getRect(find.byKey(const Key('message-bubble-g2')));
      expect(second.top - first.bottom, JySpace.lg);
    });
  });

  group('honest message tail', () {
    testWidgets('ordinary sent rows lose the repeated 「已发送」 label', (
      tester,
    ) async {
      final model = _ChatModel(
        rows: [
          ShellMessage(id: 'ok', text: '普通消息', sentAt: _minutesAgo(3)),
          ShellMessage(
            id: 'pending',
            text: '等待补传的消息',
            outgoing: true,
            status: '等待补传',
            sentAt: _minutesAgo(2),
          ),
          ShellMessage(
            id: 'failed',
            text: '发送失败的消息',
            outgoing: true,
            status: '发送失败',
            sentAt: _minutesAgo(1),
          ),
          ShellMessage(
            id: 'edited',
            text: '改过',
            outgoing: true,
            edited: true,
            sentAt: _minutesAgo(1),
          ),
        ],
      );
      await _pumpChat(tester, model);
      expect(find.text('已发送'), findsNothing);
      expect(find.byKey(const Key('message-status-ok')), findsNothing);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('message-status-pending')))
            .data,
        '等待补传',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('message-status-failed')))
            .data,
        '发送失败',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('message-edited-edited')))
            .data,
        '已编辑',
      );
    });
  });

  group('empty conversation is the focus', () {
    testWidgets('online: identity, honest detail and one real next step', (
      tester,
    ) async {
      final model = _ChatModel();
      await _pumpChat(tester, model);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat-empty-title'))).data,
        '林雾',
      );
      expect(find.text('还没有消息'), findsOneWidget);
      expect(find.text('发一条消息，开始这段对话。'), findsOneWidget);
      expect(
        find.byKey(const Key('chat-empty-start')).hitTestable(),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('chat-empty-start')));
      await tester.pump();
      final editable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const Key('composer')),
          matching: find.byType(EditableText),
        ),
      );
      expect(editable.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);
    });

    testWidgets('offline: grey state, queue explanation, no fake action', (
      tester,
    ) async {
      final model = _ChatModel(online: false);
      await _pumpChat(tester, model);
      expect(find.text('还没有消息'), findsOneWidget);
      expect(find.text('离线时发出的文字消息会先排队，联网后会自动尝试发送。'), findsOneWidget);
      expect(find.byKey(const Key('chat-empty-offline')), findsOneWidget);
      expect(find.byKey(const Key('chat-empty-start')), findsNothing);
      expect(find.textContaining('自动发送'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('200% text and a short viewport scroll instead of clipping', (
      tester,
    ) async {
      final model = _ChatModel();
      await _pumpChat(tester, model, width: 360, height: 560, textScale: 2);
      expect(find.text('还没有消息'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('opting into reduced motion ends the focal entrance', (
      tester,
    ) async {
      final model = _ChatModel();
      await _pumpChat(tester, model, settle: false);
      final focalOpacity = find.ancestor(
        of: find.byKey(const Key('chat-empty-title')),
        matching: find.byType(Opacity),
      );
      expect(focalOpacity, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 80));

      await _pumpChat(tester, model, reduceMotion: true, settle: false);
      expect(focalOpacity, findsNothing);
    });
  });

  group('message entrance', () {
    testWidgets('first screen fades once, then settles with no loop', (
      tester,
    ) async {
      final rows = [
        for (var i = 0; i < 3; i++)
          ShellMessage(id: 'e$i', text: '历史 $i', sentAt: _minutesAgo(30 - i)),
      ];
      await _pumpChat(tester, _ChatModel(rows: rows), settle: false);
      // The entrance starts at opacity 0 and is finite.
      final start = _entranceOpacities(tester, 'e2');
      expect(start, isNotEmpty);
      expect(start.every((value) => value < 1), isTrue);
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
      expect(
        _entranceOpacities(tester, 'e2').every((value) => value == 1),
        isTrue,
      );

      // A rebuild of the same rows must not replay the entrance.
      (tester.widget<ChatPane>(find.byType(ChatPane)).model as _ChatModel)
          .notifyListeners();
      await tester.pump();
      expect(
        _entranceOpacities(tester, 'e2').every((value) => value == 1),
        isTrue,
      );
    });

    testWidgets('a row that really arrived gets one short entrance', (
      tester,
    ) async {
      final model = _ChatModel(
        rows: [ShellMessage(id: 'new-1', text: '第一条', sentAt: _minutesAgo(2))],
      );
      await _pumpChat(tester, model);
      model.receive(
        ShellMessage(id: 'new-2', text: '刚到的消息', sentAt: _minutesAgo(0)),
      );
      await tester.pump();
      expect(
        _entranceOpacities(tester, 'new-2').every((value) => value < 1),
        isTrue,
      );
      await tester.pumpAndSettle();
      expect(
        _entranceOpacities(tester, 'new-2').every((value) => value == 1),
        isTrue,
      );
    });

    testWidgets('reduced motion shows rows at once', (tester) async {
      final model = _ChatModel(
        rows: [
          ShellMessage(id: 'r1', text: '一', sentAt: _minutesAgo(3)),
          ShellMessage(id: 'r2', text: '二', sentAt: _minutesAgo(2)),
        ],
      );
      await _pumpChat(tester, model, reduceMotion: true, settle: false);
      // Reduced motion leaves no entrance wrapper at all: the row is there.
      expect(_entranceOpacities(tester, 'r2'), isEmpty);
      expect(tester.binding.transientCallbackCount, 0);
      await tester.pumpAndSettle();
      expect(_entranceOpacities(tester, 'r2'), isEmpty);
    });

    testWidgets('opting into reduced motion ends a row entrance', (
      tester,
    ) async {
      final model = _ChatModel(
        rows: [
          ShellMessage(id: 'r1', text: '一', sentAt: _minutesAgo(3)),
          ShellMessage(id: 'r2', text: '二', sentAt: _minutesAgo(2)),
        ],
      );
      await _pumpChat(tester, model, settle: false);
      expect(_entranceOpacities(tester, 'r2'), isNotEmpty);
      await tester.pump(const Duration(milliseconds: 40));

      await _pumpChat(tester, model, reduceMotion: true, settle: false);
      expect(_entranceOpacities(tester, 'r2'), isEmpty);
    });
  });

  group('composer and header', () {
    testWidgets('composer is a floating overlay capsule with a real send key', (
      tester,
    ) async {
      final model = _ChatModel();
      await _pumpChat(tester, model);
      final capsule = tester.widget<JySlab>(
        find.byKey(const Key('chat-composer-capsule')),
      );
      expect(capsule.tone, JyTone.overlay);
      expect(capsule.floating, isTrue);
      expect(capsule.radius, JyRadius.xl);

      final field = tester.widget<TextField>(find.byKey(const Key('composer')));
      expect(field.maxLines, 5);
      expect(field.minLines, 1);

      final send = find.widgetWithIcon(IconButton, Icons.send);
      expect(tester.widget<IconButton>(send).onPressed, isNull);
      final feedback = find.ancestor(
        of: send,
        matching: find.byType(JyPressable),
      );
      expect(tester.widget<JyPressable>(feedback).enabled, isFalse);

      await tester.enterText(find.byKey(const Key('composer')), '你好');
      await tester.pump();
      expect(tester.widget<IconButton>(send).onPressed, isNotNull);
      expect(tester.widget<JyPressable>(feedback).enabled, isTrue);
    });

    testWidgets(
      'the header uses the identity avatar and the large title role',
      (tester) async {
        final model = _PartnerModel();
        await _pumpChat(tester, model);
        final title = tester.widget<Text>(find.byKey(const Key('chat-title')));
        expect(title.maxLines, 1);
        expect(title.style?.fontSize, 20);
        expect(
          find.byWidgetPredicate(
            (Widget widget) =>
                widget is JyAvatar && widget.kind == JyAvatarKind.ai,
          ),
          findsOneWidget,
        );
        // The AI reply still renders as a normal message bubble.
        expect(find.byKey(const Key('message-bubble-reply')), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const Key('chat-status'))).data,
          '已连接',
        );
      },
    );

    testWidgets('the header reports the honest offline line', (tester) async {
      final model = _ChatModel(online: false);
      await _pumpChat(tester, model);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat-status'))).data,
        '离线 · 消息将加入待发送队列',
      );
    });
  });
}
