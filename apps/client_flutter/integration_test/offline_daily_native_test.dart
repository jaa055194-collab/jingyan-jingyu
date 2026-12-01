import 'dart:convert';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/data/android_private_ai_vault.dart';
import 'package:client_flutter/features/voice/offline_voice_call_config_store.dart';
import 'package:client_flutter/features/world/offline_home.dart';
import 'package:client_flutter/features/world/offline_home_screen.dart';
import 'package:client_flutter/features/world/street3d_android_surface.dart';
import 'package:client_flutter/net/account_auth.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

class _MemoryPersistence implements ClientPersistence {
  @override
  Future<Map<String, Object?>?> read() async => null;
  @override
  Future<void> write(Map<String, Object?> value) async {
    throw StateError('offline home must not write');
  }
}

String _scope(ClientCredentials credentials, String purpose, [String? ai]) =>
    sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'jingyu.android-private-ai.v1',
              credentials.host.origin,
              credentials.accountId,
              credentials.deviceId,
              purpose,
              ai,
            ]),
          ),
        )
        .toString();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'native Keystore restores chat and explicit voice config without a host',
    (tester) async {
      final suffix = DateTime.now().microsecondsSinceEpoch;
      final credentials = ClientCredentials.fromJson({
        'host': 'http://127.0.0.1:9',
        'accountId': 'offline-owner-$suffix',
        'deviceId': 'offline-device-$suffix',
        'accessToken': 'offline-fixture-access',
        'refreshToken': 'offline-fixture-refresh',
      });
      final ai = 'offline-ai-$suffix';
      const vault = AndroidPrivateAiVault();
      await vault.write(_scope(credentials, 'directory'), {
        'version': 1,
        'accounts': [
          {'accountId': ai, 'displayName': '本机小鲸', 'disabled': false},
        ],
      });
      await NativePlatform().invoke<void>('storeSession', {
        'json': jsonEncode({...credentials.toJson(), 'onboarded': true}),
      });
      final runtime = ClientRuntime();
      addTearDown(runtime.dispose);
      await runtime.initialize();
      runtime.reconnect?.cancel();
      expect(runtime.authenticated, isTrue);
      expect(runtime.online, isFalse);
      expect(runtime.ownAiAccounts.single.accountId, ai);

      await runtime.writeAndroidPrivateAiVault('chat', ai, {
        'version': 1,
        'profileId': 'offline-profile-$suffix',
        'personaText': '温和简短',
        'model': 'offline-chat-model',
        'endpoint': 'https://provider.example/v1/chat/completions',
        'key': 'offline-chat-secret',
        'after': 0,
        'syncEnabled': false,
        'exchanges': const [],
      });
      final asr = DirectAsrConfig(
        endpoint: 'https://provider.example/v1/audio/transcriptions',
        model: 'offline-asr-model',
        apiKey: 'offline-asr-secret',
      );
      final tts = DirectTtsConfig(
        endpoint: 'https://provider.example/v1/audio/speech',
        model: 'offline-tts-model',
        apiKey: 'offline-tts-secret',
        voice: 'offline-fixed-voice',
        responseFormat: 'wav',
        mime: 'audio/wav',
      );
      await runtime.writeAndroidPrivateAiVault(
        'voice-call',
        ai,
        encodeOfflineVoiceRecord(asr, tts),
      );

      final restored = ClientRuntime();
      addTearDown(restored.dispose);
      await restored.initialize();
      restored.reconnect?.cancel();
      final chat = await restored.readAndroidPrivateAiVault('chat', ai);
      final voice = decodeOfflineVoiceRecord(
        (await restored.readAndroidPrivateAiVault('voice-call', ai))!,
      );
      expect(chat?['profileId'], 'offline-profile-$suffix');
      expect(chat?['model'], 'offline-chat-model');
      expect(voice.asr!.model, 'offline-asr-model');
      expect(voice.tts!.voice, 'offline-fixed-voice');
      await NativePlatform().invoke<void>('clearSession');
    },
  );

  testWidgets(
    'native WebView renders the local default own home without a host',
    (tester) async {
      final repository = OfflineHomeRepository(
        storage: _MemoryPersistence(),
        selfId: 'offline-owner',
        ownAis: const [],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineHomeScreen(
            repository: repository,
            surfaceBuilder: Street3DAndroidSurface.build,
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('offline-home-interior')), findsOneWidget);
      for (var attempt = 0; attempt < 60; attempt++) {
        await tester.pump(const Duration(milliseconds: 250));
        if (find
            .byKey(const Key('offline-home-rendering'))
            .evaluate()
            .isEmpty) {
          break;
        }
      }
      expect(find.byKey(const Key('offline-home-rendering')), findsNothing);
      expect(find.byKey(const Key('offline-home-problem')), findsNothing);
      expect(find.textContaining('本机默认自宅'), findsWidgets);
    },
  );
}
