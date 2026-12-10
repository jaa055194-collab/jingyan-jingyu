import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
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
  Future<ModelUsageOverview> loadUsage(String profileId) async {
    usageLoads++;
    return usage ??= ModelUsageOverview(
      usageStatus: ModelAccessReadStatus.loaded,
      budgetStatus: ModelAccessReadStatus.unconfigured,
      budgetDay: '2026-12-08',
      // 未配置预算时宿主没有已保存的时区偏移（readTodayUsage 无值），
      // 编辑器据此回退到本机偏移；fixture 与真实 loadUsage 口径一致。
      offsetMinutes: null,
      recordedTokens: BigInt.from(15),
      byCapability: {ModelCapability.chat: BigInt.from(15)},
      byLayer: {BudgetLayer.b2DeepChat: BigInt.from(15)},
      unknownCapabilities: const {},
      dailyTokens: null,
      layerLimits: const {},
      capabilityLimits: const {},
    );
  }

  /// Settable budget fixture; defaults to an unconfigured budget.
  ModelUsageOverview? usage;

  /// Number of loadUsage calls; pins the post-save forced refresh.
  int usageLoads = 0;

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

class _FakeBudgetWriter implements AiConfigWriter {
  final saved = <Map<String, Object?>>[];
  String? lastProfileId;
  Object? failWith;

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) async {
    final failure = failWith;
    if (failure != null) throw failure;
    lastProfileId = aiProfileId;
    saved.add({
      'dailyTokens': dailyTokens,
      'layerLimits': Map<String, int>.from(layerLimits),
      'capabilityLimits': Map<String, int>.from(capabilityLimits),
      'offsetMinutes': offsetMinutes,
    });
  }

  @override
  Never noSuchMethod(Invocation invocation) => throw UnimplementedError(
    'Fake budget writer only implements configureBudget: $invocation',
  );
}

