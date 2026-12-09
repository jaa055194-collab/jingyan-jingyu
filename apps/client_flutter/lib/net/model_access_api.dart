import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'model_diagnostics_api.dart';
import 'own_ai_api.dart';
import 'wire_shape.dart';

/// Capabilities the host understands. All seven have real host consumers in
/// this build: chat/chatFast/imageGen as before; vision feeds the call visual
/// path, tts/asr feed the voice gateway (calls, read-aloud, voice rooms), and
/// embedding feeds owner semantic-memory ranking. Bindings are therefore
/// editable; unconfigured/disabled states are rendered honestly, never faked.
enum ModelCapability {
  chat,
  chatFast,
  vision,
  imageGen,
  tts,
  asr,
  embedding;

  String get wire => name;

  String get label => switch (this) {
    chat => '文本对话',
    chatFast => '快速分类',
    vision => '视觉理解',
    imageGen => '生图',
    tts => '语音合成',
    asr => '语音识别',
    embedding => '嵌入',
  };

  bool get connectedHere => true;

  static ModelCapability? tryParse(Object? value) {
    if (value is! String) return null;
    for (final capability in values) {
      if (capability.wire == value) return capability;
    }
    return null;
  }
}

enum ModelProviderKind { cloud, local }

/// Safe provider view. It has no raw key field by construction.
final class ModelProviderView {
  ModelProviderView({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.keyMask,
    required this.enabled,
    required Set<ModelCapability> capabilities,
    required this.kind,
  }) : capabilities = Set.unmodifiable(capabilities);

  static const _requiredFields = {
    'id',
    'name',
    'base_url',
    'key_mask',
    'enabled',
    'capabilities',
  };

  final String id;
  final String name;
  final String baseUrl;
  final String keyMask;
  final bool enabled;
  final Set<ModelCapability> capabilities;
  final ModelProviderKind kind;

  factory ModelProviderView.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Provider 响应无效');
    WireShape.requireFields(value, _requiredFields, optional: const {'kind'});
    final id = value['id'];
    final name = value['name'];
    final baseUrl = value['base_url'];
    final keyMask = value['key_mask'];
    final enabled = value['enabled'];
    final rawCapabilities = value['capabilities'];
    final rawKind = value.containsKey('kind') ? value['kind'] : 'cloud';
    final uri = baseUrl is String ? Uri.tryParse(baseUrl) : null;
    if (id is! String ||
        name is! String ||
        baseUrl is! String ||
        keyMask is! String ||
        enabled is! bool ||
        rawCapabilities is! List ||
        uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const FormatException('Provider 响应无效');
    }
    try {
      validateId(id, kind: 'provider');
    } on FormatException {
      throw const FormatException('Provider 响应无效');
    }
    final capabilities = <ModelCapability>{};
    for (final raw in rawCapabilities) {
      final capability = ModelCapability.tryParse(raw);
      if (capability == null) throw const FormatException('Provider 响应无效');
      capabilities.add(capability);
    }
    final kind = switch (rawKind) {
      'cloud' => ModelProviderKind.cloud,
      'local' => ModelProviderKind.local,
      _ => null,
    };
    if (kind == null) throw const FormatException('Provider 响应无效');
    return ModelProviderView(
      id: id,
      name: name,
      baseUrl: baseUrl,
      keyMask: keyMask,
      enabled: enabled,
      capabilities: capabilities,
      kind: kind,
    );
  }
}

final class ProviderCatalog {
  ProviderCatalog({required List<String> models, required Set<String> features})
    : models = List.unmodifiable(models),
      features = Set.unmodifiable(features);

  static const knownFeatures = {
    'stream',
    'tool_calls',
    'vision',
    'image_size',
    'emotion',
  };

  final List<String> models;
  final Set<String> features;

  factory ProviderCatalog.fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Provider 目录响应无效');
    }
    WireShape.requireFields(value, const {'models', 'features'});
    if (value['models'] is! List || value['features'] is! List) {
      throw const FormatException('Provider 目录响应无效');
    }
    final models = <String>[];
    for (final model in value['models'] as List) {
      if (model is! String ||
          model.isEmpty ||
          model.trim() != model ||
          models.contains(model)) {
        throw const FormatException('Provider 目录响应无效');
      }
      models.add(model);
    }
    final features = <String>{};
    for (final feature in value['features'] as List) {
      if (feature is! String ||
          !knownFeatures.contains(feature) ||
          !features.add(feature)) {
        throw const FormatException('Provider 目录响应无效');
      }
    }
    return ProviderCatalog(models: models, features: features);
  }
}

