import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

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

const captureProfile = '/api/v1/ai-profiles/profile-brain';
const captureIdentity = {
  'profileId': 'profile-brain',
  'accountId': 'ai-brain',
  'ownerAccountId': 'owner-brain',
};

class CaptureHost extends HostConnection {
  CaptureHost() : super(Uri.parse('http://localhost'), 'capture');

  final rows = <Map<String, Object?>>[
    binding('chat', 'chat-provider', 'reef/chat/model-v3'),
    binding('chatFast', 'fast-provider', 'reef/fast/model-v1'),
  ];

  static Map<String, Object?> binding(
    String capability,
    String provider,
    String model,
  ) => {
    'owner_id': 'owner-brain',
    'ai_profile_id': 'profile-brain',
    'capability': capability,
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
    return switch ((method, path)) {
      ('POST', Routes.aiProfileRegister) => captureIdentity,
      ('GET', captureProfile) => captureIdentity,
      ('GET', '$captureProfile/persona') => {
        'aiId': 'profile-brain',
        'version': 1,
        'locked': false,
        'layers': {
          'p0': {'name': '琉璃鲸'},
          'p1': {'tone': '温柔'},
          'p2': {'mood': '安静'},
        },
      },
      ('GET', '/api/v1/model-providers/chat-provider') =>
        provider('chat-provider', 'chat', 'https://chat.example.test/v1'),
      ('GET', '/api/v1/model-providers/fast-provider') =>
        provider('fast-provider', 'chatFast', 'https://fast.example.test/v1'),
      _ => throw StateError('Unexpected capture request $method $path'),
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
    if (method != 'GET' || path != '$captureProfile/bindings') {
      throw StateError('Unexpected capture list $method $path');
    }
    return rows;
  }

  static Map<String, Object?> provider(
    String id,
    String capability,
    String baseUrl,
  ) => {
    'id': id,
    'name': id,
    'base_url': baseUrl,
    'key_mask': '****fixture',
    'enabled': true,
    'capabilities': [capability],
  };
}

class CaptureModel extends ShellViewModel {
  @override
  String get connectedAccountId => 'owner-brain';
  @override
  bool get online => true;
  @override
  bool get locked => false;
  @override
  bool get busy => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-brain', displayName: '琉璃鲸', disabled: false),
  ];
}

Future<({CaptureModel model, OwnerAiReadinessApi readiness, OwnerAiDirectApi direct})>
    captureSession(CaptureHost host) async {
  final model = CaptureModel();
  return (
    model: model,
    readiness: OwnerAiReadinessApi(host),
    direct: OwnerAiDirectApi(host),
  );
}
