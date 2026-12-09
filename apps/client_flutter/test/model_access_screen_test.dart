import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeAccess implements ModelAccessPort {
  bool failProviders = false;
  bool failDefaults = false;
  final providers = <ModelProviderView>[
    ModelProviderView(
      id: 'provider-a',
      name: 'Provider A',
      baseUrl: 'https://provider.example/v1',
      keyMask: '****1234',
      enabled: true,
      capabilities: const {
        ModelCapability.chat,
        ModelCapability.chatFast,
        ModelCapability.imageGen,
        ModelCapability.vision,
        ModelCapability.tts,
        ModelCapability.asr,
        ModelCapability.embedding,
      },
      kind: ModelProviderKind.cloud,
    ),
    ModelProviderView(
      id: 'provider-b',
      name: 'Provider B',
      baseUrl: 'https://backup.example/v1',
      keyMask: '****5678',
      enabled: false,
      capabilities: const {ModelCapability.chat},
      kind: ModelProviderKind.cloud,
    ),
  ];
  final catalogs = <String, ProviderCatalog>{
    'provider-a': ProviderCatalog(
      models: const ['model-a', 'model-b'],
      features: const {'stream', 'vision'},
    ),
  };
  final defaults = <ModelCapability, AccountDefaultBinding>{
    ModelCapability.chat: const AccountDefaultBinding(
      capability: ModelCapability.chat,
      providerId: 'provider-a',
      model: 'default-model',
    ),
  };
  final profiles = const [
    AiProfileTarget(
      accountId: 'ai-a',
      displayName: '鲸 A',
      disabled: false,
      profileId: 'profile-a',
    ),
  ];
  final bindings = <String, Map<ModelCapability, AiModelBinding>>{
    'profile-a': {
      ModelCapability.chat: const AiModelBinding(
        profileId: 'profile-a',
        capability: ModelCapability.chat,
        providerId: 'provider-a',
        model: 'chat-model',
      ),
      ModelCapability.imageGen: const AiModelBinding(
        profileId: 'profile-a',
        capability: ModelCapability.imageGen,
        providerId: 'provider-a',
        model: 'image-model',
      ),
    },
  };
  final fallbacks = <String, List<ChatFallback>>{
    'profile-a': const [
      ChatFallback(
        position: 0,
        providerId: 'provider-b',
        model: 'fallback-model',
      ),
    ],
  };
  final saved = <String>[];

  @override
  Future<List<ModelProviderView>> loadProviders() async {
    if (failProviders) throw StateError('offline');
    return providers;
  }

  @override
  Future<ProviderCatalog> loadProviderCatalog(String providerId) async =>
      catalogs[providerId] ??
      ProviderCatalog(models: const [], features: const {});

  @override
  Future<Map<ModelCapability, AccountDefaultBinding>>
  loadAccountDefaults() async {
    if (failDefaults) {
      throw const HostRequestException(
        Failure(FailureCode.notFound, 'No account model defaults'),
      );
    }
    return defaults;
  }

  @override
  Future<List<AiProfileTarget>> loadAiProfiles() async => profiles;

  @override
  Future<Map<ModelCapability, AiModelBinding>> loadBindings(
    String profileId,
  ) async => bindings[profileId] ?? const {};

  @override
  Future<List<ChatFallback>> loadChatFallbacks(String profileId) async =>
      fallbacks[profileId] ?? const [];

  @override
  Future<ModelUsageOverview> loadUsage(String profileId) async =>
      ModelUsageOverview(
        usageStatus: ModelAccessReadStatus.loaded,
        budgetStatus: ModelAccessReadStatus.unconfigured,
        budgetDay: '2026-12-08',
        offsetMinutes: 480,
        recordedTokens: BigInt.from(15),
        byCapability: {ModelCapability.chat: BigInt.from(15)},
        byLayer: {BudgetLayer.b2DeepChat: BigInt.from(15)},
        unknownCapabilities: const {},
        dailyTokens: null,
        layerLimits: const {},
        capabilityLimits: const {},
      );

  @override
  Future<List<String>> discoverModels(String providerId) async {
    saved.add('test:$providerId');
    return const ['model-a', 'model-b'];
  }

  @override
  Future<AccountDefaultBinding> saveAccountDefault(
    ModelCapability capability, {
    required String providerId,
    required String model,
  }) async {
    saved.add('default:${capability.wire}:$providerId:$model');
    final value = AccountDefaultBinding(
      capability: capability,
      providerId: providerId,
      model: model,
    );
    defaults[capability] = value;
    return value;
  }

  @override
  Future<void> clearAccountDefault(ModelCapability capability) async {
    saved.add('clear-default:${capability.wire}');
    defaults.remove(capability);
  }

  @override
  Future<void> saveBinding(
    String profileId,
    ModelCapability capability, {
    required String providerId,
    required String model,
  }) async {
    saved.add('binding:$profileId:${capability.wire}:$providerId:$model');
    final map = bindings.putIfAbsent(profileId, () => {});
    map[capability] = AiModelBinding(
      profileId: profileId,
      capability: capability,
      providerId: providerId,
      model: model,
    );
  }

  @override
  Future<void> clearBinding(
    String profileId,
    ModelCapability capability,
  ) async {
    saved.add('clear-binding:$profileId:${capability.wire}');
    bindings[profileId]?.remove(capability);
  }

  @override
  Future<void> saveChatFallbacks(
    String profileId,
    List<ChatFallbackDraft> fallbacks,
  ) async {
    saved.add('fallbacks:$profileId:${fallbacks.length}');
    this.fallbacks[profileId] = [
      for (var i = 0; i < fallbacks.length; i++)
        ChatFallback(
          position: i,
          providerId: fallbacks[i].providerId,
          model: fallbacks[i].model,
        ),
    ];
  }

  @override
  Future<ProviderCatalog> saveProviderCatalog(
    String providerId, {
    required List<String> models,
    required Set<String> features,
  }) async {
    saved.add('catalog:$providerId:${models.length}');
    final value = ProviderCatalog(models: models, features: features);
    catalogs[providerId] = value;
    return value;
  }

  @override
  Future<ModelProviderView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<ModelCapability> capabilities,
    bool enabled = true,
  }) async {
    saved.add('create-provider:$name');
    final value = ModelProviderView(
      id: 'provider-new',
      name: name,
      baseUrl: baseUrl,
      keyMask: '****9999',
      enabled: enabled,
      capabilities: capabilities,
      kind: ModelProviderKind.cloud,
    );
    providers.add(value);
    return value;
  }

  @override
  Future<ModelProviderView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<ModelCapability>? capabilities,
    bool? enabled,
  }) async {
    saved.add('update-provider:$providerId');
    final index = providers.indexWhere((value) => value.id == providerId);
    final old = providers[index];
    final value = ModelProviderView(
      id: old.id,
      name: name ?? old.name,
      baseUrl: baseUrl ?? old.baseUrl,
      keyMask: old.keyMask,
      enabled: enabled ?? old.enabled,
      capabilities: capabilities ?? old.capabilities,
      kind: old.kind,
    );
    providers[index] = value;
    return value;
  }

  @override
  Future<void> deleteProvider(String providerId) async {
    saved.add('delete-provider:$providerId');
    providers.removeWhere((value) => value.id == providerId);
  }
}

