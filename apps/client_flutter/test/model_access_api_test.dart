import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

typedef _Call = (String method, String path, Object? body);

Map<String, Object?> _providerJson({
  String id = 'provider-a',
  String name = 'Provider A',
  String baseUrl = 'https://provider.example/v1',
  String keyMask = '****1234',
  bool enabled = true,
  List<String> capabilities = const ['chat', 'chatFast', 'imageGen'],
  String kind = 'cloud',
}) => {
  'id': id,
  'name': name,
  'base_url': baseUrl,
  'key_mask': keyMask,
  'enabled': enabled,
  'capabilities': capabilities,
  'kind': kind,
};

Map<String, Object?> _bindingJson({
  String profile = 'profile-a',
  String capability = 'chat',
  String provider = 'provider-a',
  String model = 'model-a',
}) => {
  'owner_id': 'owner-fixture',
  'ai_profile_id': profile,
  'capability': capability,
  'provider_id': provider,
  'model': model,
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final calls = <_Call>[];
  Future<Object?> Function(_Call call)? handler;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    final call = (method, path, body);
    calls.add(call);
    final result = await handler!(call);
    if (result is Map<String, Object?>) return result;
    if (result is Map) return result.cast<String, Object?>();
    if (result == null && allowEmptySuccess) return <String, Object?>{};
    throw StateError('Fixture returned a non-object for $call');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    final call = (method, path, body);
    calls.add(call);
    final result = await handler!(call);
    if (result is List) return result;
    throw StateError('Fixture returned a non-list for $call');
  }
}