Future<void> _pump(WidgetTester tester, _FakeAccess api, {AiConfigWriter? budgetWriter}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: ModelAccessScreen(api: api, budgetWriter: budgetWriter),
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

  testWidgets('no injected budget writer keeps the usage card read-only', (
    tester,
  ) async {
    final api = _FakeAccess();
    await _pump(tester, api);
    expect(find.textContaining('预算未配置'), findsOneWidget);
    expect(find.byKey(const Key('budget-edit-profile-a')), findsNothing);
    expect(find.text('配置预算'), findsNothing);
  });

  testWidgets('budget editor suggests layer/cap splits and saves a complete '
      '5+7 budget through the injected writer', (tester) async {
    final api = _FakeAccess();
    final writer = _FakeBudgetWriter();
    await _pump(tester, api, budgetWriter: writer);
    expect(find.byKey(const Key('budget-edit-profile-a')), findsOneWidget);

    await _tapKey(tester, 'budget-edit-profile-a');
    expect(find.byKey(const Key('budget-editor')), findsOneWidget);
    // Unconfigured budget: the timezone offset defaults to this device's
    // offset, numbers start blank.
    final offsetText = tester
        .widget<TextField>(find.byKey(const Key('budget-editor-offset')))
        .controller!
        .text;
    expect(int.parse(offsetText), DateTime.now().timeZoneOffset.inMinutes);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('budget-editor-daily')))
          .controller!
          .text,
      isEmpty,
    );

    await tester.enterText(
      find.byKey(const Key('budget-editor-daily')),
      '20000',
    );
    await tester.pumpAndSettle();
    // Layer suggestions follow FR-48 default shares (10/15/60/10/5%).
    int layer(String name) => int.parse(
      tester
          .widget<TextField>(find.byKey(Key('budget-editor-layer-$name')))
          .controller!
          .text,
    );
    expect(layer('b0Life'), 2000);
    expect(layer('b1FastBrain'), 3000);
    expect(layer('b2DeepChat'), 12000);
    expect(layer('b3Proactive'), 2000);
    expect(layer('b4Maintenance'), 1000);
    // Capability suggestions: chat gets the daily total, the rest 0.
    int cap(String wire) => int.parse(
      tester
          .widget<TextField>(find.byKey(Key('budget-editor-cap-$wire')))
          .controller!
          .text,
    );
    expect(cap('chat'), 20000);
    for (final wire in [
      'chatFast',
      'vision',
      'imageGen',
      'tts',
      'asr',
      'embedding',
    ]) {
      expect(cap(wire), 0, reason: wire);
    }

    await _tapKey(tester, 'budget-editor-save');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('budget-editor')), findsNothing);
    expect(find.textContaining('预算已保存'), findsOneWidget);
    expect(writer.lastProfileId, 'profile-a');
    expect(writer.saved, hasLength(1));
    final write = writer.saved.single;
    expect(write['dailyTokens'], 20000);
    expect(write['offsetMinutes'], DateTime.now().timeZoneOffset.inMinutes);
    expect(write['layerLimits'], {
      'b0Life': 2000,
      'b1FastBrain': 3000,
      'b2DeepChat': 12000,
      'b3Proactive': 2000,
      'b4Maintenance': 1000,
    });
    expect(write['capabilityLimits'], {
      'chat': 20000,
      'chatFast': 0,
      'vision': 0,
      'imageGen': 0,
      'tts': 0,
      'asr': 0,
      'embedding': 0,
    });
    // The card refreshes through _load(force:true) after the write: the
    // overview was read once at mount and once again after the save.
    expect(api.usageLoads, greaterThanOrEqualTo(2));
  });

  testWidgets('invalid budget input shows an inline error and never writes', (
    tester,
  ) async {
    final api = _FakeAccess();
    final writer = _FakeBudgetWriter();
    await _pump(tester, api, budgetWriter: writer);
    await _tapKey(tester, 'budget-edit-profile-a');
    expect(find.byKey(const Key('budget-editor')), findsOneWidget);

    // Missing daily tokens.
    await _tapKey(tester, 'budget-editor-save');
    expect(find.byKey(const Key('budget-editor-error')), findsOneWidget);
    expect(find.text('每日 token 上限需为不小于 0 的整数。'), findsOneWidget);

    // Out-of-range offset.
    await tester.enterText(
      find.byKey(const Key('budget-editor-daily')),
      '100',
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('budget-editor-offset')),
      '1000',
    );
    await tester.pumpAndSettle();
    await _tapKey(tester, 'budget-editor-save');
    expect(find.byKey(const Key('budget-editor-error')), findsOneWidget);
    expect(find.text('时区偏移需为 -840 到 840 之间的整数分钟。'), findsOneWidget);

    // A negative layer limit also blocks the write.
    await tester.enterText(
      find.byKey(const Key('budget-editor-offset')),
      '480',
    );
    await tester.enterText(
      find.byKey(const Key('budget-editor-layer-b0Life')),
      '-1',
    );
    await tester.pumpAndSettle();
    await _tapKey(tester, 'budget-editor-save');
    expect(find.byKey(const Key('budget-editor-error')), findsOneWidget);
    expect(find.text('五个预算层（B0–B4）都要填不小于 0 的整数。'), findsOneWidget);

    expect(writer.saved, isEmpty);
    expect(writer.lastProfileId, isNull);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('budget-editor')), findsNothing);
    expect(find.textContaining('预算已保存'), findsNothing);
  });

  testWidgets('a loaded budget prefills every field and saves unchanged', (
    tester,
  ) async {
    final api = _FakeAccess();
    api.usage = ModelUsageOverview(
      usageStatus: ModelAccessReadStatus.loaded,
      budgetStatus: ModelAccessReadStatus.loaded,
      budgetDay: '2026-12-08',
      offsetMinutes: -300,
      recordedTokens: BigInt.from(120),
      byCapability: {ModelCapability.chat: BigInt.from(120)},
      byLayer: {BudgetLayer.b2DeepChat: BigInt.from(120)},
      unknownCapabilities: const {},
      dailyTokens: 5000,
      layerLimits: const {
        BudgetLayer.b0Life: 500,
        BudgetLayer.b1FastBrain: 750,
        BudgetLayer.b2DeepChat: 3000,
        BudgetLayer.b3Proactive: 500,
        BudgetLayer.b4Maintenance: 250,
      },
      capabilityLimits: const {
        ModelCapability.chat: 4000,
        ModelCapability.chatFast: 500,
        ModelCapability.vision: 100,
        ModelCapability.imageGen: 0,
        ModelCapability.tts: 200,
        ModelCapability.asr: 150,
        ModelCapability.embedding: 0,
      },
    );
    final writer = _FakeBudgetWriter();
    await _pump(tester, api, budgetWriter: writer);
    await _tapKey(tester, 'budget-edit-profile-a');
    expect(find.byKey(const Key('budget-editor')), findsOneWidget);

    String text(String key) => tester
        .widget<TextField>(find.byKey(Key(key)))
        .controller!
        .text;
    expect(text('budget-editor-daily'), '5000');
    expect(text('budget-editor-offset'), '-300');
    // Host values are never overwritten by suggestions.
    await tester.enterText(
      find.byKey(const Key('budget-editor-daily')),
      '5000',
    );
    await tester.pumpAndSettle();
    expect(text('budget-editor-layer-b2DeepChat'), '3000');
    expect(text('budget-editor-cap-chat'), '4000');

    await _tapKey(tester, 'budget-editor-save');
    await tester.pumpAndSettle();
    expect(writer.saved, hasLength(1));
    expect(writer.saved.single, {
      'dailyTokens': 5000,
      'layerLimits': const {
        'b0Life': 500,
        'b1FastBrain': 750,
        'b2DeepChat': 3000,
        'b3Proactive': 500,
        'b4Maintenance': 250,
      },
      'capabilityLimits': const {
        'chat': 4000,
        'chatFast': 500,
        'vision': 100,
        'imageGen': 0,
        'tts': 200,
        'asr': 150,
        'embedding': 0,
      },
      'offsetMinutes': -300,
    });
    expect(find.textContaining('预算已保存'), findsOneWidget);
  });
}