final class AccountDefaultBinding {
  const AccountDefaultBinding({
    required this.capability,
    required this.providerId,
    required this.model,
  });
  final ModelCapability capability;
  final String providerId;
  final String model;
}

final class ChatFallback {
  const ChatFallback({
    required this.position,
    required this.providerId,
    required this.model,
  });
  final int position;
  final String providerId;
  final String model;
}

final class ChatFallbackDraft {
  const ChatFallbackDraft({required this.providerId, required this.model});
  final String providerId;
  final String model;
}

final class AiModelBinding {
  const AiModelBinding({
    required this.profileId,
    required this.capability,
    required this.providerId,
    required this.model,
  });
  final String profileId;
  final ModelCapability capability;
  final String providerId;
  final String model;
}

final class AiProfileTarget {
  const AiProfileTarget({
    required this.accountId,
    required this.displayName,
    required this.disabled,
    required this.profileId,
  });
  final String accountId;
  final String displayName;
  final bool disabled;
  final String profileId;
}

enum ModelAccessReadStatus { loaded, unconfigured, unavailable }

/// Honest read state for budget/usage. Each half is independent: configured
/// usage can be known while the daily budget is still unconfigured, and vice
/// versa. Unknown provider usage is never presented as zero.
final class ModelUsageOverview {
  ModelUsageOverview({
    required this.usageStatus,
    required this.budgetStatus,
    required this.budgetDay,
    required this.offsetMinutes,
    required this.recordedTokens,
    required Map<ModelCapability, BigInt> byCapability,
    required Map<BudgetLayer, BigInt> byLayer,
    required Set<ModelCapability> unknownCapabilities,
    required this.dailyTokens,
    required Map<BudgetLayer, int> layerLimits,
    required Map<ModelCapability, int> capabilityLimits,
  }) : byCapability = Map.unmodifiable(byCapability),
       byLayer = Map.unmodifiable(byLayer),
       unknownCapabilities = Set.unmodifiable(unknownCapabilities),
       layerLimits = Map.unmodifiable(layerLimits),
       capabilityLimits = Map.unmodifiable(capabilityLimits);

  final ModelAccessReadStatus usageStatus;
  final ModelAccessReadStatus budgetStatus;
  final String? budgetDay;
  final int? offsetMinutes;
  final BigInt? recordedTokens;
  final Map<ModelCapability, BigInt> byCapability;
  final Map<BudgetLayer, BigInt> byLayer;
  final Set<ModelCapability> unknownCapabilities;
  final int? dailyTokens;
  final Map<BudgetLayer, int> layerLimits;
  final Map<ModelCapability, int> capabilityLimits;

  bool get hasUnknownUsage => unknownCapabilities.isNotEmpty;
  bool get unconfiguredBudget =>
      budgetStatus == ModelAccessReadStatus.unconfigured;

  BigInt? usageOf(ModelCapability capability) =>
      usageStatus == ModelAccessReadStatus.loaded
      ? byCapability[capability] ?? BigInt.zero
      : null;
}

/// Read/write contract used by the FR-57 page. A null [HostConnection] is not
/// accepted; the page receives an honest unavailable port instead.
abstract interface class ModelAccessPort {
  Future<List<ModelProviderView>> loadProviders();
  Future<ModelProviderView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<ModelCapability> capabilities,
    bool enabled = true,
  });
  Future<ModelProviderView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<ModelCapability>? capabilities,
    bool? enabled,
  });
  Future<void> deleteProvider(String providerId);
  Future<List<String>> discoverModels(String providerId);
  Future<ProviderCatalog> loadProviderCatalog(String providerId);
  Future<ProviderCatalog> saveProviderCatalog(
    String providerId, {
    required List<String> models,
    required Set<String> features,
  });
  Future<Map<ModelCapability, AccountDefaultBinding>> loadAccountDefaults();
  Future<AccountDefaultBinding> saveAccountDefault(
    ModelCapability capability, {
    required String providerId,
    required String model,
  });
  Future<void> clearAccountDefault(ModelCapability capability);
  Future<List<AiProfileTarget>> loadAiProfiles();
  Future<Map<ModelCapability, AiModelBinding>> loadBindings(String profileId);
  Future<void> saveBinding(
    String profileId,
    ModelCapability capability, {
    required String providerId,
    required String model,
  });
  Future<void> clearBinding(String profileId, ModelCapability capability);
  Future<List<ChatFallback>> loadChatFallbacks(String profileId);
  Future<void> saveChatFallbacks(
    String profileId,
    List<ChatFallbackDraft> fallbacks,
  );
  Future<ModelUsageOverview> loadUsage(String profileId);
}

