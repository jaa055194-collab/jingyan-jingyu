import 'dart:async';
import 'dart:typed_data';

import 'package:client_flutter/features/voice/offline_voice_call.dart';
import 'package:client_flutter/features/voice/voice_call_screen.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:client_flutter/net/direct_doubao_voice_api.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:client_flutter/net/voice_call_media_api.dart';
import 'package:client_flutter/net/voice_call_stream.dart';
import 'package:client_flutter/platform/voice_call_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final _now = DateTime.utc(2026, 12, 1, 4);

Map<String, Object?> _cachedRecord() => {
  'version': 1,
  'profileId': 'profile-1',
  'personaText': '缓存的本人 AI 人格',
  'model': 'cached-chat-model',
  'endpoint': 'https://chat.example.test/v1/chat/completions',
  'key': 'cached-chat-secret',
  'exchanges': [
    {'id': 'old-1', 'user': '旧文字', 'assistant': '旧回复', 'seq': 1},
  ],
};

DirectAsrConfig _asrConfig() => DirectAsrConfig(
  endpoint: 'https://asr.example.test/v1/audio/transcriptions',
  model: 'offline-asr-explicit',
  apiKey: 'offline-asr-secret',
);

DirectTtsConfig _ttsConfig() => DirectTtsConfig(
  endpoint: 'https://tts.example.test/v1/audio/speech',
  model: 'offline-tts-explicit',
  apiKey: 'offline-tts-secret',
  voice: 'owner-fixed-voice',
  responseFormat: 'wav',
  mime: 'audio/wav',
);

OfflineVoiceCallConfig _config({
  Map<String, Object?>? record,
  String aiId = 'profile-1',
}) => OfflineVoiceCallConfig.fromCachedPrivateChat(
  aiId: aiId,
  ownerAccountId: 'acct-1',
  record: record ?? _cachedRecord(),
  asr: _asrConfig(),
  tts: _ttsConfig(),
);

Uint8List _wav() {
  final bytes = Uint8List(44 + 32);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVE'.codeUnits);
  return bytes;
}

class _FakeAsr implements DirectSpeechToText {
  final calls = <(Uint8List, String)>[];
  final started = Completer<void>();
  String result = '我说第一句';
  Completer<String>? pending;
  int closeCalls = 0;
  bool _closed = false;

  @override
  Future<String> transcribe(Uint8List bytes, {required String mime}) {
    calls.add((bytes, mime));
    if (!started.isCompleted) started.complete();
    if (_closed) {
      return Future.error(
        const DirectVoiceException(DirectVoiceFailure.closed),
      );
    }
    return pending?.future ?? Future.value(result);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    closeCalls++;
    final waiter = pending;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(
        const DirectVoiceException(DirectVoiceFailure.closed),
      );
    }
  }
}

class _FakeTts implements DirectTextToSpeech {
  final texts = <String>[];
  final started = Completer<void>();
  final bytes = Uint8List.fromList([82, 73, 70, 70, 9, 8, 7]);
  Completer<DirectVoiceSpeech>? pending;
  int closeCalls = 0;
  bool _closed = false;

  @override
  Future<DirectVoiceSpeech> synthesize(String text) {
    texts.add(text);
    if (!started.isCompleted) started.complete();
    if (_closed) {
      return Future.error(
        const DirectVoiceException(DirectVoiceFailure.closed),
      );
    }
    return pending?.future ??
        Future.value(DirectVoiceSpeech(bytes: bytes, mime: 'audio/wav'));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    closeCalls++;
    final waiter = pending;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(
        const DirectVoiceException(DirectVoiceFailure.closed),
      );
    }
  }
}

typedef _ChatCall = ({
  String endpoint,
  String model,
  String apiKey,
  String persona,
  String text,
  List<({String user, String assistant})> history,
});

class _FakeChat implements OfflineVoiceChatModel {
  final calls = <_ChatCall>[];
  String replyText = 'AI 第一句';
  Completer<String>? pending;
  final started = Completer<void>();
  int closeCalls = 0;
  bool _closed = false;

