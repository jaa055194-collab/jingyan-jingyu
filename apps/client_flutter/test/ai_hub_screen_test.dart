import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_hub/ai_hub_screen.dart';
import 'package:client_flutter/features/world/live2d_avatar_card.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _HubModel extends TestShellModel {
  _HubModel() {
    connectedAccountId = 'owner-a';
    online = true;
    queuedCount = 0;
    ownAiLoaded = true;
  }

  List<ShellOwnedAi> accounts = const [
    ShellOwnedAi(accountId: 'ai-a', displayName: '潮汐', disabled: false),
    ShellOwnedAi(accountId: 'ai-b', displayName: 'Jo', disabled: true),
  ];
  @override
  bool ownAiLoaded = true;
  int loads = 0;
  bool failLoad = false;
  final created = <String>[];
  final removed = <String>[];
  String? notice;
  bool savedCreateCloses = true;
  ShellOwnAiDirectState direct = const ShellOwnAiDirectState();
  int consents = 0;

  @override
  List<ShellOwnedAi> get ownAiAccounts => accounts;
  @override
  String? get ownAiNotice => notice;
  @override
  Object? get ownAiSessionContext => connectedAccountId;
  @override
  Object? get ownAiDirectContext =>
      authenticated && !locked ? (loadedEpoch ??= Object()) : null;
  Object? loadedEpoch;
  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      aiAccountId == 'ai-a' ? direct : const ShellOwnAiDirectState();

  @override
  Future<void> loadOwnAi() async {
    loads++;
    if (failLoad) {
      error = '我的AI列表读取失败，请重试刷新';
      notifyListeners();
      return;
    }
    error = null;
    ownAiLoaded = true;
    notifyListeners();
  }

  @override
  Future<void> createOwnAi(String displayName) async {
    created.add(displayName);
    accounts = [
      ...accounts,
      ShellOwnedAi(
        accountId: 'ai-created',
        displayName: displayName,
        disabled: false,
      ),
    ];
    if (savedCreateCloses) notice = 'AI账户已创建：ai-created；列表刷新失败，请刷新我的AI。';
    notifyListeners();
  }

  @override
  Future<void> removeOwnAi(String accountId) async {
    removed.add(accountId);
    accounts = [
      for (final ai in accounts)
        if (ai.accountId != accountId) ai,
    ];
    notifyListeners();
  }

  @override
  Future<void> loadOwnAiDirectConsent(String aiAccountId) async {
    consents++;
    notifyListeners();
  }
}

Finder _key(String name) => find.byKey(Key(name));

