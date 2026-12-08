import 'dart:io';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// Fonts are supplied with --dart-define by the evidence command. Fail loudly
/// instead of capturing tofu or fallback glyphs.
const captureStage = String.fromEnvironment('CAPTURE_STAGE');
const captureCjkFont = String.fromEnvironment('CAPTURE_CJK_FONT');
const captureIconFont = String.fromEnvironment('CAPTURE_ICON_FONT');

Future<void> loadCaptureFonts() async {
  if (captureCjkFont.isEmpty || captureIconFont.isEmpty) {
    throw StateError(
      'CAPTURE_CJK_FONT and CAPTURE_ICON_FONT must be provided.',
    );
  }
  for (final (family, path) in [
    ('Roboto', captureCjkFont),
    ('Ahem', captureCjkFont),
    ('FlutterTest', captureCjkFont),
    ('MaterialIcons', captureIconFont),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

const captureProfileId = 'profile-model-hub';
const captureOwnerId = 'owner-model-hub';
const captureAiAccountId = 'ai-model-hub';
const captureIdentity = {
  'profileId': captureProfileId,
  'accountId': captureAiAccountId,
  'ownerAccountId': captureOwnerId,
};

/// Host boundary used by the real identity/readiness parsers in the page.
/// No network request leaves the process and no credential is stored.
class CaptureHost extends HostConnection {
  CaptureHost() : super(Uri.parse('http://localhost'), 'capture');

  final bindingRows = <Map<String, Object?>>[
    _binding('chat', 'provider-chat', 'jingyu-chat-pro'),
    _binding('chatFast', 'provider-fast', 'jingyu-fast-mini'),
    _binding('imageGen', 'provider-image', 'jingyu-image-v2'),
  ];

  static Map<String, Object?> _binding(
    String capability,
    String provider,
    String model,
  ) => {
    'owner_id': captureOwnerId,
    'ai_profile_id': captureProfileId,
    'capability': capability,
    'provider_id': provider,
    'model': model,
  };

  void setBinding(String capability, String provider, String model) {
    bindingRows
      ..removeWhere((row) => row['capability'] == capability)
      ..add(_binding(capability, provider, model));
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'POST' && path == Routes.aiProfileRegister) {
      return captureIdentity;
    }
    if (method == 'GET' &&
        path == Routes.aiProfile.replaceFirst('{aiId}', captureProfileId)) {
      return captureIdentity;
    }
    throw StateError('Unexpected capture request $method $path');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    if (method == 'GET' &&
        path == Routes.aiBindings.replaceFirst('{aiId}', captureProfileId)) {
      return List<Object?>.from(bindingRows);
    }
    throw StateError('Unexpected capture list request $method $path');
  }
}

class CaptureShell extends ShellViewModel {
  @override
  String get connectedAccountId => captureOwnerId;
  @override
  bool online = true;
  @override
  bool locked = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(
      accountId: captureAiAccountId,
      displayName: '琉璃鲸',
      disabled: false,
    ),
  ];
}

ProviderConfigView captureProvider({
  required String id,
  required String name,
  required String baseUrl,
  required String keyMask,
  required List<String> capabilities,
  bool enabled = true,
}) => ProviderConfigView(
  id: id,
  name: name,
  baseUrl: baseUrl,
  keyMask: keyMask,
  enabled: enabled,
  capabilities: capabilities,
);

final captureProviders = <ProviderConfigView>[
  captureProvider(
    id: 'provider-chat',
    name: '鲸云对话',
    baseUrl: 'https://api.jingyu.example/v1',
    keyMask: '****8f2c',
    capabilities: const ['chat', 'chatFast'],
  ),
  captureProvider(
    id: 'provider-fast',
    name: '鲸云极速',
    baseUrl: 'https://fast.jingyu.example/v1',
    keyMask: '****4a91',
    capabilities: const ['chatFast'],
  ),
  captureProvider(
    id: 'provider-image',
    name: '鲸云生图',
    baseUrl: 'https://image.jingyu.example/v1',
    keyMask: '****c7d2',
    capabilities: const ['imageGen'],
  ),
  captureProvider(
    id: 'provider-local',
    name: '本地实验模型',
    baseUrl: 'http://127.0.0.1:11434/v1',
    keyMask: '****',
    capabilities: const ['chat', 'chatFast'],
    enabled: false,
  ),
];
