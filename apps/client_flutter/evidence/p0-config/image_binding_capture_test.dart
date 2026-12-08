import 'dart:io';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for the imageGen binding entry (P0-1).
///
/// The same driver runs on the baseline revision (Before: the image section is
/// read-only and offers no way to bind) and on the fixed revision (After: the
/// provider/model binding form exists and saving refreshes the section). The
/// fixture mirrors test/ai_config_image_binding_test.dart so the real identity,
/// readiness and image-settings parsers run at the host boundary.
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

class _RecordingWriter implements AiConfigWriter {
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
    host!.imageBindingProviderId = providerId;
    host!.imageBindingModel = model;
  }

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) => throw UnimplementedError();

  _Host? host;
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

void main() {
  testWidgets('imageGen binding entry before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final host = _Host();
    addTearDown(host.close);
    final writer = _RecordingWriter()..host = host;
    final model = _Model();
    addTearDown(model.dispose);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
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
      ),
    );
    await tester.pumpAndSettle();

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('image-binding-$stage-$name.png'),
      );
    }

    // Both revisions expose the same read path: Android identity + readiness.
    final read = find.byKey(const Key('android-ai-config-read'));
    await tester.ensureVisible(read);
    await tester.pumpAndSettle();
    await tester.tap(read);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('image-generation-settings')), findsOneWidget);

    // Bring the image section to the top of the viewport deterministically.
    final section = find.byKey(const Key('image-generation-settings'));
    await tester.ensureVisible(section);
    await tester.pumpAndSettle();
    await capture('section');

    if (stage != 'after') return;

    // After only: fill the new binding form and save, then capture the
    // refreshed section where 允许生图 is finally available.
    final dropdown = find.byKey(const Key('image-binding-provider'));
    await tester.ensureVisible(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('生图服务 · image-provider').last);
    await tester.pumpAndSettle();
    final modelField = find.byKey(const Key('image-binding-model'));
    await tester.ensureVisible(modelField);
    await tester.enterText(modelField, 'doubao-seedream-4-0');
    await tester.pumpAndSettle();
    final save = find.byKey(const Key('image-binding-save'));
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    await capture('saved');
    expect(host.imageBindingProviderId, 'image-provider');
    expect(host.imageBindingModel, 'doubao-seedream-4-0');
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('image-enabled')))
          .onChanged,
      isNotNull,
    );
  });
}