void main() {
  late _FakeConnection host;
  late ModelAccessApi api;

  setUp(() {
    host = _FakeConnection();
    api = ModelAccessApi(host);
  });

  tearDown(() async {
    await host.close();
  });

  test('provider reads reject unknown keys and unknown capabilities', () async {
    host.handler = (_) async => [_providerJson()];
    final providers = await api.loadProviders();
    expect(providers.single.name, 'Provider A');
    expect(providers.single.keyMask, '****1234');
    expect(providers.single.capabilities, {
      ModelCapability.chat,
      ModelCapability.chatFast,
      ModelCapability.imageGen,
    });
    // Unknown non-sensitive response fields stay forward compatible.
    host.handler = (_) async => [
      {..._providerJson(), 'future_capability_note': 'ignored'},
    ];
    expect((await api.loadProviders()).single.name, 'Provider A');
    for (final invalid in <Object?>[
      [_providerJson()..['api_key'] = 'plaintext'],
      [
        _providerJson(capabilities: ['chat', 'telepathy']),
      ],
      [_providerJson(id: 'bad/id')],
      [_providerJson(baseUrl: 'ftp://provider.example')],
      [_providerJson()..['enabled'] = 1],
    ]) {
      host.handler = (_) async => invalid;
      await expectLater(api.loadProviders(), throwsFormatException);
    }
  });

  test('provider create and update send exact safe bodies', () async {
    host.handler = (call) async {
      expect(
        call.$2,
        anyOf('/api/v1/model-providers', '/api/v1/model-providers/provider-a'),
      );
      return _providerJson();
    };
    await api.createProvider(
      name: 'Provider A',
      baseUrl: 'https://provider.example/v1',
      apiKey: '{{SECRET_client_key}}',
      capabilities: {ModelCapability.chat},
      enabled: true,
    );
    expect(host.calls.single.$1, 'POST');
    expect(host.calls.single.$2, '/api/v1/model-providers');
    expect(host.calls.single.$3, {
      'name': 'Provider A',
      'base_url': 'https://provider.example/v1',
      'api_key': '{{SECRET_client_key}}',
      'capabilities': ['chat'],
      'enabled': true,
    });
    await api.updateProvider(
      'provider-a',
      name: 'Renamed',
      capabilities: {ModelCapability.chat, ModelCapability.vision},
      enabled: false,
    );
    expect(host.calls.last.$1, 'PUT');
    expect(host.calls.last.$2, '/api/v1/model-providers/provider-a');
    expect(host.calls.last.$3, {
      'name': 'Renamed',
      'capabilities': ['chat', 'vision'],
      'enabled': false,
    });
    await api.deleteProvider('provider-a');
    expect(host.calls.last, (
      'DELETE',
      '/api/v1/model-providers/provider-a',
      null,
    ));
  });

  test('catalog discovery and manual catalog use exact routes', () async {
    host.handler = (call) async => switch (call.$2) {
      '/api/v1/model-providers/provider-a/models' => {
        'models': [
          {'id': 'model-a'},
          {'id': 'model-b'},
        ],
      },
      '/api/v1/model-providers/provider-a/catalog' when call.$1 == 'GET' => {
        'models': ['model-a'],
        'features': ['stream', 'vision'],
      },
      '/api/v1/model-providers/provider-a/catalog' => {
        'models': ['model-a', 'manual-b'],
        'features': ['stream'],
      },
      _ => throw StateError('unexpected'),
    };
    expect(await api.discoverModels('provider-a'), ['model-a', 'model-b']);
    final loaded = await api.loadProviderCatalog('provider-a');
    expect(loaded.models, ['model-a']);
    expect(loaded.features, {'stream', 'vision'});
    final saved = await api.saveProviderCatalog(
      'provider-a',
      models: const ['model-a', 'manual-b'],
      features: const {'stream'},
    );
    expect(saved.models, ['model-a', 'manual-b']);
    expect(host.calls.last.$3, {
      'models': ['model-a', 'manual-b'],
      'features': ['stream'],
    });
  });

  test('account defaults load, save and clear by capability', () async {
    host.handler = (call) async => switch (call.$1) {
      'GET' => {
        'defaults': [
          {
            'capability': 'chat',
            'provider_id': 'provider-a',
            'model': 'default-model',
          },
        ],
      },
      'PUT' => {
        'capability': 'chat',
        'provider_id': 'provider-a',
        'model': 'default-model',
      },
      'DELETE' => null,
      _ => throw StateError('unexpected'),
    };
    final loaded = await api.loadAccountDefaults();
    expect(loaded[ModelCapability.chat]!.model, 'default-model');
    final saved = await api.saveAccountDefault(
      ModelCapability.chat,
      providerId: 'provider-a',
      model: 'default-model',
    );
    expect(saved.model, 'default-model');
    expect(host.calls[1].$1, 'PUT');
    expect(host.calls[1].$2, '/api/v1/accounts/me/model-defaults/chat');
    expect(host.calls[1].$3, {
      'providerId': 'provider-a',
      'model': 'default-model',
    });
    await api.clearAccountDefault(ModelCapability.chat);
    expect(host.calls.last.$1, 'DELETE');
    expect(host.calls.last.$2, '/api/v1/accounts/me/model-defaults/chat');
  });

  test('loadAiProfiles resolves each operable own AI account to a profile', () async {
    host.handler = (call) async => switch (call.$2) {
      '/api/v1/accounts/me/ai' => [
        {'accountId': 'ai-a', 'displayName': '鲸 A', 'disabled': false},
        {'accountId': 'ai-b', 'displayName': '鲸 B', 'disabled': true},
      ],
      '/api/v1/ai-profiles/register' => {
        'accountId': call.$3 is Map ? (call.$3! as Map)['accountId'] : null,
        'ownerAccountId': 'owner-fixture',
        'profileId': 'profile-a',
      },
      _ => throw StateError('unexpected'),
    };
    final profiles = await api.loadAiProfiles();
    // Disabled accounts are management-only: the host refuses to register
    // them, so they are never asked for and never blank the whole page.
    expect(profiles.map((profile) => profile.accountId), ['ai-a']);
    expect(profiles.single.profileId, 'profile-a');
    expect(profiles.single.disabled, isFalse);
    expect(host.calls, hasLength(2));
    expect(host.calls[1].$3, {'accountId': 'ai-a'});
  });

  test('disabled accounts are never asked for, even if the host would refuse them', () async {
    host.handler = (call) async {
      if (call.$2 == '/api/v1/accounts/me/ai') {
        return [
          {'accountId': 'ai-a', 'displayName': '鲸 A', 'disabled': false},
          {'accountId': 'ai-b', 'displayName': '鲸 B', 'disabled': true},
        ];
      }
      if (call.$2 == '/api/v1/ai-profiles/register') {
        if ((call.$3! as Map)['accountId'] == 'ai-b') {
          throw const HostRequestException(
            Failure(FailureCode.notFound, 'AI identity not found'),
          );
        }
        return {
          'accountId': 'ai-a',
          'ownerAccountId': 'owner-fixture',
          'profileId': 'profile-a',
        };
      }
      throw StateError('unexpected');
    };
    final profiles = await api.loadAiProfiles();
    expect(profiles.single.accountId, 'ai-a');
    expect(
      host.calls.any((call) => (call.$3 as Map?)?['accountId'] == 'ai-b'),
      isFalse,
    );
  });

  test('bindings list, save and clear with capability path', () async {
    host.handler = (call) async => switch (call.$1) {
      'GET' => [
        _bindingJson(),
        _bindingJson(
          capability: 'imageGen',
          provider: 'provider-b',
          model: 'image-model',
        ),
      ],
      'PUT' => _bindingJson(model: 'next-model'),
      'DELETE' => null,
      _ => throw StateError('unexpected'),
    };
    final bindings = await api.loadBindings('profile-a');
    expect(bindings, hasLength(2));
    expect(bindings[ModelCapability.chat]!.providerId, 'provider-a');
    await api.saveBinding(
      'profile-a',
      ModelCapability.chat,
      providerId: 'provider-a',
      model: 'next-model',
    );
    expect(host.calls[1].$1, 'PUT');
    expect(host.calls[1].$2, '/api/v1/ai-profiles/profile-a/bindings/chat');
    expect(host.calls[1].$3, {
      'providerId': 'provider-a',
      'model': 'next-model',
    });
    await api.clearBinding('profile-a', ModelCapability.imageGen);
    expect(host.calls.last, (
      'DELETE',
      '/api/v1/ai-profiles/profile-a/bindings/imageGen',
      null,
    ));
  });

  test('chat fallback chain keeps order and voice stays out', () async {
    host.handler = (call) async => switch (call.$1) {
      'GET' => {
        'fallbacks': [
          {'position': 0, 'provider_id': 'fallback-a', 'model': 'model-a'},
          {'position': 1, 'provider_id': 'fallback-b', 'model': 'model-b'},
        ],
      },
      'PUT' => {
        'fallbacks': [
          {'position': 0, 'provider_id': 'fallback-b', 'model': 'model-b'},
        ],
      },
      _ => throw StateError('unexpected'),
    };
    final chain = await api.loadChatFallbacks('profile-a');
    expect(chain.map((step) => step.position), [0, 1]);
    expect(chain.map((step) => step.providerId), ['fallback-a', 'fallback-b']);
    await api.saveChatFallbacks('profile-a', const [
      ChatFallbackDraft(providerId: 'fallback-b', model: 'model-b'),
    ]);
    expect(
      host.calls.last.$2,
      '/api/v1/ai-profiles/profile-a/bindings/chat/fallbacks',
    );
    expect(host.calls.last.$3, {
      'fallbacks': [
        {'providerId': 'fallback-b', 'model': 'model-b'},
      ],
    });
    host.handler = (_) async => {
      'fallbacks': [
        {'position': 0, 'provider_id': 'fallback-c'},
      ],
    };
    await expectLater(
      api.saveChatFallbacks('profile-a', const [
        ChatFallbackDraft(providerId: 'fallback-c', model: 'model-c'),
      ]),
      throwsFormatException,
    );
  });

  test('usage overview preserves unconfigured and unknown truth', () async {
    host.handler = (call) async => switch (call.$2) {
      '/api/v1/ai-profiles/profile-a/usage' => {
        'budgetDay': '2026-12-08',
        'offsetMinutes': 480,
        'recordedTokens': '15',
        'byLayer': {
          'b0Life': '0',
          'b1FastBrain': '5',
          'b2DeepChat': '10',
          'b3Proactive': '0',
          'b4Maintenance': '0',
        },
        'byCapability': {
          'chat': '10',
          'chatFast': '5',
          'vision': '0',
          'imageGen': '0',
          'tts': '0',
          'asr': '0',
          'embedding': '0',
        },
        'sourceUsageUnknown': {
          'chat': false,
          'chatFast': false,
          'vision': false,
          'imageGen': true,
          'tts': false,
          'asr': false,
          'embedding': false,
        },
      },
      '/api/v1/ai-profiles/profile-a/budget' => {'configurationRequired': true},
      _ => throw StateError('unexpected'),
    };
    final overview = await api.loadUsage('profile-a');
    expect(overview.usageStatus, ModelAccessReadStatus.loaded);
    expect(overview.budgetStatus, ModelAccessReadStatus.unconfigured);
    expect(overview.recordedTokens, BigInt.from(15));
    expect(overview.usageOf(ModelCapability.chat), BigInt.from(10));
    expect(overview.unknownCapabilities, {ModelCapability.imageGen});
    expect(overview.dailyTokens, isNull);
    expect(overview.unconfiguredBudget, isTrue);
  });

  test('malformed fallback positions and unknown fields fail closed', () async {
    for (final invalid in <Object?>[
      {
        'fallbacks': [
          {'position': 1, 'provider_id': 'a', 'model': 'm'},
        ],
      },
      {
        'fallbacks': [
          {'position': 0, 'provider_id': 'a', 'model': 'm', 'api_key': 'x'},
        ],
      },
      {'fallbacks': [], 'accessToken': 'leak'},
    ]) {
      host.handler = (_) async => invalid;
      await expectLater(
        api.loadChatFallbacks('profile-a'),
        throwsFormatException,
      );
    }
    host.handler = (_) async => {'fallbacks': [], 'future_field': true};
    expect(await api.loadChatFallbacks('profile-a'), isEmpty);
  });
}
