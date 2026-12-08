import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _profileId = 'profile-selected';
const _profilePath = '/api/v1/ai-profiles/$_profileId';
const _identity = {
  'profileId': _profileId,
  'accountId': 'ai-selected',
  'ownerAccountId': 'owner',
};
const _persona = {
  'aiId': _profileId,
  'version': 1,
  'locked': false,
  'layers': {
    'p0': {'name': '小鲸'},
    'p1': {'tone': 'warm'},
    'p2': {'mood': 'calm'},
  },
};

/// Reads are exercised at the host boundary so Android identity, readiness,
/// bindings and image settings keep their real parsers and guards.
class _Host extends HostConnection {
  _Host() : super(Uri.parse('http://localhost'), 'fixture');

  final requests = <(String, String)>[];
  String? imageBindingProviderId;
  String? imageBindingModel;

  Map<String, Object?> _imageSettings() => {
    'owner_id': 'owner',
    'ai_profile_id': _profileId,
    'image_enabled': false,
    'on_user_request': true,
    'chat_unprompted': false,
    'diary_illustration': false,
    'moment_illustration': false,
    'sticker_generation': false,
    'selfie_share': false,
    'proactive_to_owner': false,
    'to_friends': false,
    'approval_required': true,
    'daily_cap': 5,
    'generate_image_visible': false,
  };

  Map<String, Object?> _provider(String id, String cap, String url) => {
    'id': id,
    'name': 'Fixture $id',
    'base_url': url,
    'key_mask': '****z9y8',
    'enabled': true,
    'capabilities': [cap],
  };

  Map<String, Object?> _binding(String cap, String provider, String model) => {
    'owner_id': 'owner',
    'ai_profile_id': _profileId,
    'capability': cap,
    'provider_id': provider,
    'model': model,
  };

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path));
    return switch ((method, path)) {
      ('POST', Routes.aiProfileRegister) => _identity,
      ('GET', _profilePath) => _identity,
      ('GET', '$_profilePath/persona') => _persona,
      ('GET', '$_profilePath/image-generation') => _imageSettings(),
      ('GET', '/api/v1/model-providers/chat-provider') => _provider(
        'chat-provider',
        'chat',
        'https://chat.example.test/v1',
      ),
      ('GET', '/api/v1/model-providers/image-provider') => _provider(
        'image-provider',
        'imageGen',
        'https://image.example.test/v1',
      ),
      _ => throw StateError('Unexpected fixture request $method $path'),
    };
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    requests.add((method, path));
    return [
      _binding('chat', 'chat-provider', 'reef/chat/model-v1'),
      if (imageBindingProviderId != null && imageBindingModel != null)
        _binding('imageGen', imageBindingProviderId!, imageBindingModel!),
    ];
  }
}

class _Model extends ShellViewModel {
  @override
  String get connectedAccountId => 'owner';
  @override
  bool online = true;
  @override
  bool locked = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-selected', displayName: '琉璃鲸', disabled: false),
  ];
}

/// The editor contract under test is the write call, not the transport; this
/// fake records exactly what the UI submitted and never performs a host write.
class _RecordingWriter implements AiConfigWriter {
  final imageCalls = <({String profileId, String providerId, String model})>[];
  void Function(String providerId, String model)? onImageBindingSaved;

  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) => throw UnimplementedError();

  @override
  Future<ProviderConfigView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<String>? capabilities,
    bool? enabled,
  }) => throw UnimplementedError();

  @override
  Future<void> initializePersona(
    String aiProfileId, {
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
  }) => throw UnimplementedError();

  @override
  Future<void> editPersona(
    String aiProfileId, {
    required int expectedVersion,
    required String reason,
    required Map<String, String?> p0,
    required Map<String, String?> p1,
    required Map<String, String?> p2,
  }) => throw UnimplementedError();

  @override
  Future<void> setChatBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) => throw UnimplementedError();

  @override
  Future<void> setChatFastBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) => throw UnimplementedError();

  @override
  Future<void> setImageBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    imageCalls.add((
      profileId: aiProfileId,
      providerId: providerId,
      model: model,
    ));
    onImageBindingSaved?.call(providerId, model);
  }

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) => throw UnimplementedError();
}