/// Authenticated client for the FR-57 model-access surface. Provider keys are
/// write-only: responses are parsed strictly and no key is retained or exposed.
final class ModelAccessApi implements ModelAccessPort {
  ModelAccessApi(this.connection);

  final HostConnection connection;
  static final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');

  static Never _bad() => throw const FormatException('模型接入响应无效');

  static String _id(String value, String kind) {
    try {
      validateId(value, kind: kind);
    } on FormatException {
      _bad();
    }
    return value;
  }

  static String _text(String value, {int max = 512}) {
    if (value.isEmpty || value.trim() != value || value.length > max) {
      _bad();
    }
    return value;
  }

  static String _model(String value) {
    if (value.isEmpty ||
        value.trim() != value ||
        value.length > 256 ||
        _control.hasMatch(value)) {
      _bad();
    }
    return value;
  }

  static String _baseUrl(String value) {
    final uri = Uri.tryParse(value);
    if (value.trim() != value ||
        _control.hasMatch(value) ||
        uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      _bad();
    }
    return value;
  }

  static Map<String, Object?> _object(Object? value) {
    if (value is Map<String, Object?>) return value;
    if (value is Map) return value.cast<String, Object?>();
    _bad();
  }

  static ModelCapability _capability(Object? value) =>
      ModelCapability.tryParse(value) ?? _bad();

  static String _providerPath(String providerId, String template) =>
      template.replaceFirst('{providerId}', Uri.encodeComponent(providerId));

  static String _profilePath(String profileId, String template) =>
      template.replaceFirst('{aiId}', Uri.encodeComponent(profileId));

  @override
  Future<List<ModelProviderView>> loadProviders() async {
    final rows = await connection.requestList('GET', Routes.modelProviders);
    return List.unmodifiable(rows.map(ModelProviderView.fromJson));
  }

