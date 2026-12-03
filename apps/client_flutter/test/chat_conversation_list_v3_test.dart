import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/ui/jy_palette.dart';
import 'package:client_flutter/ui/jy_presence.dart';
import 'package:client_flutter/ui/jy_surfaces.dart';
import 'package:client_flutter/ui/jy_tokens.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const String _partnerId = 'partner-chat';

/// A signed-in list with one friend, the own-AI partner chat and one group.
/// Every field the partner card needs can be made unavailable, so a test can
/// prove which evidence promotes a row and which keeps it plain.
class _ListModel extends TestShellModel {
  _ListModel({
    this.loaded = true,
    this.consentReady = true,
    this.consentEnabled = true,
    this.withPartnerRow = true,
    this.aiDisabled = false,
    this.stickyFor,
    bool online = true,
    String? selected,
  }) {
    connectedAccountId = 'owner-account';
    this.online = online;
    selectedConversationId = selected;
    conversations = <ShellConversation>[
      const ShellConversation(
        id: 'friend',
        title: '林雾',
        preview: '周六的展我买到票了！',
        unread: 2,
        kind: 'direct',
      ),
      if (withPartnerRow)
        const ShellConversation(
          id: _partnerId,
          title: '小鲸',
          preview: '明早有雨，出门记得带伞。',
          unread: 1,
          kind: 'direct',
        ),
      const ShellConversation(
        id: 'group',
        title: '周末徒步小队',
        preview: '阿哲：集合时间改到 7:30',
        unread: 12,
        kind: 'group',
      ),
    ];
  }

  final bool loaded;
  final bool consentReady;
  final bool consentEnabled;
  final bool withPartnerRow;
  final bool aiDisabled;

  /// Conversation id the runtime's membership proof names, or null.
  final String? stickyFor;

  @override
  bool get ownAiLoaded => loaded;

  @override
  List<ShellOwnedAi> get ownAiAccounts => <ShellOwnedAi>[
    ShellOwnedAi(
      accountId: 'ai-owner',
      displayName: '小鲸',
      disabled: aiDisabled,
    ),
  ];

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      ShellOwnAiDirectState(
        phase: consentReady
            ? ShellOwnAiDirectPhase.ready
            : ShellOwnAiDirectPhase.unknown,
        profileId: consentReady ? 'profile-owner' : null,
        revision: consentReady ? 1 : null,
        enabled: consentReady ? consentEnabled : null,
        conversationId: _partnerId,
      );

  @override
  String? stickyAiForConversation(String conversationId) =>
      stickyFor == conversationId ? 'ai-owner' : null;
}

