import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/sticky/sticky_chat_banner.dart';
import 'package:client_flutter/features/sticky/sticky_notes_screen.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../ui_test.dart' show TestShellModel;

Map<String, Object?> _noteJson({
  String id = 'sticky-1',
  String text = '周五交报告',
}) => {
  'id': id,
  'aiAccountId': 'ai-1',
  'conversationId': 'canonical-direct',
  'kind': 'todo',
  'text': text,
  'quote': '周五要交报告',
  'sourceMessageIds': ['message-1'],
  'status': 'confirmed',
  'revision': 2,
  'boardRevision': 3,
  'dueAt': '2026-12-05T02:00:00.000Z',
  'utcOffsetMinutes': 480,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': null,
  'upgradedCommitmentId': null,
  'reminderDeliveredAt': null,
};

class _MemoryStore implements ClientPersistence {
  @override
  Future<Map<String, Object?>?> read() async => null;
  @override
  Future<void> write(Map<String, Object?> snapshot) async {}
}

class _Gateway implements StickyGateway {
  _Gateway({this.empty = false});
  final bool empty;
  StickyBoardSnapshot? boardOverride;

  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 50,
  }) async => boardOverride ??
      (empty
          ? const StickyBoardSnapshot(items: [], boardRevision: 0)
          : StickyBoardSnapshot(
              items: [StickyNote.fromJson(_noteJson())],
              boardRevision: 3,
            ));

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async => const StickyClearResult(
    clearedCount: 1,
    boardRevision: 4,
    applied: true,
  );
}

class _StickyModel extends TestShellModel {
  _StickyModel({required this.conversation, required this.state})
    : ownAi = const [
        ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
      ] {
    connectedAccountId = 'owner';
    online = true;
    conversations = [conversation];
    selectedConversationId = conversation.id;
    aiConsentGranted = true;
  }

  final ShellConversation conversation;
  final ShellOwnAiDirectState state;
  final List<ShellOwnedAi> ownAi;

  @override
  List<ShellOwnedAi> get ownAiAccounts => ownAi;

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      aiAccountId == 'ai-1' ? state : const ShellOwnAiDirectState();
}

StickyConversationBinding? _binding(
  _StickyModel model, {
  bool empty = false,
}) => StickyConversationBinding.fromModel(
  model,
  model.conversation.id,
  repository: OfflineStickyRepository(
    storage: _MemoryStore(),
    accountId: 'owner',
    aiAccountId: 'ai-1',
    api: () => _Gateway(empty: empty),
    isOnline: () => true,
  ),
);