ProviderConfigView _providerView(
  String id,
  String name,
  bool enabled, {
  String capability = 'imageGen',
}) => ProviderConfigView(
  id: id,
  name: name,
  baseUrl: 'https://image.example.test/v1',
  keyMask: '****z9y8',
  enabled: enabled,
  capabilities: [capability],
);

Future<_Model> _pump(
  WidgetTester tester,
  _Host host,
  _RecordingWriter writer,
) async {
  await tester.binding.setSurfaceSize(const Size(375, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(host.close);
  final model = _Model();
  addTearDown(model.dispose);
  writer.onImageBindingSaved = (providerId, model) {
    host.imageBindingProviderId = providerId;
    host.imageBindingModel = model;
  };
  await tester.pumpWidget(
    MaterialApp(
      home: AiConfigEditor(
        session: (model: model, isCurrent: () => !model.locked),
        ownedAiAccountIds: const ['ai-selected'],
        writer: writer,
        androidDetails: (
          aiLabel: '琉璃鲸',
          resolveIdentity: (account) => OwnerAiDirectApi(host)
              .registerOrResolve(
                account,
                expectedOwnerAccountId: 'owner',
                retryAuthentication: false,
              ),
          readiness: OwnerAiReadinessApi(host),
        ),
        imageGeneration: ImageGenerationApi(host),
        readProviders: () async => DiagnosticsRead.loaded([
          _providerView('chat-provider', '聊天服务', true, capability: 'chat'),
          _providerView('image-provider', '生图服务', true),
          _providerView('image-disabled', '生图停用', false),
        ]),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

Finder _key(String key) => find.byKey(Key(key));

Future<void> _tap(WidgetTester tester, String key) async {
  final button = _key(key);
  expect(button, findsOneWidget);
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> _selectImageProvider(WidgetTester tester) async {
  final dropdown = _key('image-binding-provider');
  expect(dropdown, findsOneWidget);
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(dropdown);
  await tester.pumpAndSettle();
  expect(find.text('聊天服务 · chat-provider'), findsNothing);
  expect(find.text('生图停用 · image-disabled（已停用）'), findsOneWidget);
  await tester.tap(find.text('生图服务 · image-provider').last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'selecting an imageGen provider and model saves the binding then rereads it',
    (tester) async {
      final host = _Host();
      final writer = _RecordingWriter();
      await _pump(tester, host, writer);
      await _tap(tester, 'android-ai-config-read');
      expect(_key('image-generation-settings'), findsOneWidget);

      await _selectImageProvider(tester);
      await tester.ensureVisible(_key('image-binding-model'));
      await tester.enterText(
        _key('image-binding-model'),
        '  doubao-seedream-4-0  ',
      );
      await tester.pumpAndSettle();
      final save = _key('image-binding-save');
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      await tester.tap(save);
      await tester.pumpAndSettle();

      expect(writer.imageCalls, hasLength(1));
      expect(writer.imageCalls.single.profileId, _profileId);
      expect(writer.imageCalls.single.providerId, 'image-provider');
      expect(writer.imageCalls.single.model, 'doubao-seedream-4-0');
      expect(find.textContaining('生图绑定已保存'), findsOneWidget);
      // The explicit read after the write proves the host-facing binding view
      // has been refreshed, including the newly available master switch.
      final section = _key('image-generation-settings');
      expect(
        find.descendant(
          of: section,
          matching: find.text('doubao-seedream-4-0'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: section,
          matching: find.text('https://image.example.test/v1'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<SwitchListTile>(_key('image-enabled')).onChanged,
        isNotNull,
      );
    },
  );

  testWidgets('a blank model cannot save an image binding', (tester) async {
    final host = _Host();
    final writer = _RecordingWriter();
    await _pump(tester, host, writer);
    await _tap(tester, 'android-ai-config-read');
    expect(_key('image-generation-settings'), findsOneWidget);
    expect(find.textContaining('无法读取配置'), findsNothing);
    expect(find.text('reef/chat/model-v1'), findsOneWidget);
    expect(_key('image-enabled'), findsOneWidget);

    await _selectImageProvider(tester);
    await tester.ensureVisible(_key('image-binding-model'));
    await tester.enterText(_key('image-binding-model'), '   ');
    await tester.pumpAndSettle();
    final save = _key('image-binding-save');
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.tap(save);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(writer.imageCalls, isEmpty);
    expect(host.requests.where((request) => request.$1 != 'GET'), hasLength(1));
  });
}