/// Pumps a bare [ConversationList] and returns the ids its rows reported.
Future<List<String>> _pumpList(
  WidgetTester tester,
  _ListModel model, {
  double width = 390,
  double height = 844,
  double textScale = 1,
  Brightness brightness = Brightness.light,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final List<String> opened = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(brightness),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (_, _) =>
              ConversationList(model: model, onSelected: opened.add),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return opened;
}

Finder _row(String id) => find.byKey(ValueKey(id));

ListTile _tile(WidgetTester tester, String id) =>
    tester.widget<ListTile>(_row(id));

void main() {
  group('pinned AI conversation', () {
    testWidgets(
      'a proven own-AI direct chat is pinned once, on top, with its key',
      (tester) async {
        await _pumpList(tester, _ListModel());

        expect(_row(_partnerId), findsOneWidget);
        // One copy of the title only: the row moved, it was not duplicated.
        expect(find.text('小鲸'), findsOneWidget);
        // Telegram-style rows: a round avatar and the real preview, no soft
        // companion orb and no separate presence line.
        expect(find.byType(JyPresenceOrb), findsNothing);
        expect(find.text('在线'), findsNothing);

        final ListTile partner = _tile(tester, _partnerId);
        expect(partner.selected, isFalse);
        expect(partner.leading, isA<JyAvatar>());
        expect(partner.minTileHeight, 64);
        expect(partner.tileColor, isNull);
        expect((partner.subtitle! as Text).data, '明早有雨，出门记得带伞。');
        expect(
          tester
              .widget<JyBadge>(
                find.descendant(
                  of: _row(_partnerId),
                  matching: find.byType(JyBadge),
                ),
              )
              .count,
          1,
        );

        // Pinned above the plain rows, which keep their own order.
        expect(
          tester.getTopLeft(_row(_partnerId)).dy,
          lessThan(tester.getTopLeft(_row('friend')).dy),
        );
        expect(
          tester.getTopLeft(_row('friend')).dy,
          lessThan(tester.getTopLeft(_row('group')).dy),
        );
      },
    );

    testWidgets('tapping the row opens that conversation, busy disables it', (
      tester,
    ) async {
      final model = _ListModel();
      final List<String> opened = await _pumpList(tester, model);

      await tester.tap(_row(_partnerId));
      await tester.pump();
      expect(opened, <String>[_partnerId]);

      model.busy = true;
      model.notifyListeners();
      await tester.pump();
      expect(_tile(tester, _partnerId).onTap, isNull);
    });

    testWidgets('unproven partner data never promotes the row', (tester) async {
      final Map<String, _ListModel> cases = <String, _ListModel>{
        'AI list not loaded': _ListModel(loaded: false),
        'consent read not ready': _ListModel(consentReady: false),
        'consent closed': _ListModel(consentEnabled: false),
        'AI account disabled': _ListModel(aiDisabled: true),
        'conversation missing': _ListModel(withPartnerRow: false),
      };
      for (final MapEntry<String, _ListModel> entry in cases.entries) {
        await _pumpList(tester, entry.value);
        expect(find.byType(JyPresenceOrb), findsNothing, reason: entry.key);
        expect(find.text('在线'), findsNothing, reason: entry.key);
        if (entry.key == 'conversation missing') {
          expect(find.text('小鲸'), findsNothing, reason: entry.key);
          continue;
        }
        expect(_row(_partnerId), findsOneWidget, reason: entry.key);
        expect(find.text('小鲸'), findsOneWidget, reason: entry.key);
        expect(_tile(tester, _partnerId).tileColor, isNull, reason: entry.key);
        expect(_tile(tester, _partnerId).minTileHeight, 64, reason: entry.key);
      }
    });

    testWidgets('offline keeps the AI row plain, never fakes presence', (
      tester,
    ) async {
      await _pumpList(tester, _ListModel(online: false));

      expect(find.byType(JyPresenceOrb), findsNothing);
      expect(find.text('离线'), findsNothing);
      expect(find.text('在线'), findsNothing);
      expect(_tile(tester, _partnerId).tileColor, isNull);
      expect(_tile(tester, _partnerId).leading, isA<JyAvatar>());
    });

    testWidgets('the runtime membership proof also pins the conversation', (
      tester,
    ) async {
      // The runtime can prove the canonical owner+AI pair from the host's
      // direct-conversation list before the consent read has run.
      await _pumpList(
        tester,
        _ListModel(consentReady: false, stickyFor: _partnerId),
      );
      expect(find.byType(JyPresenceOrb), findsNothing);
      expect(find.text('小鲸'), findsOneWidget);
      expect(find.text('在线'), findsNothing);
      expect(_tile(tester, _partnerId).tileColor, isNull);
      expect(_tile(tester, _partnerId).minTileHeight, 64);
    });

    testWidgets('dark theme keeps the AI row on the normal surface', (
      tester,
    ) async {
      await _pumpList(tester, _ListModel(), brightness: Brightness.dark);

      expect(_tile(tester, _partnerId).tileColor, isNull);
      expect(_tile(tester, _partnerId).leading, isA<JyAvatar>());
    });
  });

  group('open rows', () {
    testWidgets('selection keeps the signalSoft fill, 3dp bar and 64dp row', (
      tester,
    ) async {
      final model = _ListModel(selected: 'friend');
      await _pumpList(tester, model);

      final ListTile tile = _tile(tester, 'friend');
      expect(tile.selected, isTrue);
      expect(tile.selectedTileColor, JyPalette.light.signalSoft);
      expect(
        find.descendant(
          of: find.byType(ListView),
          matching: find.byWidgetPredicate(
            (Widget widget) => widget is SizedBox && widget.width == 3,
          ),
        ),
        findsOneWidget,
      );
      // The design density is 64/72. ListTile's compact fallback can shrink
      // that a little under the test font, but a row never drops below a
      // touch target.
      expect(tile.minTileHeight, 64);
      expect(
        tester.getSize(_row('friend')).height,
        greaterThanOrEqualTo(JySpace.touchTarget),
      );
      expect(_tile(tester, _partnerId).minTileHeight, 64);
      expect(
        tester.getSize(_row(_partnerId)).height,
        greaterThanOrEqualTo(JySpace.touchTarget),
      );

      // The pinned row is a selection too: same signal fill, normal surface.
      model.selectedConversationId = _partnerId;
      model.notifyListeners();
      await tester.pump();
      expect(_tile(tester, _partnerId).selected, isTrue);
      expect(_tile(tester, _partnerId).tileColor, isNull);
      expect(
        _tile(tester, _partnerId).selectedTileColor,
        JyPalette.light.signalSoft,
      );
    });
  });

  group('action row and density', () {
    testWidgets('all three entries stay on the 320dp list column', (
      tester,
    ) async {
      await _pumpList(tester, _ListModel(), width: 320, height: 720);

      final Finder create = find.byKey(const Key('create-group'));
      final Finder refresh = find.byKey(const Key('refresh-conversations'));
      expect(create, findsOneWidget);
      expect(refresh, findsOneWidget);
      expect(tester.widget(create), isA<FilledButton>());
      // The secondary entries are text buttons, so the row still fits.
      expect(tester.getRect(create).height, greaterThanOrEqualTo(48));
      expect(tester.getRect(refresh).height, greaterThanOrEqualTo(48));
      expect(
        tester.getCenter(create).dy,
        closeTo(tester.getCenter(refresh).dy, 1),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('200% text wraps the action row and grows the rows', (
      tester,
    ) async {
      await _pumpList(
        tester,
        _ListModel(),
        width: 360,
        height: 640,
        textScale: 2,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('create-group')), findsOneWidget);
      expect(find.byKey(const Key('refresh-conversations')), findsOneWidget);
      expect(_row(_partnerId), findsOneWidget);
      expect(find.text('小鲸'), findsOneWidget);
      expect(find.text('在线'), findsNothing);
    });
  });
}
