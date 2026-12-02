import 'dart:async';

import 'package:client_flutter/features/voice/offline_voice_call.dart';
import 'package:client_flutter/features/voice/offline_voice_call_route.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Asr implements DirectSpeechToText {
  @override
  Future<String> transcribe(Uint8List bytes, {required String mime}) async =>
      '测试';
  @override
  Future<void> close() async {}
}

class _Tts implements DirectTextToSpeech {
  @override
  Future<DirectVoiceSpeech> synthesize(String text) async =>
      DirectVoiceSpeech(bytes: Uint8List.fromList([1]), mime: 'audio/wav');
  @override
  Future<void> close() async {}
}

class _Chat implements OfflineVoiceChatModel {
  @override
  Future<String> reply({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) async => '回复';

  @override
  void close() {}
}

class _Media implements VoiceCallMediaPlatform {
  final controller = StreamController<Uint8List>.broadcast();
  int stops = 0;
  int disposals = 0;
  Completer<void>? stopGate;

  @override
  Stream<Uint8List> get utterances => controller.stream;
  @override
  Future<VoiceCaptureStart> startCapture() async => VoiceCaptureStart.started;
  @override
  Future<void> stopCapture() async {
    stops++;
    await stopGate?.future;
  }
  @override
  Future<VisionFrameCapture> captureVisionFrame() async =>
      const VisionFrameUnavailable('offline');
  @override
  Future<void> dispose() async {
    disposals++;
    await controller.close();
  }
}

OfflineVoiceCallHost _host() => OfflineVoiceCallHost(
  config: OfflineVoiceCallConfig.fromCachedPrivateChat(
    aiId: 'profile-nora',
    ownerAccountId: 'owner-1',
    record: const {
      'version': 1,
      'profileId': 'profile-nora',
      'personaText': '温和',
      'model': 'chat-model',
      'endpoint': 'https://provider.example/v1/chat/completions',
      'key': 'chat-secret',
    },
    asr: DirectAsrConfig(
      endpoint: 'https://provider.example/v1/audio/transcriptions',
      model: 'asr-model',
      apiKey: 'asr-secret',
    ),
    tts: DirectTtsConfig(
      endpoint: 'https://provider.example/v1/audio/speech',
      model: 'tts-model',
      apiKey: 'tts-secret',
      voice: 'fixed-voice',
      responseFormat: 'wav',
      mime: 'audio/wav',
    ),
  ),
  createTurn: () => OfflineVoiceTurnPorts(
    speechToText: _Asr(),
    textToSpeech: _Tts(),
    chat: _Chat(),
  ),
);

void main() {
  testWidgets('session invalidation closes local media and leaves the call', (
    tester,
  ) async {
    final session = ChangeNotifier();
    var current = true;
    final media = _Media();
    final host = _host();
    var hostDisposals = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => OfflineVoiceCallRoute(
                  conversationId: '本机私聊',
                  aiId: 'profile-nora',
                  host: host,
                  media: media,
                  session: session,
                  isCurrent: () => current,
                  disposeHost: () async {
                    hostDisposals++;
                    await host.dispose();
                  },
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await tester.pumpAndSettle();

    current = false;
    session.notifyListeners();
    await tester.pumpAndSettle();

    expect(find.text('open'), findsOneWidget);
    expect(media.stops, greaterThan(0));
    expect(media.disposals, 1);
    expect(hostDisposals, 1);
    expect(() => host.openStream('unknown'), throwsStateError);
    session.dispose();
  });

  testWidgets('pre-mount invalidation never exposes the direct call route', (
    tester,
  ) async {
    final session = ChangeNotifier();
    final media = _Media()..stopGate = Completer<void>();
    final host = _host();
    var hostDisposals = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => OfflineVoiceCallRoute(
                  conversationId: '本机私聊',
                  aiId: 'profile-nora',
                  host: host,
                  media: media,
                  session: session,
                  isCurrent: () => false,
                  disposeHost: () async {
                    hostDisposals++;
                    await host.dispose();
                  },
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('voice-call-start')), findsNothing);
    expect(hostDisposals, 1, reason: 'host cancel must not wait for media');
    expect(media.disposals, 0);
    media.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('open'), findsOneWidget);
    expect(media.disposals, 1);
    session.dispose();
  });
}
