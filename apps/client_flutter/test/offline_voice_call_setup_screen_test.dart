import 'dart:async';

import 'package:client_flutter/features/voice/offline_voice_call_setup_screen.dart';
import 'package:client_flutter/net/direct_doubao_voice_api.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:client_flutter/ui/ui.dart' show JyBanner;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _chatRecord = <String, Object?>{
  'version': 1,
  'profileId': 'profile-nora',
  'personaText': '温和简短',
  'model': 'chat-model',
  'endpoint': 'https://provider.example/v1/chat/completions',
  'key': 'chat-secret-not-rendered',
};

void main() {
  testWidgets(
    'voice setup derives endpoints but requires explicit models and voice',
    (tester) async {
      DirectAsrConfig? asr;
      DirectTtsConfig? tts;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1800);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineVoiceCallSetupScreen(
            chatRecord: _chatRecord,
            onSave: (asrConfig, ttsConfig) async {
              asr = asrConfig;
              tts = ttsConfig;
            },
          ),
        ),
      );

      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const Key('offline-voice-asr-endpoint')),
            )
            .controller!
            .text,
        'https://provider.example/v1/audio/transcriptions',
      );
      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const Key('offline-voice-tts-endpoint')),
            )
            .controller!
            .text,
        'https://provider.example/v1/audio/speech',
      );
      expect(find.textContaining('chat-secret-not-rendered'), findsNothing);

      await tester.tap(find.byKey(const Key('offline-voice-save')));
      await tester.pump();
      expect(asr, isNull);
      expect(tts, isNull);
      expect(find.textContaining('请完整填写'), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('offline-voice-asr-model')),
        'asr-explicit',
      );
      await tester.enterText(
        find.byKey(const Key('offline-voice-asr-key')),
        'asr-secret',
      );
      await tester.enterText(
        find.byKey(const Key('offline-voice-tts-model')),
        'tts-explicit',
      );
      await tester.enterText(
        find.byKey(const Key('offline-voice-tts-key')),
        'tts-secret',
      );
      await tester.enterText(
        find.byKey(const Key('offline-voice-fixed-voice')),
        'fixed-owner-voice',
      );
      await tester.tap(find.byKey(const Key('offline-voice-save')));
      await tester.pumpAndSettle();

      expect(asr?.model, 'asr-explicit');
      expect(asr?.apiKey, 'asr-secret');
      expect(tts?.model, 'tts-explicit');
      expect(tts?.apiKey, 'tts-secret');
      expect(tts?.voice, 'fixed-owner-voice');
      expect(tts?.responseFormat, 'wav');
      expect(tts?.mime, 'audio/wav');
    },
  );

  testWidgets('voice setup never renders credentials for an invalid session', (
    tester,
  ) async {
    final session = ChangeNotifier();
    var saved = false;
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineVoiceCallSetupScreen(
          chatRecord: _chatRecord,
          session: session,
          isCurrent: () => false,
          onSave: (asr, tts) async => saved = true,
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('offline-voice-save')), findsNothing);
    expect(find.textContaining('会话已失效'), findsOneWidget);
    expect(saved, isFalse);
    session.dispose();
  });

  testWidgets(
    'Doubao mode restores visible fields and saves explicit WSS config',
    (tester) async {
      DirectDoubaoVoiceConfig? savedDoubao;
      var savedOpenAi = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1800);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineVoiceCallSetupScreen(
            chatRecord: _chatRecord,
            savedRecord: const {
              'provider': 'doubao',
              'asr': {
                'endpoint': 'wss://asr.example/v3/sauc/bigmodel_nostream',
                'resourceId': 'saved-asr-resource',
              },
              'tts': {
                'endpoint': 'wss://tts.example/v3/tts/bidirection',
                'resourceId': 'saved-tts-resource',
                'model': 'saved-voice-model',
                'voice': 'saved-owner-voice',
                'format': 'wav',
                'sampleRate': 16000,
              },
            },
            onSave: (asr, tts) async => savedOpenAi = true,
            onSaveDoubao: (config) async => savedDoubao = config,
          ),
        ),
      );

      String textOf(String key) =>
          tester.widget<TextFormField>(find.byKey(Key(key))).controller!.text;
      expect(
        textOf('offline-voice-doubao-asr-endpoint'),
        'wss://asr.example/v3/sauc/bigmodel_nostream',
      );
      expect(
        textOf('offline-voice-doubao-asr-resource-id'),
        'saved-asr-resource',
      );
      expect(
        textOf('offline-voice-doubao-tts-endpoint'),
        'wss://tts.example/v3/tts/bidirection',
      );
      expect(
        textOf('offline-voice-doubao-tts-resource-id'),
        'saved-tts-resource',
      );
      expect(textOf('offline-voice-doubao-model'), 'saved-voice-model');
      expect(textOf('offline-voice-doubao-fixed-voice'), 'saved-owner-voice');
      expect(textOf('offline-voice-doubao-key'), isEmpty);
      expect(find.textContaining('chat-secret-not-rendered'), findsNothing);

      await tester.enterText(
        find.byKey(const Key('offline-voice-doubao-key')),
        'doubao-owner-secret',
      );
      await tester.tap(find.byKey(const Key('offline-voice-save')));
      await tester.pumpAndSettle();

      expect(savedOpenAi, isFalse);
      expect(savedDoubao, isNotNull);
      expect(
        savedDoubao!.asrEndpoint,
        'wss://asr.example/v3/sauc/bigmodel_nostream',
      );
      expect(savedDoubao!.asrResourceId, 'saved-asr-resource');
      expect(savedDoubao!.ttsEndpoint, 'wss://tts.example/v3/tts/bidirection');
      expect(savedDoubao!.ttsResourceId, 'saved-tts-resource');
      expect(savedDoubao!.apiKey, 'doubao-owner-secret');
      expect(savedDoubao!.model, 'saved-voice-model');
      expect(savedDoubao!.voice, 'saved-owner-voice');
      expect(savedDoubao!.format, 'wav');
      expect(savedDoubao!.sampleRate, 16000);
    },
  );

  testWidgets('Doubao save without a key is rejected without a callback', (
    tester,
  ) async {
    var savedDoubao = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1800);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineVoiceCallSetupScreen(
          chatRecord: _chatRecord,
          onSave: (asr, tts) async {},
          onSaveDoubao: (config) async => savedDoubao = true,
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('offline-voice-provider-doubao')));
    await tester.pumpAndSettle();
    for (final entry in {
      'offline-voice-doubao-asr-endpoint':
          'wss://asr.example/v3/sauc/bigmodel_nostream',
      'offline-voice-doubao-asr-resource-id': 'asr-resource',
      'offline-voice-doubao-tts-endpoint':
          'wss://tts.example/v3/tts/bidirection',
      'offline-voice-doubao-tts-resource-id': 'tts-resource',
      'offline-voice-doubao-model': 'voice-model',
      'offline-voice-doubao-fixed-voice': 'owner-voice',
    }.entries) {
      await tester.enterText(find.byKey(Key(entry.key)), entry.value);
    }
    await tester.tap(find.byKey(const Key('offline-voice-save')));
    await tester.pump();

    expect(savedDoubao, isFalse);
    expect(find.textContaining('请完整填写'), findsOneWidget);
  });

  testWidgets(
    'session invalidation clears Doubao key drafts and disables save',
    (tester) async {
      final session = ChangeNotifier();
      var current = true;
      var savedDoubao = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1800);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        session.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineVoiceCallSetupScreen(
            chatRecord: _chatRecord,
            session: session,
            isCurrent: () => current,
            onSave: (asr, tts) async {},
            onSaveDoubao: (config) async => savedDoubao = true,
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('offline-voice-provider-doubao')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('offline-voice-doubao-key')),
        'doubao-lock-secret',
      );
      await tester.enterText(
        find.byKey(const Key('offline-voice-doubao-model')),
        'lock-draft-model',
      );
      current = false;
      session.notifyListeners();
      await tester.pumpAndSettle();

      expect(find.textContaining('会话已失效'), findsOneWidget);
      expect(find.byKey(const Key('offline-voice-save')), findsNothing);
      expect(find.textContaining('doubao-lock-secret'), findsNothing);
      expect(find.textContaining('lock-draft-model'), findsNothing);
      expect(savedDoubao, isFalse);
    },
  );

  // ---- v3 视觉行为（批次 4）----

  testWidgets('setup groups real parameters and explains their scope', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 2400);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineVoiceCallSetupScreen(
          chatRecord: _chatRecord,
          onSave: (asr, tts) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final title in <String>['语音服务提供方', '语音识别（ASR）', '语音合成（TTS）', '音频格式']) {
      expect(find.text(title), findsOneWidget, reason: 'missing group $title');
    }
    expect(find.byKey(const Key('offline-voice-format')), findsOneWidget);
    expect(find.byKey(const Key('offline-voice-save-note')), findsOneWidget);
    // 仍然只显示真实可保存参数，没有假试听/假播放控件。
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
  });

  testWidgets('saving disables repeat taps and keeps entered values', (
    tester,
  ) async {
    final gate = Completer<void>();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 2400);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineVoiceCallSetupScreen(
          chatRecord: _chatRecord,
          onSave: (asr, tts) => gate.future,
        ),
      ),
    );
    await _fillValidOpenAiConfig(tester);
    await tester.tap(find.byKey(const Key('offline-voice-save')));
    await tester.pump();
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('offline-voice-save')),
    );
    expect(button.onPressed, isNull);
    expect(find.text('正在保存…'), findsOneWidget);
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('offline-voice-asr-model')),
          )
          .controller!
          .text,
      'capture-asr-model',
    );
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('保存语音设置'), findsOneWidget);
  });

  testWidgets('save failure keeps input and shows a local error', (
    tester,
  ) async {
    var attempts = 0;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 2400);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineVoiceCallSetupScreen(
          chatRecord: _chatRecord,
          onSave: (asr, tts) async {
            attempts += 1;
            throw StateError('capture failure');
          },
        ),
      ),
    );
    await _fillValidOpenAiConfig(tester);
    await tester.tap(find.byKey(const Key('offline-voice-save')));
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(find.byType(JyBanner), findsOneWidget);
    expect(find.byKey(const Key('offline-voice-error')), findsOneWidget);
    expect(find.textContaining('语音设置未保存，请重试'), findsOneWidget);
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('offline-voice-fixed-voice')),
          )
          .controller!
          .text,
      'capture-owner-voice',
    );
  });
}

/// 填入一份合法、可保存的 OpenAI 兼容配置（只写内存 controller）。
Future<void> _fillValidOpenAiConfig(WidgetTester tester) async {
  const values = <String, String>{
    'offline-voice-asr-endpoint':
        'https://provider.example/v1/audio/transcriptions',
    'offline-voice-asr-model': 'capture-asr-model',
    'offline-voice-asr-key': 'capture-asr-key',
    'offline-voice-tts-endpoint': 'https://provider.example/v1/audio/speech',
    'offline-voice-tts-model': 'capture-tts-model',
    'offline-voice-tts-key': 'capture-tts-key',
    'offline-voice-fixed-voice': 'capture-owner-voice',
  };
  for (final entry in values.entries) {
    await tester.enterText(find.byKey(Key(entry.key)), entry.value);
  }
  await tester.pump();
}