  @override
  Future<String> reply({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) {
    calls.add((
      endpoint: endpoint,
      model: model,
      apiKey: apiKey,
      persona: persona,
      text: text,
      history: history,
    ));
    if (!started.isCompleted) started.complete();
    if (_closed) {
      return Future.error(
        const AndroidPrivateModelException(AndroidPrivateModelFailure.closed),
      );
    }
    return pending?.future ?? Future.value(replyText);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    closeCalls++;
    final waiter = pending;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(
        const AndroidPrivateModelException(AndroidPrivateModelFailure.closed),
      );
    }
  }
}

class _FakeTurn {
  final asr = _FakeAsr();
  final tts = _FakeTts();
  final chat = _FakeChat();

  OfflineVoiceTurnPorts get ports =>
      OfflineVoiceTurnPorts(speechToText: asr, textToSpeech: tts, chat: chat);
}

/// A simpler ordered event reader: events are buffered until [next] is called.
class _EventQueue {
  _EventQueue(Stream<VoiceCallStreamEvent> source) {
    subscription = source.listen((event) {
      if (waiters.isNotEmpty) {
        waiters.removeAt(0).complete(event);
      } else {
        pending.add(event);
      }
    });
  }

  final pending = <VoiceCallStreamEvent>[];
  final waiters = <Completer<VoiceCallStreamEvent>>[];
  late final StreamSubscription<VoiceCallStreamEvent> subscription;

  Future<VoiceCallStreamEvent> next() {
    if (pending.isNotEmpty) return Future.value(pending.removeAt(0));
    final completer = Completer<VoiceCallStreamEvent>();
    waiters.add(completer);
    return completer.future.timeout(const Duration(seconds: 2));
  }

  Future<void> cancel() => subscription.cancel();
}

OfflineVoiceCallHost _host({List<_FakeTurn>? turns}) {
  final available = turns ?? <_FakeTurn>[_FakeTurn()];
  var next = 0;
  return OfflineVoiceCallHost(
    config: _config(),
    createTurn: () {
      if (next >= available.length) {
        throw StateError('test did not provide another fresh turn');
      }
      return available[next++].ports;
    },
    now: () => _now,
  );
}