Future<void> _pump(
  WidgetTester tester,
  _HubModel model, {
  double width = 390,
  double textScale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(width, 844),
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (_, _) => AiHubScreen(
              model: model,
              onOpenOwnAiChat: (_, _) async {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _to(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    220,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows the honest unloaded, empty and loaded list states', (
    tester,
  ) async {
    final model = _HubModel()
      ..ownAiLoaded = false
      ..accounts = const [];
    await _pump(tester, model);
    expect(_key('ai-hub-unloaded'), findsOneWidget);
    expect(find.text('尚未读取 AI 列表'), findsOneWidget);
    expect(_key('android-ai-row-ai-a'), findsNothing);

    await tester.tap(_key('ai-hub-unloaded-refresh'));
    await tester.pumpAndSettle();
    expect(model.loads, 1);
    expect(_key('ai-hub-unloaded'), findsNothing);
    expect(_key('ai-hub-empty'), findsOneWidget);
    expect(find.text('你还没有 AI 账户'), findsOneWidget);

    model.accounts = const [
      ShellOwnedAi(accountId: 'ai-a', displayName: '潮汐', disabled: false),
    ];
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_key('ai-hub-empty'), findsNothing);
    expect(_key('android-ai-row-ai-a'), findsOneWidget);
    expect(find.text('潮汐'), findsOneWidget);
    expect(find.text('ai-a'), findsOneWidget);
  });

  testWidgets('a failed refresh stays on the page with retry and dismiss', (
    tester,
  ) async {
    final model = _HubModel()..failLoad = true;
    await _pump(tester, model);
    await tester.tap(_key('own-ai-refresh'));
    await tester.pumpAndSettle();
    final error = _key('ai-hub-error');
    expect(error, findsOneWidget);
    expect(find.text('没能刷新我的 AI'), findsOneWidget);
    expect(find.text('我的AI列表读取失败，请重试刷新'), findsOneWidget);

    await tester.tap(_key('ai-hub-retry'));
    await tester.pumpAndSettle();
    expect(model.loads, 2);
    expect(error, findsOneWidget);

    await tester.tap(_key('ai-hub-error-dismiss'));
    await tester.pumpAndSettle();
    expect(error, findsNothing);
    expect(model.error, isNull, reason: 'dismissing does not read again');
    await tester.tap(_key('own-ai-refresh'));
    await tester.pumpAndSettle();
    expect(model.loads, 3);
    expect(error, findsOneWidget);
  });

  testWidgets('offline explains what still works and disables host writes', (
    tester,
  ) async {
    final model = _HubModel()..online = false;
    await _pump(tester, model);
    expect(_key('ai-hub-offline'), findsOneWidget);
    expect(
      tester.widget<OutlinedButton>(_key('own-ai-refresh')).onPressed,
      isNull,
    );
    expect(
      tester.widget<FilledButton>(_key('own-ai-create')).onPressed,
      isNull,
    );
    final config = _key('android-ai-open-config-ai-a');
    await _to(tester, config);
    expect(tester.widget<ListTile>(config).enabled, isFalse);
    expect(find.text('需要连接宿主'), findsOneWidget);
    // The cached row stays visible.
    expect(_key('android-ai-row-ai-a'), findsOneWidget);
  });

  testWidgets('busy disables refresh and creation', (tester) async {
    final model = _HubModel()..busy = true;
    await _pump(tester, model);
    expect(
      tester.widget<OutlinedButton>(_key('own-ai-refresh')).onPressed,
      isNull,
    );
    expect(
      tester.widget<FilledButton>(_key('own-ai-create')).onPressed,
      isNull,
    );
  });

  testWidgets('create validates the name and closes after confirmation', (
    tester,
  ) async {
    final model = _HubModel()..accounts = const [];
    await _pump(tester, model);
    await tester.tap(_key('own-ai-create'));
    await tester.pumpAndSettle();
    await tester.tap(_key('own-ai-confirm'));
    await tester.pumpAndSettle();
    expect(model.created, isEmpty);
    expect(find.text('请输入1–100个字符'), findsOneWidget);
    await tester.enterText(_key('own-ai-name'), '新伙伴');
    await tester.tap(_key('own-ai-confirm'));
    await tester.pumpAndSettle();
    expect(model.created, ['新伙伴']);
    expect(_key('own-ai-name'), findsNothing);
    expect(find.textContaining('AI账户已创建'), findsOneWidget);
    expect(_key('android-ai-row-ai-created'), findsOneWidget);
  });

  testWidgets('removal explains retained history and needs confirmation', (
    tester,
  ) async {
    final model = _HubModel();
    await _pump(tester, model);
    final remove = _key('android-ai-remove-ai-a');
    await _to(tester, remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(find.textContaining('不会删除服务器上已有的聊天记录'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(model.removed, isEmpty);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(_key('android-ai-remove-confirm'));
    await tester.pumpAndSettle();
    expect(model.removed, ['ai-a']);
    expect(_key('android-ai-row-ai-a'), findsNothing);
  });

  testWidgets('a disabled AI explains itself and keeps no chat rows', (
    tester,
  ) async {
    final model = _HubModel();
    await _pump(tester, model);
    final disabled = _key('android-ai-row-ai-b');
    await _to(tester, disabled);
    expect(
      find.descendant(of: disabled, matching: find.text('已停用')),
      findsOneWidget,
    );
    expect(find.textContaining('重新启用后才能私聊'), findsOneWidget);
    expect(_key('android-ai-open-chat-ai-b'), findsNothing);
    expect(_key('android-ai-open-config-ai-b'), findsNothing);
    expect(_key('android-ai-remove-ai-b'), findsOneWidget);
  });

  testWidgets('a lock replaces the page and discards open confirmations', (
    tester,
  ) async {
    final model = _HubModel();
    await _pump(tester, model);
    final remove = _key('android-ai-remove-ai-a');
    await _to(tester, remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(_key('android-ai-remove-confirm'), findsOneWidget);

    model.locked = true;
    model.notifyListeners();
    model.locked = false;
    model.notifyListeners();
    await tester.pumpAndSettle();

    expect(_key('android-ai-remove-confirm'), findsNothing);
    expect(_key('ai-hub-session-lost'), findsOneWidget);
    expect(find.text('潮汐'), findsNothing);
    expect(model.removed, isEmpty);
  });

  testWidgets('private-chat authorization keeps its existing states', (
    tester,
  ) async {
    final model = _HubModel()
      ..direct = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-a',
        revision: 3,
        enabled: true,
        conversationId: 'conversation-a',
      );
    await _pump(tester, model);
    final refresh = _key('own-ai-direct-refresh-ai-a');
    await _to(tester, refresh);
    expect(find.text('私聊授权：已开启'), findsOneWidget);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(model.consents, 1);

    final toggle = _key('own-ai-direct-toggle-ai-a');
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('确认撤销私聊授权'), findsOneWidget);
    expect(find.textContaining('保留已有历史'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();

    model.direct = const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.uncertain,
    );
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.textContaining('结果未确认'), findsOneWidget);
    expect(toggle, findsNothing);
  });

  testWidgets('Windows shows an honest preview fallback and no Android route', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel();
    await _pump(tester, model);
    expect(_key('ai-hub-preview-unavailable'), findsOneWidget);
    expect(find.textContaining('形象预览在 Android 客户端可用'), findsOneWidget);
    expect(find.byType(Live2DAvatarCard), findsNothing);
    expect(_key('android-ai-open-chat-ai-a'), findsNothing);
    expect(_key('android-ai-open-config-ai-a'), findsOneWidget);
  });

  testWidgets('Android shows the real Live2D preview and private chat row', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel();
    await _pump(tester, model);
    for (var i = 0; i < 6; i++) {
      await tester.pump();
    }
    expect(_key('ai-hub-preview'), findsOneWidget);
    expect(find.byType(Live2DAvatarCard), findsOneWidget);
    final chat = _key('android-ai-open-chat-ai-a');
    await _to(tester, chat);
    expect(tester.widget<ListTile>(chat).onTap, isNotNull);
    expect(find.text('私聊我的 AI'), findsOneWidget);
  });

  testWidgets('fits 375dp at 1.3x text without overflow', (tester) async {
    final model = _HubModel();
    await _pump(tester, model, width: 375, textScale: 1.3);
    await _to(tester, _key('android-ai-remove-ai-a'));
    expect(tester.takeException(), isNull);
  });
}