  @override
  Future<ModelProviderView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<ModelCapability> capabilities,
    bool enabled = true,
  }) async {
    final safeName = _text(name.trim(), max: 128);
    final safeUrl = _baseUrl(baseUrl);
    if (apiKey.isEmpty) _bad();
    final result = await connection.request(
      'POST',
      Routes.modelProviders,
      body: {
        'name': safeName,
        'base_url': safeUrl,
        'api_key': apiKey,
        'capabilities': capabilities.map((value) => value.wire).toList(),
        'enabled': enabled,
      },
    );
    return ModelProviderView.fromJson(result);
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
    final id = _id(providerId, 'provider');
    final body = <String, Object?>{};
    if (name != null) body['name'] = _text(name.trim(), max: 128);
    if (baseUrl != null) body['base_url'] = _baseUrl(baseUrl);
    if (apiKey != null) {
      if (apiKey.isEmpty) _bad();
      body['api_key'] = apiKey;
    }
    if (capabilities != null) {
      body['capabilities'] = capabilities.map((value) => value.wire).toList();
    }
    if (enabled != null) body['enabled'] = enabled;
    if (body.isEmpty) _bad();
    final result = await connection.request(
      'PUT',
      _providerPath(id, Routes.modelProvider),
      body: body,
    );
    return ModelProviderView.fromJson(result);
  }

  @override
  Future<void> deleteProvider(String providerId) async {
    final id = _id(providerId, 'provider');
    await connection.request(
      'DELETE',
      _providerPath(id, Routes.modelProvider),
      allowEmptySuccess: true,
    );
  }

  @override
  Future<List<String>> discoverModels(String providerId) async {
    final id = _id(providerId, 'provider');
    final result = await connection.request(
      'GET',
      _providerPath(id, Routes.modelProviderModels),
    );
    WireShape.requireFields(result, const {'models'});
    if (result['models'] is! List) {
      _bad();
    }
    final ids = <String>[];
    for (final entry in result['models'] as List) {
      if (entry is! Map) _bad();
      WireShape.requireFields(entry, const {'id'});
      final id = entry['id'];
      if (id is! String) _bad();
      ids.add(_model(id));
    }
    return List.unmodifiable(ids);
  }

  @override
  Future<ProviderCatalog> loadProviderCatalog(String providerId) async {
    final id = _id(providerId, 'provider');
    return ProviderCatalog.fromJson(
      await connection.request(
        'GET',
        _providerPath(id, Routes.modelProviderCatalog),
      ),
    );
  }

  @override
  Future<ProviderCatalog> saveProviderCatalog(
    String providerId, {
    required List<String> models,
    required Set<String> features,
  }) async {
    final id = _id(providerId, 'provider');
    final safeModels = <String>[];
    for (final model in models) {
      final safe = _model(model);
      if (safeModels.contains(safe)) _bad();
      safeModels.add(safe);
    }
    if (features.any(
      (feature) => !ProviderCatalog.knownFeatures.contains(feature),
    )) {
      _bad();
    }
    final canonical = [
      for (final feature in ProviderCatalog.knownFeatures)
        if (features.contains(feature)) feature,
    ];
    return ProviderCatalog.fromJson(
      await connection.request(
        'PUT',
        _providerPath(id, Routes.modelProviderCatalog),
        body: {'models': safeModels, 'features': canonical},
      ),
    );
  }

  @override
  Future<Map<ModelCapability, AccountDefaultBinding>>
  loadAccountDefaults() async {
    final json = await connection.request('GET', Routes.accountModelDefaults);
    WireShape.requireFields(json, const {'defaults'});
    if (json['defaults'] is! List) {
      _bad();
    }
    final defaults = <ModelCapability, AccountDefaultBinding>{};
    for (final entry in json['defaults'] as List) {
      final object = _object(entry);
      WireShape.requireFields(object, const {
        'capability',
        'provider_id',
        'model',
      });
      final capability = _capability(object['capability']);
      if (defaults.containsKey(capability)) _bad();
      defaults[capability] = AccountDefaultBinding(
        capability: capability,
        providerId: _id(
          object['provider_id'] is String
              ? object['provider_id'] as String
              : '',
          'provider',
        ),
        model: _model(
          object['model'] is String ? object['model'] as String : '',
        ),
      );
    }
    return Map.unmodifiable(defaults);
  }

  AccountDefaultBinding _defaultFromJson(Object? value) {
    final object = _object(value);
    WireShape.requireFields(object, const {
      'capability',
      'provider_id',
      'model',
    });
    return AccountDefaultBinding(
      capability: _capability(object['capability']),
      providerId: _id(
        object['provider_id'] is String ? object['provider_id'] as String : '',
        'provider',
      ),
      model: _model(object['model'] is String ? object['model'] as String : ''),
    );
  }

  @override
  Future<AccountDefaultBinding> saveAccountDefault(
    ModelCapability capability, {
    required String providerId,
    required String model,
  }) async {
    final id = _id(providerId, 'provider');
    final safeModel = _model(model);
    final result = await connection.request(
      'PUT',
      Routes.accountModelDefault.replaceFirst('{capability}', capability.wire),
      body: {'providerId': id, 'model': safeModel},
    );
    final saved = _defaultFromJson(result);
    if (saved.capability != capability ||
        saved.providerId != id ||
        saved.model != safeModel) {
      _bad();
    }
    return saved;
  }

  @override
  Future<void> clearAccountDefault(ModelCapability capability) async {
    await connection.request(
      'DELETE',
      Routes.accountModelDefault.replaceFirst('{capability}', capability.wire),
      allowEmptySuccess: true,
    );
  }

  @override
  Future<List<AiProfileTarget>> loadAiProfiles() async {
    final accounts = await OwnAiApi(connection).list();
    final targets = <AiProfileTarget>[];
    for (final account in accounts) {
      // The owner's AI list also carries disabled (removed/disabled) accounts
      // for management. The host refuses to register those (404), so asking
      // for them would blank the whole page. They have no operable profile and
      // no model bindings to configure here; skip them instead of failing.
      if (account.disabled) continue;
      final json = await connection.request(
        'POST',
        Routes.aiProfileRegister,
        body: {'accountId': account.accountId},
      );
      WireShape.requireFields(json, const {
        'profileId',
        'accountId',
        'ownerAccountId',
      });
      if (json['profileId'] is! String ||
          json['accountId'] != account.accountId ||
          json['ownerAccountId'] is! String) {
        _bad();
      }
      final profileId = _id(json['profileId'] as String, 'profile');
      _id(json['ownerAccountId'] as String, 'owner');
      targets.add(
        AiProfileTarget(
          accountId: account.accountId,
          displayName: account.displayName,
          disabled: account.disabled,
          profileId: profileId,
        ),
      );
    }
    return List.unmodifiable(targets);
  }

  AiModelBinding _bindingFromJson(Object? value, {String? expectedProfile}) {
    final object = _object(value);
    const fields = {
      'owner_id',
      'ai_profile_id',
      'capability',
      'provider_id',
      'model',
    };
    WireShape.requireFields(object, fields);
    final profile = _id(
      object['ai_profile_id'] is String
          ? object['ai_profile_id'] as String
          : '',
      'profile',
    );
    if (expectedProfile != null && profile != expectedProfile) _bad();
    return AiModelBinding(
      profileId: profile,
      capability: _capability(object['capability']),
      providerId: _id(
        object['provider_id'] is String ? object['provider_id'] as String : '',
        'provider',
      ),
      model: _model(object['model'] is String ? object['model'] as String : ''),
    );
  }

  @override
  Future<Map<ModelCapability, AiModelBinding>> loadBindings(
    String profileId,
  ) async {
    final profile = _id(profileId, 'profile');
    final rows = await connection.requestList(
      'GET',
      _profilePath(profile, Routes.aiBindings),
    );
    final bindings = <ModelCapability, AiModelBinding>{};
    for (final row in rows) {
      final binding = _bindingFromJson(row, expectedProfile: profile);
      if (bindings.containsKey(binding.capability)) _bad();
      bindings[binding.capability] = binding;
    }
    return Map.unmodifiable(bindings);
  }

  @override
  Future<void> saveBinding(
    String profileId,
    ModelCapability capability, {
    required String providerId,
    required String model,
  }) async {
    final profile = _id(profileId, 'profile');
    final provider = _id(providerId, 'provider');
    final safeModel = _model(model);
    final result = await connection.request(
      'PUT',
      _profilePath(
        profile,
        Routes.aiBinding,
      ).replaceFirst('{capability}', capability.wire),
      body: {'providerId': provider, 'model': safeModel},
    );
    final saved = _bindingFromJson(result, expectedProfile: profile);
    if (saved.capability != capability ||
        saved.providerId != provider ||
        saved.model != safeModel) {
      _bad();
    }
  }

  @override
  Future<void> clearBinding(
    String profileId,
    ModelCapability capability,
  ) async {
    final profile = _id(profileId, 'profile');
    await connection.request(
      'DELETE',
      _profilePath(
        profile,
        Routes.aiBinding,
      ).replaceFirst('{capability}', capability.wire),
      allowEmptySuccess: true,
    );
  }

  List<ChatFallback> _fallbacksFromJson(Object? value) {
    final object = _object(value);
    WireShape.requireFields(object, const {'fallbacks'});
    if (object['fallbacks'] is! List) {
      _bad();
    }
    final chain = <ChatFallback>[];
    var expectedPosition = 0;
    for (final entry in object['fallbacks'] as List) {
      final item = _object(entry);
      WireShape.requireFields(item, const {'position', 'provider_id', 'model'});
      if (item['position'] is! int ||
          item['position'] != expectedPosition ||
          item['provider_id'] is! String ||
          item['model'] is! String) {
        _bad();
      }
      chain.add(
        ChatFallback(
          position: expectedPosition,
          providerId: _id(item['provider_id'] as String, 'provider'),
          model: _model(item['model'] as String),
        ),
      );
      expectedPosition++;
    }
    return List.unmodifiable(chain);
  }

  @override
  Future<List<ChatFallback>> loadChatFallbacks(String profileId) async {
    final profile = _id(profileId, 'profile');
    return _fallbacksFromJson(
      await connection.request(
        'GET',
        _profilePath(profile, Routes.aiChatFallbacks),
      ),
    );
  }

  @override
  Future<void> saveChatFallbacks(
    String profileId,
    List<ChatFallbackDraft> fallbacks,
  ) async {
    final profile = _id(profileId, 'profile');
    if (fallbacks.length > 8) _bad();
    final body = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final fallback in fallbacks) {
      final provider = _id(fallback.providerId, 'provider');
      final model = _model(fallback.model);
      if (!seen.add('$provider\u0000$model')) _bad();
      body.add({'providerId': provider, 'model': model});
    }
    final result = await connection.request(
      'PUT',
      _profilePath(profile, Routes.aiChatFallbacks),
      body: {'fallbacks': body},
    );
    final saved = _fallbacksFromJson(result);
    if (saved.length != body.length ||
        saved.indexed.any(
          (entry) =>
              entry.$2.providerId != body[entry.$1]['providerId'] ||
              entry.$2.model != body[entry.$1]['model'],
        )) {
      _bad();
    }
  }

  static BudgetLayer? _layer(String wire) {
    for (final layer in BudgetLayer.values) {
      if (layer.name == wire) return layer;
    }
    return null;
  }

  @override
  Future<ModelUsageOverview> loadUsage(String profileId) async {
    final profile = _id(profileId, 'profile');
    final diagnostics = ModelDiagnosticsApi(connection);
    final usage = await diagnostics.readTodayUsage(profile);
    final budget = await diagnostics.readBudget(profile);
    final usageStatus = switch (usage.status) {
      DiagnosticsReadStatus.loaded => ModelAccessReadStatus.loaded,
      DiagnosticsReadStatus.unconfigured => ModelAccessReadStatus.unconfigured,
      _ => ModelAccessReadStatus.unavailable,
    };
    final budgetStatus = switch (budget.status) {
      DiagnosticsReadStatus.loaded => ModelAccessReadStatus.loaded,
      DiagnosticsReadStatus.unconfigured => ModelAccessReadStatus.unconfigured,
      _ => ModelAccessReadStatus.unavailable,
    };
    final usageValue = usage.value;
    final budgetValue = budget.value;
    final byCapability = <ModelCapability, BigInt>{};
    final unknownCapabilities = <ModelCapability>{};
    final byLayer = <BudgetLayer, BigInt>{};
    if (usageValue != null) {
      for (final entry in usageValue.byCapability.entries) {
        final cap = ModelCapability.tryParse(entry.key);
        if (cap != null) byCapability[cap] = entry.value;
      }
      for (final entry in usageValue.byLayer.entries) {
        final layer = _layer(entry.key);
        if (layer != null) byLayer[layer] = entry.value;
      }
      for (final wire in usageValue.unknownCapabilities) {
        final cap = ModelCapability.tryParse(wire);
        if (cap != null) unknownCapabilities.add(cap);
      }
    }
    final layerLimits = <BudgetLayer, int>{};
    final capabilityLimits = <ModelCapability, int>{};
    if (budgetValue != null) {
      for (final entry in budgetValue.layerLimits.entries) {
        final layer = _layer(entry.key);
        if (layer != null) layerLimits[layer] = entry.value;
      }
      for (final entry in budgetValue.capabilityLimits.entries) {
        final cap = ModelCapability.tryParse(entry.key);
        if (cap != null) capabilityLimits[cap] = entry.value;
      }
    }
    return ModelUsageOverview(
      usageStatus: usageStatus,
      budgetStatus: budgetStatus,
      budgetDay: usageValue?.budgetDay,
      offsetMinutes: usageValue?.offsetMinutes,
      recordedTokens: usageValue?.recordedTokens,
      byCapability: byCapability,
      byLayer: byLayer,
      unknownCapabilities: unknownCapabilities,
      dailyTokens: budgetValue?.dailyTokens,
      layerLimits: layerLimits,
      capabilityLimits: capabilityLimits,
    );
  }
}
