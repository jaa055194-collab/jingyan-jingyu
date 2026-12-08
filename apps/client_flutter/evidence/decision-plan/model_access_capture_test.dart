import 'dart:io';
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeAccess implements ModelAccessPort {
  bool failProviders = false;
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
      displayName: '椴?A',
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
  loadAccountDefaults() async => defaults;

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

void main() {
  setUpAll(() async {
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    if (cjk.isNotEmpty) {
      final bytes = File(cjk).readAsBytesSync();
      await (FontLoader('Ahem')
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (icons.isNotEmpty) {
      final bytes = File(icons).readAsBytesSync();
      await (FontLoader('MaterialIcons')
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  testWidgets('capture full model access page', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final base = buildAppTheme(Brightness.light);
    final theme = base.copyWith(
      textTheme: base.textTheme.apply(fontFamily: 'Ahem'),
      primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Ahem'),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: RepaintBoundary(
          key: const Key('decision-model-access-capture'),
          child: ModelAccessScreen(api: _FakeAccess()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('decision-model-access-capture')),
      matchesGoldenFile('model-access-after-390x844-light.png'),
    );
  });
}