Future<void> _pump(WidgetTester tester, _FakeAccess api) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: ModelAccessScreen(api: api),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'overview renders provider cards, masks keys and never fabricates provider usage',
    (tester) async {
      final api = _FakeAccess();
      await _pump(tester, api);

      expect(find.byKey(const Key('model-access-screen')), findsOneWidget);
      expect(find.byKey(const Key('provider-card-provider-a')), findsOneWidget);
      expect(find.text('Provider A'), findsOneWidget);
      expect(find.text('https://provider.example/v1'), findsOneWidget);
      expect(find.textContaining('****1234'), findsOneWidget);
      expect(find.textContaining('****5678'), findsOneWidget);
      expect(find.text('已停用'), findsWidgets);
      expect(find.textContaining('目录连接正常'), findsNothing);
      expect(find.textContaining('按 Provider 用量'), findsWidgets);
      expect(find.textContaining('审计'), findsWidgets);
      expect(find.textContaining('已记录 15 tokens'), findsOneWidget);
      expect(find.textContaining('预算未配置'), findsOneWidget);
      expect(find.textContaining('secret'), findsNothing);

      await _tapKey(tester, 'provider-test-provider-a');
      expect(find.textContaining('目录连接正常 · 2 个模型'), findsOneWidget);
      expect(api.saved, contains('test:provider-a'));
    },
  );

  testWidgets('wired capability tabs expose defaults and per-AI bindings', (
    tester,
  ) async {
    final api = _FakeAccess();
    await _pump(tester, api);
    for (final capability in ['vision', 'tts', 'asr', 'embedding']) {
      await _tapKey(tester, 'model-access-tab-$capability');
      expect(
        find.byKey(Key('account-default-row-$capability')),
        findsOneWidget,
        reason: capability,
      );
      expect(
        find.byKey(Key('binding-edit-profile-a-$capability')),
        findsOneWidget,
        reason: capability,
      );
      expect(find.textContaining('当前版本未接入'), findsNothing);

      await _tapKey(tester, 'binding-edit-profile-a-$capability');
      expect(find.byKey(const Key('binding-editor')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('binding-model')),
        'model-$capability',
      );
      await tester.tap(find.byKey(const Key('binding-save')));
      await tester.pumpAndSettle();
      expect(
        api.saved,
        contains('binding:profile-a:$capability:provider-a:model-$capability'),
        reason: capability,
      );
    }
  });

  testWidgets(
    'text tab edits account default and shows per-AI fallback chain',
    (tester) async {
      final api = _FakeAccess();
      await _pump(tester, api);
      await _tapKey(tester, 'model-access-tab-text');
      expect(find.byKey(const Key('account-default-row-chat')), findsOneWidget);
      expect(find.textContaining('default-model'), findsWidgets);
      expect(find.textContaining('fallback-model'), findsOneWidget);
      expect(find.textContaining('主模型不可用'), findsOneWidget);

      await _tapKey(tester, 'account-default-edit-chat');
      expect(find.byKey(const Key('default-editor')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('default-model')),
        'new-default',
      );
      await tester.tap(find.byKey(const Key('default-save')));
      await tester.pumpAndSettle();
      expect(api.saved, contains('default:chat:provider-a:new-default'));
      expect(find.textContaining('new-default'), findsWidgets);
    },
  );

  testWidgets(
    'image binding and matrix only edit capabilities with consumers',
    (tester) async {
      final api = _FakeAccess();
      await _pump(tester, api);
      await _tapKey(tester, 'model-access-tab-image');
      expect(find.byKey(const Key('image-binding-profile-a')), findsOneWidget);
      expect(find.textContaining('image-model'), findsWidgets);
      await _tapKey(tester, 'image-binding-edit-profile-a');
      await tester.enterText(
        find.byKey(const Key('binding-model')),
        'image-v2',
      );
      await tester.tap(find.byKey(const Key('binding-save')));
      await tester.pumpAndSettle();
      expect(
        api.saved,
        contains('binding:profile-a:imageGen:provider-a:image-v2'),
      );

      await _tapKey(tester, 'model-access-tab-matrix');
      expect(find.byKey(const Key('matrix-row-profile-a')), findsOneWidget);
      expect(find.text('未配置'), findsWidgets);
      await _tapKey(tester, 'matrix-cell-profile-a-chat');
      expect(find.byKey(const Key('binding-editor')), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('binding-model')))
            .controller!
            .text,
        'chat-model',
      );
    },
  );

  testWidgets('load failure is honest and retry rereads the host', (
    tester,
  ) async {
    final api = _FakeAccess()..failProviders = true;
    await _pump(tester, api);
    expect(find.byKey(const Key('model-access-error')), findsOneWidget);
    expect(find.textContaining('无法读取模型接入'), findsWidgets);
    api.failProviders = false;
    await _tapKey(tester, 'model-access-retry');
    expect(find.byKey(const Key('provider-card-provider-a')), findsOneWidget);
  });

  testWidgets('unreadable account defaults never blank the page', (
    tester,
  ) async {
    final api = _FakeAccess()..failDefaults = true;
    await _pump(tester, api);
    expect(find.byKey(const Key('model-access-error')), findsNothing);
    expect(find.byKey(const Key('provider-card-provider-a')), findsOneWidget);

    await _tapKey(tester, 'model-access-tab-text');
    expect(find.textContaining('账号默认模型暂不可读'), findsOneWidget);
    expect(find.byKey(const Key('account-default-row-chat')), findsOneWidget);
    expect(find.textContaining('未配置账号默认'), findsWidgets);
    // Per-AI explicit bindings stay configurable without account defaults.
    expect(
      find.byKey(const Key('binding-edit-profile-a-chat')),
      findsOneWidget,
    );

    await _tapKey(tester, 'model-access-tab-matrix');
    expect(find.textContaining('账号默认模型暂不可读'), findsOneWidget);
    expect(find.byKey(const Key('matrix-row-profile-a')), findsOneWidget);
  });
}
