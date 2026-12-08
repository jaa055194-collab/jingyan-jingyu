import 'package:client_flutter/features/brain/meme_library_screen.dart';
import 'package:client_flutter/net/meme_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

MemeItem item({
  String id = 'general-666',
  MemeLayer layer = MemeLayer.general,
  MemeSource source = MemeSource.builtin,
  bool canEdit = false,
  String reply = '666',
  List<String> keywords = const <String>['666'],
}) => MemeItem(
  id: id,
  layer: layer,
  reply: reply,
  regexTriggers: const <String>[],
  keywords: keywords,
  occasion: null,
  relationship: null,
  expiresAt: null,
  source: source,
  canEdit: canEdit,
  ownerId: canEdit ? 'owner' : null,
  createdAt: source == MemeSource.builtin ? null : DateTime.utc(2026, 12, 8),
);

MemeProposal proposal({String id = 'proposal-1'}) => MemeProposal(
  id: id,
  status: MemeProposalStatus.pending,
  reply: '今晚吃鸡',
  regexTriggers: const <String>['吃鸡'],
  keywords: const <String>[],
  occasion: null,
  relationship: null,
  expiresAt: null,
  reason: '我们之间可以这么玩',
  createdAt: DateTime.utc(2026, 12, 8),
  decidedAt: null,
);