Future<void> _interruptAndVerifyFreshNextTurn({
  required OfflineVoiceCallSessionStream stream,
  required _EventQueue queue,
  required _FakeTurn interrupted,
  required _FakeTurn next,
  required Future<void> sending,
}) async {
  await stream.sendInterrupt();
  expect(await queue.next(), isA<VoiceCallInterruptedEvent>());
  expect(interrupted.asr.closeCalls, 1);
  expect(interrupted.chat.closeCalls, 1);
  expect(interrupted.tts.closeCalls, 1);
  await sending;
  expect(stream.isConnected, isTrue);
  expect(queue.pending.whereType<VoiceCallSpeechEvent>(), isEmpty);

  next.asr.result = '第二轮语音';
  next.chat.replyText = '第二轮回答';
  await stream.sendUtterance(_wav());
  final transcript = await queue.next() as VoiceCallTranscriptEvent;
  expect(transcript.text, '第二轮语音');
  final speech = await queue.next() as VoiceCallSpeechEvent;
  expect(speech.text, '第二轮回答');
  expect(next.chat.calls.single.history, isEmpty);
  expect(next.asr.closeCalls, 1);
  expect(next.chat.closeCalls, 1);
  expect(next.tts.closeCalls, 1);
  await stream.close(1000, 'test done');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('cached private chat config is reused without consulting controller internals', () {
    final config = _config();
    expect(config.aiId, 'profile-1');
    expect(config.persona, '缓存的本人 AI 人格');
    expect(config.model, 'cached-chat-model');
    expect(
      config.chatCompletionsEndpoint,
      'https://chat.example.test/v1/chat/completions',
    );
    expect(config.apiKey, 'cached-chat-secret');
    expect(config.asr!.model, 'offline-asr-explicit');
    expect(config.tts!.model, 'offline-tts-explicit');
    expect(config.tts!.voice, 'owner-fixed-voice');
    expect(config.doubao, isNull);

    for (final field in [
      'profileId',
      'personaText',
      'model',
      'endpoint',
      'key',
    ]) {
      final missing = _cachedRecord()..[field] = null;
      expect(() => _config(record: missing), throwsFormatException);
    }
    expect(
      () => _config(aiId: 'profile-2'),
      throwsFormatException,
      reason: 'the selected profile must match the cached canonical profileId',
    );
  });

  test('Doubao config remains a separate explicit direct-voice mode', () async {
    final voice = DirectDoubaoVoiceConfig(
      apiKey: 'doubao-key',
      asrEndpoint: 'wss://voice.example/asr',
      asrResourceId: 'asr-resource',
      ttsEndpoint: 'wss://voice.example/tts',
      ttsResourceId: 'tts-resource',
      voice: 'fixed-voice',
      model: 'voice-model',
      format: 'wav',
      sampleRate: 16000,
    );
    final config = OfflineVoiceCallConfig.fromCachedPrivateChat(
      aiId: 'profile-1',
      ownerAccountId: 'acct-1',
      record: _cachedRecord(),
      doubao: voice,
    );
    expect(config.asr, isNull);
    expect(config.tts, isNull);
    expect(config.doubao, same(voice));
    expect(
      () => OfflineVoiceCallConfig.fromCachedPrivateChat(
        aiId: 'profile-1',
        ownerAccountId: 'acct-1',
        record: _cachedRecord(),
        asr: _asrConfig(),
        tts: _ttsConfig(),
        doubao: voice,
      ),
      throwsFormatException,
    );
    final host = OfflineVoiceCallHost(config: config);
    await host.dispose();
  });

  test('local lifecycle and in-process stream run ASR, cached-chat and fixed-voice TTS', () async {
    final first = _FakeTurn();
    final second = _FakeTurn()
      ..asr.result = '我说第二句'
      ..chat.replyText = 'AI 第二句';
    final host = _host(turns: [first, second]);
    addTearDown(host.dispose);

    final created = await host.createCall(
      callId: 'call-offline',
      aiId: 'profile-1',
    );
    expect(created.state, VoiceCallState.active);
    expect(created.peerAccountId, 'acct-1');
    expect(created.answeredAt, _now);

    final stream = host.openStream(created.callId);
    final queue = _EventQueue(stream.events);
    addTearDown(queue.cancel);
    expect(await stream.connect(), isNull);
    final ready = await queue.next() as VoiceCallReadyEvent;
    expect(ready.state, 'active');
    expect(ready.provider, 'direct');
    expect(ready.revision, 'owner-fixed-voice');

    await stream.sendUtterance(_wav());
    final transcript = await queue.next() as VoiceCallTranscriptEvent;
    expect(transcript.role, VoiceCallTranscriptRole.user);
    expect(transcript.text, '我说第一句');
    final speech = await queue.next() as VoiceCallSpeechEvent;
    expect(speech.text, 'AI 第一句');
    expect(speech.bytes, first.tts.bytes);
    expect(speech.mime, 'audio/wav');
    expect(first.asr.calls.single.$2, 'audio/wav');
    expect(first.tts.texts, ['AI 第一句']);
    expect(first.chat.calls.single.endpoint, _config().chatCompletionsEndpoint);
    expect(first.chat.calls.single.model, 'cached-chat-model');
    expect(first.chat.calls.single.apiKey, 'cached-chat-secret');
    expect(first.chat.calls.single.persona, '缓存的本人 AI 人格');
    expect(first.chat.calls.single.text, '我说第一句');
    expect(first.chat.calls.single.history, isEmpty);

    await stream.sendUtterance(_wav());
    expect(await queue.next(), isA<VoiceCallTranscriptEvent>());
    expect(await queue.next(), isA<VoiceCallSpeechEvent>());
    expect(second.chat.calls.single.history, [
      (user: '我说第一句', assistant: 'AI 第一句'),
    ]);
    expect(first.chat.closeCalls, 1);
    expect(second.chat.closeCalls, 1);

    await stream.sendEnd();
    expect((await queue.next() as VoiceCallStateEvent).state, 'ended');
    expect((await host.readCall(created.callId)).state, VoiceCallState.ended);
    expect((await host.endCall(created.callId)).state, VoiceCallState.ended);
    await stream.close(1000, 'test done');
    expect((await queue.next() as VoiceCallStreamClosedEvent).byPeer, isFalse);
  });

  test(
    'interrupt closes an accepted ASR turn and preserves the next turn',
    () async {
      final interrupted = _FakeTurn()..asr.pending = Completer<String>();
      final next = _FakeTurn();
      final host = _host(turns: [interrupted, next]);
      addTearDown(host.dispose);
      await host.createCall(callId: 'call-cancel-asr', aiId: 'profile-1');
      final stream = host.openStream('call-cancel-asr');
      final queue = _EventQueue(stream.events);
      addTearDown(queue.cancel);
      await stream.connect();
      expect(await queue.next(), isA<VoiceCallReadyEvent>());

      final sending = stream.sendUtterance(_wav());
      await interrupted.asr.started.future.timeout(const Duration(seconds: 2));
      await _interruptAndVerifyFreshNextTurn(
        stream: stream,
        queue: queue,
        interrupted: interrupted,
        next: next,
        sending: sending,
      );
    },
  );

  test(
    'interrupt closes an accepted chat turn and preserves the next turn',
    () async {
      final interrupted = _FakeTurn()..chat.pending = Completer<String>();
      final next = _FakeTurn();
      final host = _host(turns: [interrupted, next]);
      addTearDown(host.dispose);
      await host.createCall(callId: 'call-cancel-chat', aiId: 'profile-1');
      final stream = host.openStream('call-cancel-chat');
      final queue = _EventQueue(stream.events);
      addTearDown(queue.cancel);
      await stream.connect();
      expect(await queue.next(), isA<VoiceCallReadyEvent>());

      final sending = stream.sendUtterance(_wav());
      expect(await queue.next(), isA<VoiceCallTranscriptEvent>());
      await interrupted.chat.started.future.timeout(const Duration(seconds: 2));
      await _interruptAndVerifyFreshNextTurn(
        stream: stream,
        queue: queue,
        interrupted: interrupted,
        next: next,
        sending: sending,
      );
      expect(interrupted.tts.texts, isEmpty);
    },
  );

  test(
    'interrupt closes an accepted TTS turn and preserves the next turn',
    () async {
      final interrupted = _FakeTurn()
        ..tts.pending = Completer<DirectVoiceSpeech>();
      final next = _FakeTurn();
      final host = _host(turns: [interrupted, next]);
      addTearDown(host.dispose);
      await host.createCall(callId: 'call-cancel-tts', aiId: 'profile-1');
      final stream = host.openStream('call-cancel-tts');
      final queue = _EventQueue(stream.events);
      addTearDown(queue.cancel);
      await stream.connect();
      expect(await queue.next(), isA<VoiceCallReadyEvent>());

      final sending = stream.sendUtterance(_wav());
      expect(await queue.next(), isA<VoiceCallTranscriptEvent>());
      await interrupted.tts.started.future.timeout(const Duration(seconds: 2));
      await _interruptAndVerifyFreshNextTurn(
        stream: stream,
        queue: queue,
        interrupted: interrupted,
        next: next,
        sending: sending,
      );
    },
  );

  test('end closes the active chat request before reporting ended', () async {
    final active = _FakeTurn()..chat.pending = Completer<String>();
    final host = _host(turns: [active]);
    addTearDown(host.dispose);
    await host.createCall(callId: 'call-end-cancel', aiId: 'profile-1');
    final stream = host.openStream('call-end-cancel');
    final queue = _EventQueue(stream.events);
    addTearDown(queue.cancel);
    await stream.connect();
    expect(await queue.next(), isA<VoiceCallReadyEvent>());

    final sending = stream.sendUtterance(_wav());
    expect(await queue.next(), isA<VoiceCallTranscriptEvent>());
    await active.chat.started.future.timeout(const Duration(seconds: 2));
    await stream.sendEnd();
    expect(active.asr.closeCalls, 1);
    expect(active.chat.closeCalls, 1);
    expect(active.tts.closeCalls, 1);
    await sending;
    expect((await queue.next() as VoiceCallStateEvent).state, 'ended');
    expect(stream.isConnected, isTrue);
    await stream.close(1000, 'test done');
  });

  test('close closes an accepted ASR request and its whole turn', () async {
    final active = _FakeTurn()..asr.pending = Completer<String>();
    final host = _host(turns: [active]);
    addTearDown(host.dispose);
    await host.createCall(callId: 'call-close-cancel', aiId: 'profile-1');
    final stream = host.openStream('call-close-cancel');
    final queue = _EventQueue(stream.events);
    addTearDown(queue.cancel);
    await stream.connect();
    expect(await queue.next(), isA<VoiceCallReadyEvent>());

    final sending = stream.sendUtterance(_wav());
    await active.asr.started.future.timeout(const Duration(seconds: 2));
    await stream.close(1000, 'silent test close');
    expect(active.asr.closeCalls, 1);
    expect(active.chat.closeCalls, 1);
    expect(active.tts.closeCalls, 1);
    await sending;
    expect(stream.status, VoiceCallStreamStatus.closed);
  });

  test(
    'owner-scoped host rejects another AI and unknown local calls',
    () async {
      final turn = _FakeTurn();
      final host = _host(turns: [turn]);
      addTearDown(host.dispose);
      await expectLater(
        host.createCall(callId: 'call-wrong-ai', aiId: 'ai-2'),
        throwsArgumentError,
      );
      expect(() => host.openStream('call-unknown'), throwsStateError);
      expect(turn.asr.calls, isEmpty);
    },
  );

  test(
    'local control and unavailable vision never leave the process',
    () async {
      final host = _host();
      addTearDown(host.dispose);
      await host.createCall(callId: 'call-control', aiId: 'profile-1');
      final stream = host.openStream('call-control');
      final queue = _EventQueue(stream.events);
      addTearDown(queue.cancel);
      await stream.connect();
      await queue.next();

      await stream.sendAnswer();
      expect(
        (await host.answerCall('call-control')).state,
        VoiceCallState.active,
      );
      await stream.sendPing();
      expect(await queue.next(), isA<VoiceCallPongEvent>());
      await stream.sendControl('ping', const {});
      expect(await queue.next(), isA<VoiceCallPongEvent>());
      await stream.sendVision(Uint8List.fromList([1]), longEdge: 1);
      final unavailable = await queue.next() as VoiceCallVisionEvent;
      expect(unavailable.enabled, isFalse);
      expect(unavailable.evidence, 'unavailable');
      await stream.sendVisionDisabled();
      expect(await queue.next(), isA<VoiceCallVisionEvent>());
      final interruption = await host.interruptCall('call-control');
      expect(interruption.llmCancelled, isTrue);
      expect(interruption.ttsQueueEmpty, isTrue);
      expect(interruption.playbackStopped, isFalse);
      expect(await queue.next(), isA<VoiceCallInterruptedEvent>());
      expect(
        () => stream.sendControl('not-a-frame', const {}),
        throwsArgumentError,
      );
      await stream.close(1000, 'test done');
    },
  );

  testWidgets(
    'VoiceCallScreen consumes the local host with silent fake media',
    (tester) async {
      final turn = _FakeTurn();
      final host = _host(turns: [turn]);
      final media = _FakeMedia();
      // Match the existing VoiceCallScreen tests: a tall viewport prevents the
      // long ListView from lazily omitting the below-the-fold end button.
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1800);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: VoiceCallScreen(
            conversationId: 'conv-private',
            aiId: 'profile-1',
            host: host,
            media: media,
            callIdFactory: () => 'call-widget',
            now: () => _now,
            // No playSpeech callback: this test cannot emit audible audio.
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('voice-call-start')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const Key('voice-call-timer')), findsOneWidget);
      expect(media.startCalls, 1);

      media.emit(_wav());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('我说第一句'), findsOneWidget);
      expect(find.text('AI 第一句'), findsOneWidget);
      expect(turn.tts.texts, ['AI 第一句']);
      expect(find.textContaining('只显示字幕'), findsOneWidget);

      await tester.tap(find.byKey(const Key('voice-call-end')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const Key('voice-call-ended')), findsOneWidget);
      expect((await host.readCall('call-widget')).state, VoiceCallState.ended);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await media.dispose();
      await host.dispose();
    },
  );
}

class _FakeMedia implements VoiceCallMediaPlatform {
  final controller = StreamController<Uint8List>.broadcast();
  int startCalls = 0;
  int stopCalls = 0;

  @override
  Stream<Uint8List> get utterances => controller.stream;

  @override
  Future<VoiceCaptureStart> startCapture() async {
    startCalls++;
    return VoiceCaptureStart.started;
  }

  @override
  Future<void> stopCapture() async {
    stopCalls++;
  }

  @override
  Future<VisionFrameCapture> captureVisionFrame() async =>
      const VisionFrameUnavailable('offline_vision_not_configured');

  @override
  Future<void> dispose() => controller.close();

  void emit(Uint8List bytes) => controller.add(bytes);
}
