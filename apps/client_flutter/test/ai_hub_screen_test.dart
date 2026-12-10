import 'package:client_flutter/app/android_private_ai_chat_port.dart';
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
  OwnAiChatEntry chatEntry = OwnAiChatEntry.unavailable;
  PrivateAiHostChatConfig hostConfig =
      const PrivateAiHostChatConfig.unavailable('宿主配置尚未读取。');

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

  @override
  Future<OwnAiChatEntry> checkOwnAiChatEntry(String aiAccountId) async =>
      chatEntry;

  @override
  Future<PrivateAiHostChatConfig> readOwnAiHostChatConfig(
    String aiAccountId,
  ) async => hostConfig;
}

Finder _key(String name) => find.byKey(Key(name));

Future<void> _pump(
  WidgetTester tester,
  _HubModel model, {
  double width = 390,
  double textScale = 1,
  Future<void> Function(BuildContext, String)? onOpenOwnAiChat,
  void Function(ShellOwnedAi)? onOpenLocalPrivateChat,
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
              onOpenOwnAiChat: onOpenOwnAiChat ?? (_, _) async {},
              onOpenLocalPrivateChat: onOpenLocalPrivateChat,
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

  testWidgets('host model is the default private chat, offline is explicit', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel()
      ..direct = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-a',
        revision: 3,
        enabled: true,
        conversationId: 'conversation-a',
      )
      ..hostConfig = const PrivateAiHostChatConfig(
        status: PrivateAiHostChatStatus.configured,
        providerName: '宿主供应商',
        model: 'host/chat-v1',
        baseUrl: 'https://model.example.test/v1',
        phoneEndpoint: 'https://model.example.test/v1/chat/completions',
      )
      ..chatEntry = OwnAiChatEntry.ready;
    final openedHost = <String>[];
    var openedLocal = 0;
    await _pump(
      tester,
      model,
      onOpenOwnAiChat: (_, id) async => openedHost.add(id),
      onOpenLocalPrivateChat: (_) => openedLocal++,
    );
    final host = _key('android-ai-open-chat-ai-a');
    await _to(tester, host);
    expect(find.text('使用宿主已配置模型'), findsOneWidget);
    expect(find.text('离线模式：本机直连（自备密钥）'), findsOneWidget);
    expect(_key('android-ai-open-local-chat-ai-a'), findsOneWidget);

    await tester.tap(host);
    await tester.pumpAndSettle();
    expect(openedHost, ['ai-a']);
    expect(openedLocal, 0);
    expect(find.text('当前为离线模式：本机直连'), findsNothing);
  });

  testWidgets('an offline host prompts before the local direct route', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel()..online = false;
    var openedLocal = 0;
    await _pump(tester, model, onOpenLocalPrivateChat: (_) => openedLocal++);
    final host = _key('android-ai-open-chat-ai-a');
    await _to(tester, host);
    await tester.tap(host);
    await tester.pumpAndSettle();

    expect(find.text('当前为离线模式：本机直连'), findsOneWidget);
    expect(find.textContaining('宿主未连接，无法打开宿主会话'), findsOneWidget);
    final local = _key('android-ai-open-offline-ai-a');
    expect(local, findsOneWidget);
    await tester.tap(local);
    await tester.pumpAndSettle();
    expect(openedLocal, 1);
  });

  testWidgets('an unconfigured host chat model explains and offers local', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel()
      ..direct = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-a',
        revision: 3,
        enabled: true,
        conversationId: 'conversation-a',
      )
      ..hostConfig = const PrivateAiHostChatConfig.notConfigured(
        '宿主尚未为该 AI 绑定聊天模型。',
      );
    var openedLocal = 0;
    await _pump(tester, model, onOpenLocalPrivateChat: (_) => openedLocal++);
    final host = _key('android-ai-open-chat-ai-a');
    await _to(tester, host);
    await tester.tap(host);
    await tester.pumpAndSettle();

    expect(find.text('当前为离线模式：本机直连'), findsOneWidget);
    expect(find.text('宿主尚未为该 AI 绑定聊天模型。'), findsOneWidget);
    await tester.tap(_key('android-ai-open-offline-ai-a'));
    await tester.pumpAndSettle();
    expect(openedLocal, 1);
  });

  testWidgets('the offline dialog offers 去配置宿主模型 without opening local', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final model = _HubModel()
      ..direct = const ShellOwnAiDirectState(
        phase: ShellOwnAiDirectPhase.ready,
        profileId: 'profile-a',
        revision: 3,
        enabled: true,
        conversationId: 'conversation-a',
      )
      ..hostConfig = const PrivateAiHostChatConfig.notConfigured(
        '宿主尚未为该 AI 绑定聊天模型。',
      );
    var openedLocal = 0;
    await _pump(tester, model, onOpenLocalPrivateChat: (_) => openedLocal++);
    final host = _key('android-ai-open-chat-ai-a');
    await _to(tester, host);
    await tester.tap(host);
    await tester.pumpAndSettle();

    expect(find.text('当前为离线模式：本机直连'), findsOneWidget);
    final action = _key('ai-hub-open-model-access');
    expect(action, findsOneWidget);
    expect(find.text('去配置宿主模型'), findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();

    // The dialog closes and the guarded route handles the session itself:
    // TestShellModel is not a ClientRuntime, so the honest SnackBar explains
    // the precondition instead of pushing a page or opening local chat.
    expect(find.text('当前为离线模式：本机直连'), findsNothing);
    expect(find.text('连接宿主并解锁后才能管理模型接入。'), findsOneWidget);
    expect(openedLocal, 0);
  });

  testWidgets('fits 375dp at 1.3x text without overflow', (tester) async {
    final model = _HubModel();
    await _pump(tester, model, width: 375, textScale: 1.3);
    await _to(tester, _key('android-ai-remove-ai-a'));
    expect(tester.takeException(), isNull);
  });
}