Future<void> _pump(
  WidgetTester tester,
  _StickyModel model, {
  StickyConversationBinding? binding,
  bool explicit = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatPane(
          model: model,
          stickyBinding: explicit
              ? binding ?? _binding(model)
              : binding,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const canonical = ShellConversation(
    id: 'canonical-direct',
    title: '小鲸',
    kind: 'direct',
  );
  const ready = ShellOwnAiDirectState(
    phase: ShellOwnAiDirectPhase.ready,
    enabled: true,
    conversationId: 'canonical-direct',
  );

  testWidgets('canonical owner-AI DM shows the compact sticky banner', (
    tester,
  ) async {
    final model = _StickyModel(conversation: canonical, state: ready);
    await _pump(tester, model);
    expect(find.byKey(const Key('chat-sticky-banner')), findsOneWidget);
    expect(find.text('周五交报告'), findsOneWidget);
    expect(find.textContaining('共 1 条'), findsOneWidget);
    await tester.tap(find.byKey(const Key('chat-sticky-banner')));
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsOneWidget);
    expect(find.text('便利贴 · 小鲸'), findsOneWidget);
  });

  testWidgets('banner count matches a full 100-row target board', (tester) async {
    final model = _StickyModel(conversation: canonical, state: ready);
    final gateway = _Gateway()
      ..boardOverride = StickyBoardSnapshot(
        items: [
          for (var i = 0; i < 100; i++)
            StickyNote.fromJson(
              _noteJson(id: 'sticky-$i', text: '第 $i 条'),
            ),
        ],
        boardRevision: 3,
      );
    final repository = OfflineStickyRepository(
      storage: _MemoryStore(),
      accountId: 'owner',
      aiAccountId: 'ai-1',
      api: () => gateway,
      isOnline: () => true,
    );
    final binding = StickyConversationBinding.fromModel(
      model,
      canonical.id,
      repository: repository,
    )!;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: StickyChatBanner(binding: binding)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('共 100 条'), findsOneWidget);
    expect(find.text('第 0 条'), findsOneWidget);
  });

  testWidgets('returning to chat reloads the banner on a new open revision', (
  tester,
) async {
    final model = _StickyModel(conversation: canonical, state: ready);
    final gateway = _Gateway();
    final repository = OfflineStickyRepository(
      storage: _MemoryStore(),
      accountId: 'owner',
      aiAccountId: 'ai-1',
      api: () => gateway,
      isOnline: () => true,
    );
    final binding = StickyConversationBinding.fromModel(
      model,
      canonical.id,
      repository: repository,
    )!;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StickyChatBanner(binding: binding, revision: 0),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('共 1 条'), findsOneWidget);

    gateway.boardOverride = StickyBoardSnapshot(
      items: [
        StickyNote.fromJson(_noteJson(id: 'sticky-1')),
        StickyNote.fromJson(_noteJson(id: 'sticky-2', text: '买牛奶')),
      ],
      boardRevision: 4,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StickyChatBanner(binding: binding, revision: 1),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('共 2 条'), findsOneWidget);
    // Banner shows the first note's text plus the count, not every row.
    expect(find.text('周五交报告'), findsOneWidget);
  });

  testWidgets('lock dismisses a target board opened from the chat banner', (
  tester,
) async {
    final model = _StickyModel(conversation: canonical, state: ready);
    final locked = ValueNotifier<bool>(false);
    final changes = ValueNotifier<int>(0);
    addTearDown(locked.dispose);
    addTearDown(changes.dispose);
    final gateway = _Gateway();
    final repository = OfflineStickyRepository(
      storage: _MemoryStore(),
      accountId: 'owner',
      aiAccountId: 'ai-1',
      api: () => gateway,
      isOnline: () => true,
    );
    final binding = StickyConversationBinding.fromModel(
      model,
      canonical.id,
      repository: repository,
      sessionContext: () => 1,
      sessionChanges: changes,
      active: () => !locked.value,
    )!;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatPane(model: model, stickyBinding: binding),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-sticky-banner')));
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsOneWidget);
    expect(find.byKey(const Key('sticky-counts')), findsOneWidget);

    locked.value = true;
    changes.value++;
    changes.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byKey(const Key('sticky-counts')), findsNothing);
    expect(find.textContaining('来源：本人与自有 AI 的私聊'), findsNothing);

    locked.value = false;
    changes.value++;
    changes.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byKey(const Key('sticky-counts')), findsNothing);
  });

  testWidgets('group chat never shows the owner-AI sticky banner', (
    tester,
  ) async {
    const group = ShellConversation(
      id: 'canonical-direct',
      title: '群聊',
      kind: 'group',
    );
    final model = _StickyModel(conversation: group, state: ready);
    final binding = _binding(model);
    await _pump(tester, model, binding: binding);
    expect(binding, isNull);
    expect(find.byKey(const Key('chat-sticky-banner')), findsNothing);
  });

  testWidgets('friend or other AI conversation never resolves a binding', (
    tester,
  ) async {
    const friend = ShellConversation(
      id: 'friend-direct',
      title: '好友',
      kind: 'direct',
    );
    final model = _StickyModel(
      conversation: friend,
      state: const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        enabled: true,
        conversationId: 'canonical-direct',
      ),
    );
    expect(_binding(model), isNull);
    await _pump(tester, model, binding: null);
    expect(find.byKey(const Key('chat-sticky-banner')), findsNothing);
  });

  testWidgets('no grant or no confirmed note hides the banner honestly', (
    tester,
  ) async {
    final noGrant = _StickyModel(
      conversation: canonical,
      state: const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        enabled: false,
        conversationId: 'canonical-direct',
      ),
    );
    expect(_binding(noGrant), isNull);
    await _pump(tester, noGrant, binding: null);
    expect(find.byKey(const Key('chat-sticky-banner')), findsNothing);

    final empty = _StickyModel(conversation: canonical, state: ready);
    await _pump(tester, empty, binding: _binding(empty, empty: true));
    expect(find.byKey(const Key('chat-sticky-banner')), findsNothing);
  });
}