import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/features/voice/offline_voice_call.dart';
import 'package:client_flutter/features/voice/offline_voice_call_route.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Asr implements DirectSpeechToText {
  @override
  Future<String> transcribe(Uint8List bytes, {required String mime}) async =>
      '宿主不在，我们还能说话吗？';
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
  }) async => '可以，通话会直接在你的手机和模型服务之间完成。';
  @override
  void close() {}
}

class _Media implements VoiceCallMediaPlatform {
  final controller = StreamController<Uint8List>.broadcast();
  @override
  Stream<Uint8List> get utterances => controller.stream;
  @override
  Future<VoiceCaptureStart> startCapture() async => VoiceCaptureStart.started;
  @override
  Future<void> stopCapture() async {}
  @override
  Future<VisionFrameCapture> captureVisionFrame() async =>
      const VisionFrameUnavailable('offline');
  @override
  Future<void> dispose() => controller.close();
  void emit() {
    final bytes = Uint8List(76);
    bytes.setAll(0, 'RIFF'.codeUnits);
    bytes.setAll(8, 'WAVE'.codeUnits);
    controller.add(bytes);
  }
}

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  for (final (family, path) in [
    ('Ahem', cjk),
    ('Roboto', cjk),
    ('MaterialIcons', icons),
  ]) {
    await (FontLoader(family)..addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        ))
        .load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('capture real direct offline call without a player', (
    tester,
  ) async {
    await _loadFonts();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final session = ChangeNotifier();
    final media = _Media();
    final host = OfflineVoiceCallHost(
      config: OfflineVoiceCallConfig.fromCachedPrivateChat(
        aiId: 'profile-nora',
        ownerAccountId: 'owner-1',
        record: const {
          'version': 1,
          'profileId': 'profile-nora',
          'personaText': '温和简短',
          'model': 'chat-model',
          'endpoint': 'https://provider.example/v1/chat/completions',
          'key': 'synthetic-chat-key',
        },
        asr: DirectAsrConfig(
          endpoint: 'https://provider.example/v1/audio/transcriptions',
          model: 'asr-model',
          apiKey: 'asr-key',
        ),
        tts: DirectTtsConfig(
          endpoint: 'https://provider.example/v1/audio/speech',
          model: 'tts-model',
          apiKey: 'tts-key',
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
    final boundary = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: RepaintBoundary(
          key: boundary,
          child: OfflineVoiceCallRoute(
            conversationId: '小鲸',
            aiId: 'profile-nora',
            host: host,
            media: media,
            session: session,
            isCurrent: () => true,
            disposeHost: host.dispose,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('voice-call-start')));
    await tester.pumpAndSettle();
    media.emit();
    await tester.pumpAndSettle();
    expect(find.text('宿主不在，我们还能说话吗？'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final bytes = await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    File(const String.fromEnvironment('CAPTURE_PATH'))
        .writeAsBytesSync(bytes!.buffer.asUint8List());
    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
  });
}