void main() {
  testWidgets('without host bindings the screen is an honest unbound state', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: MemeLibraryScreen()));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('meme-library-unbound')), findsOneWidget);
    expect(find.textContaining('接入宿主连接后显示'), findsOneWidget);
    expect(find.byKey(const Key('meme-library-create')), findsNothing);
  });

  testWidgets(
    'layers show host ownership, built-ins stay read-only, circle sharing is explicit',
    (tester) async {
      var proposalsCall = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: MemeLibraryScreen(
            loadProfiles: () async => const [
              MemeAiProfile(id: 'profile', displayName: '小鲸'),
            ],
            loadMemes: (_) async => [
              item(),
              item(
                id: 'circle-1',
                layer: MemeLayer.circle,
                source: MemeSource.user,
                reply: '圈内摸鱼',
                keywords: const <String>['摸鱼'],
              ),
              item(
                id: 'personal-1',
                layer: MemeLayer.personal,
                source: MemeSource.user,
                canEdit: true,
                reply: '我们的小暗号',
                keywords: const <String>['小暗号'],
              ),
            ],
            updateMeme: (_, id, draft) async => item(
              id: id,
              layer: MemeLayer.personal,
              source: MemeSource.user,
              canEdit: true,
              reply: draft.reply,
            ),
            deleteMeme: (_, _) async {},
            loadProposals: (_) async {
              proposalsCall++;
              return [];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('小鲸'), findsOneWidget);
      expect(find.byKey(const Key('meme-item-general-666')), findsOneWidget);
      expect(find.textContaining('内置梗随版本更新'), findsOneWidget);
      expect(find.byKey(const Key('meme-edit-general-666')), findsNothing);
      expect(find.byKey(const Key('meme-delete-general-666')), findsNothing);

      await tester.tap(find.text('圈内'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-item-circle-1')), findsOneWidget);
      expect(find.textContaining('宿主圈子共享'), findsOneWidget);
      expect(find.byKey(const Key('meme-edit-circle-1')), findsNothing);

      await tester.tap(find.text('个人'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-item-personal-1')), findsOneWidget);
      expect(find.textContaining('仅你与这个 AI'), findsOneWidget);
      expect(find.byKey(const Key('meme-edit-personal-1')), findsOneWidget);
      expect(find.byKey(const Key('meme-delete-personal-1')), findsOneWidget);
      expect(proposalsCall, 1);
    },
  );

  testWidgets(
    'creating a personal meme sends a strict draft and updates list',
    (tester) async {
      MemeDraft? submitted;
      await tester.pumpWidget(
        MaterialApp(
          home: MemeLibraryScreen(
            loadProfiles: () async => const [
              MemeAiProfile(id: 'profile', displayName: '小鲸'),
            ],
            loadMemes: (_) async => [],
            loadProposals: (_) async => [],
            createMeme: (_, draft) async {
              submitted = draft;
              return item(
                id: 'personal-2',
                layer: MemeLayer.personal,
                source: MemeSource.user,
                canEdit: true,
                reply: draft.reply,
                keywords: draft.keywords,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('个人'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-library-empty')), findsOneWidget);
      await tester.tap(find.byKey(const Key('meme-library-create')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-form-reply')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('meme-form-reply')),
        '我们的新暗号',
      );
      await tester.enterText(
        find.byKey(const Key('meme-form-keywords')),
        '新暗号，暗号',
      );
      await tester.tap(find.byKey(const Key('meme-form-save')));
      await tester.pumpAndSettle();
      expect(submitted, isNotNull);
      expect(submitted!.layer, MemeLayer.personal);
      expect(submitted!.reply, '我们的新暗号');
      expect(submitted!.keywords, ['新暗号', '暗号']);
      expect(find.byKey(const Key('meme-item-personal-2')), findsOneWidget);
    },
  );

  testWidgets(
    'AI proposals require explicit approval before entering personal memes',
    (tester) async {
      var proposals = <MemeProposal>[proposal()];
      MemeProposalDecision? decision;
      await tester.pumpWidget(
        MaterialApp(
          home: MemeLibraryScreen(
            loadProfiles: () async => const [
              MemeAiProfile(id: 'profile', displayName: '小鲸'),
            ],
            loadMemes: (_) async => [
              item(
                id: 'personal-1',
                layer: MemeLayer.personal,
                source: MemeSource.user,
                canEdit: true,
              ),
            ],
            loadProposals: (_) async => proposals,
            decideProposal: (_, id, value) async {
              decision = value;
              proposals = [];
              return MemeDecisionResult(
                proposal: MemeProposal(
                  id: id,
                  status: MemeProposalStatus.approved,
                  reply: '今晚吃鸡',
                  regexTriggers: const <String>['吃鸡'],
                  keywords: const <String>[],
                  occasion: null,
                  relationship: null,
                  expiresAt: null,
                  reason: null,
                  createdAt: DateTime.utc(2026, 12, 8),
                  decidedAt: DateTime.utc(2026, 12, 8, 1),
                ),
                meme: item(
                  id: 'meme-$id',
                  layer: MemeLayer.personal,
                  source: MemeSource.aiApproved,
                  canEdit: true,
                  reply: '今晚吃鸡',
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('待批准'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-proposal-proposal-1')), findsOneWidget);
      expect(find.textContaining('未批准不会生效'), findsOneWidget);
      await tester.tap(find.byKey(const Key('meme-approve-proposal-1')));
      await tester.pumpAndSettle();
      expect(find.textContaining('批准后会进入个人梗'), findsOneWidget);
      expect(decision, isNull);
      await tester.tap(find.byKey(const Key('meme-decision-confirm')));
      await tester.pumpAndSettle();
      expect(decision, MemeProposalDecision.approve);
      expect(find.byKey(const Key('meme-proposal-proposal-1')), findsNothing);
      await tester.tap(find.text('个人'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('meme-item-meme-proposal-1')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'load failure stays retryable and late session changes clear data',
    (tester) async {
      var calls = 0;
      final changes = ValueNotifier<int>(0);
      Object? context = 'session-a';
      await tester.pumpWidget(
        MaterialApp(
          home: MemeLibraryScreen(
            loadProfiles: () async => const [
              MemeAiProfile(id: 'profile', displayName: '小鲸'),
            ],
            loadMemes: (_) async {
              calls++;
              if (calls == 1) throw const FormatException('offline');
              return [item(canEdit: true, source: MemeSource.user, id: 'm1')];
            },
            loadProposals: (_) async => [],
            sessionContext: () => context,
            sessionChanges: changes,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-library-failed')), findsOneWidget);
      expect(find.textContaining('不会自动重试'), findsOneWidget);
      expect(calls, 1);
      await tester.tap(find.byKey(const Key('meme-library-retry')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.byKey(const Key('meme-item-m1')), findsOneWidget);
      context = 'session-b';
      changes.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('meme-item-m1')), findsNothing);
      expect(find.textContaining('登录状态已变化'), findsOneWidget);
      changes.dispose();
    },
  );
}
