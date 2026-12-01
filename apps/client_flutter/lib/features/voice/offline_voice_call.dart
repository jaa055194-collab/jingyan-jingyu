import 'dart:async';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../net/android_private_model_api.dart';
import '../../net/direct_doubao_voice_api.dart';
import '../../net/direct_voice_api.dart';
import '../../net/voice_call_media_api.dart';
import '../../net/voice_call_stream.dart';

/// Cancellation-aware direct chat port. Every turn receives a fresh model;
/// the default adapter owns a fresh [AndroidPrivateModelApi].
abstract interface class OfflineVoiceChatModel {
  Future<String> reply({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  });
  void close();
}

class _OfflineAndroidChatModel implements OfflineVoiceChatModel {
  final _delegate = AndroidPrivateModelApi();

  @override
  Future<String> reply({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) => _delegate.reply(
    endpoint: endpoint,
    model: model,
    apiKey: apiKey,
    persona: persona,
    text: text,
    history: history,
  );

  @override
  void close() => _delegate.close();
}

/// All external work accepted for one utterance. Closing this real boundary
/// closes ASR, chat and TTS rather than merely suppressing their eventual events.
/// The same DirectVoiceApi may be both speech ports; it is closed only once.
class OfflineVoiceTurnPorts {
  OfflineVoiceTurnPorts({
    required this.speechToText,
    required this.textToSpeech,
    required this.chat,
  });

  final DirectSpeechToText speechToText;
  final DirectTextToSpeech textToSpeech;
  final OfflineVoiceChatModel chat;
  bool _closed = false;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    chat.close();
    await speechToText.close();
    if (!identical(speechToText, textToSpeech)) {
      await textToSpeech.close();
    }
  }
}

/// Integration boundary for the already-unlocked, owner-scoped private-chat
/// vault record. This deliberately accepts the record map instead of importing
/// or inspecting AndroidPrivateAiChatController internals.
///
/// [aiId] is the expected canonical AI **profile** ID, never the AI account ID.
/// The cached `profileId` is required, parsed as [AiId], matched exactly, and
/// then used throughout the resulting config.
///
/// Only the cached profile/persona, model, canonical chat-completions endpoint
/// and key are reused. ASR/TTS endpoints, credentials, models, fixed voice and
/// formats must be supplied independently and explicitly. No vault read or host
/// request is performed by this object.
class OfflineVoiceCallConfig {
  factory OfflineVoiceCallConfig.fromCachedPrivateChat({
    required String aiId,
    required String ownerAccountId,
    required Map<String, Object?> record,
    DirectAsrConfig? asr,
    DirectTtsConfig? tts,
    DirectDoubaoVoiceConfig? doubao,
  }) {
    const invalid = FormatException('Offline voice config is incomplete');
    final profile = record['profileId'];
    final persona = record['personaText'];
    final model = record['model'];
    final endpoint = record['endpoint'];
    final key = record['key'];
    if (record['version'] != 1 ||
        profile is! String ||
        persona is! String ||
        persona.trim().isEmpty ||
        model is! String ||
        model.trim().isEmpty ||
        model.length > 256 ||
        endpoint is! String ||
        key is! String ||
        key.isEmpty ||
        key.length > 4096 ||
        key.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e)) {
      throw invalid;
    }
    try {
      final expectedProfile = AiId.parse(aiId).value;
      final cachedProfile = AiId.parse(profile).value;
      if (cachedProfile != expectedProfile) throw invalid;
      validateId(ownerAccountId, kind: 'account');
      if (AndroidPrivateModelApi.parseEndpoint(endpoint).toString() !=
              endpoint ||
          endpoint.contains(key) ||
          model.contains(key)) {
        throw invalid;
      }
    } on FormatException {
      throw invalid;
    }
    final hasOpenAi = asr != null || tts != null;
    if (hasOpenAi
        ? asr == null || tts == null || doubao != null
        : doubao == null) {
      throw invalid;
    }
    return OfflineVoiceCallConfig._(
      aiId: profile,
      ownerAccountId: ownerAccountId,
      persona: persona,
      model: model,
      chatCompletionsEndpoint: endpoint,
      apiKey: key,
      asr: asr,
      tts: tts,
      doubao: doubao,
    );
  }

  const OfflineVoiceCallConfig._({
    required this.aiId,
    required this.ownerAccountId,
    required this.persona,
    required this.model,
    required this.chatCompletionsEndpoint,
    required this.apiKey,
    this.asr,
    this.tts,
    this.doubao,
  });

  final String aiId;
  final String ownerAccountId;
  final String persona;
  final String model;
  final String chatCompletionsEndpoint;
  final String apiKey;
  final DirectAsrConfig? asr;
  final DirectTtsConfig? tts;
  final DirectDoubaoVoiceConfig? doubao;
}

/// A VoiceCallHost with an entirely local lifecycle. Calls start active because
/// the owner explicitly started a conversation with their own AI; there is no
/// remote peer to ring. Direct providers are reached only through the injected
/// ASR/TTS/chat ports (or their direct default implementations).
///
/// The host never writes the private-chat vault, ordinary message history, call
/// summaries or audio to disk. Voice turns are bounded in-memory context only.
class OfflineVoiceCallHost implements VoiceCallHost {
  factory OfflineVoiceCallHost({
    required OfflineVoiceCallConfig config,
    OfflineVoiceTurnPorts Function()? createTurn,
    DateTime Function()? now,
  }) {
    return OfflineVoiceCallHost._(
      config,
      createTurn ??
          () {
            // A turn-scoped DirectVoiceApi and AndroidPrivateModelApi make
            // interrupt/end/close cancellation real without poisoning the next
            // turn. Neither instance is shared with another utterance.
            final doubao = config.doubao;
            if (doubao != null) {
              final voice = DirectDoubaoVoiceApi(config: doubao);
              return OfflineVoiceTurnPorts(
                speechToText: voice,
                textToSpeech: voice,
                chat: _OfflineAndroidChatModel(),
              );
            }
            final voice = DirectVoiceApi(asr: config.asr!, tts: config.tts!);
            return OfflineVoiceTurnPorts(
              speechToText: voice,
              textToSpeech: voice,
              chat: _OfflineAndroidChatModel(),
            );
          },
      now ?? DateTime.now,
    );
  }

  OfflineVoiceCallHost._(this.config, this._createTurn, this._now);

  final OfflineVoiceCallConfig config;
  final OfflineVoiceTurnPorts Function() _createTurn;
  final DateTime Function() _now;
  final _calls = <String, _OfflineCall>{};
  bool _disposed = false;

  @override
  Future<VoiceCallSnapshot> createCall({
    required String callId,
    required String aiId,
  }) async {
    _requireOpen();
    final id = validateId(callId, kind: 'call');
    final requestedAi = AiId.parse(aiId).value;
    if (requestedAi != config.aiId) {
      throw ArgumentError('offline call is scoped to the selected own AI');
    }
    final existing = _calls[id];
    if (existing != null) return existing.snapshot();
    final started = _now().toUtc();
    final call = _OfflineCall(
      callId: id,
      aiId: config.aiId,
      ownerAccountId: config.ownerAccountId,
      startedAt: started,
      answeredAt: started,
    );
    _calls[id] = call;
    return call.snapshot();
  }

  @override
  Future<VoiceCallSnapshot> readCall(String callId) async {
    _requireOpen();
    return _call(callId).snapshot();
  }

  @override
  Future<VoiceCallSnapshot> answerCall(String callId) async {
    _requireOpen();
    final call = _call(callId);
    if (call.state != VoiceCallState.active) {
      throw StateError('offline call is already ended');
    }
    return call.snapshot();
  }

  @override
  Future<VoiceCallSnapshot> endCall(String callId) async {
    _requireOpen();
    final call = _call(callId);
    if (call.state != VoiceCallState.ended) {
      call.state = VoiceCallState.ended;
      call.endedAt = _now().toUtc();
      await call.stream?._hostEnded();
    }
    return call.snapshot();
  }

  @override
  Future<VoiceCallInterruption> interruptCall(String callId) async {
    _requireOpen();
    final call = _call(callId);
    final stream = call.stream;
    final interrupted =
        call.state == VoiceCallState.active &&
        stream != null &&
        stream.isConnected;
    if (interrupted) await stream.sendInterrupt();
    return VoiceCallInterruption(
      llmCancelled: interrupted,
      ttsQueueEmpty: interrupted,
      // VoiceCallScreen owns and stops the actual player. This host must not
      // claim that it stopped playback itself.
      playbackStopped: false,
      truncated: interrupted,
      marker: '中途被打断',
    );
  }

  @override
  OfflineVoiceCallSessionStream openStream(String callId) {
    _requireOpen();
    final call = _call(callId);
    final existing = call.stream;
    if (existing != null && existing.status != VoiceCallStreamStatus.closed) {
      throw StateError('offline call stream is already open');
    }
    final stream = OfflineVoiceCallSessionStream._(this, call);
    call.stream = stream;
    return stream;
  }

  _OfflineCall _call(String callId) {
    final id = validateId(callId, kind: 'call');
    final call = _calls[id];
    if (call == null) throw StateError('unknown offline call');
    return call;
  }

  void _requireOpen() {
    if (_disposed) throw StateError('offline voice host is disposed');
  }

  /// The integration owner, not VoiceCallScreen, owns this host and calls
  /// dispose when the owner/AI vault scope changes or the route is removed.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final call in _calls.values) {
      await call.stream?.close(1000, 'offline host disposed');
    }
  }
}

class _OfflineCall {
  _OfflineCall({
    required this.callId,
    required this.aiId,
    required this.ownerAccountId,
    required this.startedAt,
    required this.answeredAt,
  });

  final String callId;
  final String aiId;
  final String ownerAccountId;
  final DateTime startedAt;
  final DateTime answeredAt;
  DateTime? endedAt;
  VoiceCallState state = VoiceCallState.active;
  OfflineVoiceCallSessionStream? stream;

  VoiceCallSnapshot snapshot() => VoiceCallSnapshot.fromJson({
    'callId': callId,
    'aiId': aiId,
    'peerAccountId': ownerAccountId,
    'state': state.name,
    'startedAt': startedAt.toIso8601String(),
    'answeredAt': answeredAt.toIso8601String(),
    if (endedAt != null) 'endedAt': endedAt!.toIso8601String(),
  });
}

/// In-process implementation of the existing VoiceCallScreen stream contract.
/// No socket, WebSocket, HostConnection, REST endpoint or host token exists in
/// this class. Utterances are serialized ASR -> direct chat -> fixed-voice TTS;
/// interruption/end/close actively close accepted per-turn requests and also
/// invalidate late asynchronous results.
class OfflineVoiceCallSessionStream implements VoiceCallSessionStream {
  OfflineVoiceCallSessionStream._(this._host, this._call);

  final OfflineVoiceCallHost _host;
  final _OfflineCall _call;
  final _controller = StreamController<VoiceCallStreamEvent>();
  final _history = <({String user, String assistant})>[];
  VoiceCallStreamStatus _status = VoiceCallStreamStatus.idle;
  Future<void> _turnChain = Future<void>.value();
  OfflineVoiceTurnPorts? _activeTurn;
  bool _closed = false;
  int _generation = 0;
  int _seq = 0;

  @override
  Stream<VoiceCallStreamEvent> get events => _controller.stream;

  @override
  VoiceCallStreamStatus get status => _status;

  @override
  bool get isConnected =>
      !_closed && _status == VoiceCallStreamStatus.connected;

  @override
  Future<VoiceCallStreamFailure?> connect() async {
    if (_status != VoiceCallStreamStatus.idle) {
      throw StateError('offline stream can only connect once');
    }
    _status = VoiceCallStreamStatus.connecting;
    if (_host._disposed) {
      _status = VoiceCallStreamStatus.failed;
      _closed = true;
      return const VoiceCallStreamFailure(
        VoiceCallStreamFailureKind.unavailable,
        '本机语音会话已释放；不会自动重试。',
      );
    }
    _status = VoiceCallStreamStatus.connected;
    _emit(
      VoiceCallReadyEvent(
        null,
        callId: _call.callId,
        conversationId: null,
        aiId: _call.aiId,
        state: _call.state.name,
        provider: 'direct',
        revision: _host.config.doubao?.voice ?? _host.config.tts!.voice,
      ),
    );
    return null;
  }

  @override
  Future<void> sendControl(String type, Map<String, Object?> payload) {
    if (payload.isNotEmpty && type != VoiceClientFrameType.callVision) {
      throw ArgumentError('offline control payload is not supported');
    }
    return switch (type) {
      VoiceClientFrameType.callAnswer => sendAnswer(),
      VoiceClientFrameType.callEnd => sendEnd(),
      VoiceClientFrameType.callInterrupt => sendInterrupt(),
      VoiceClientFrameType.ping => sendPing(),
      VoiceClientFrameType.callVision when payload['enabled'] == false =>
        sendVisionDisabled(),
      _ => throw ArgumentError('offline control frame is not supported'),
    };
  }

  @override
  Future<void> sendAnswer() async {
    _requireActive();
    await _host.answerCall(_call.callId);
  }

  @override
  Future<void> sendEnd() async {
    _requireConnected();
    await _host.endCall(_call.callId);
  }

  @override
  Future<void> sendInterrupt() async {
    _requireActive();
    _generation++;
    await _closeActiveTurn();
    _emit(VoiceCallInterruptedEvent(null, seq: ++_seq, marker: '中途被打断'));
  }

  @override
  Future<void> sendPing() async {
    _requireConnected();
    _emit(const VoiceCallPongEvent(null));
  }

  @override
  Future<void> sendUtterance(Uint8List bytes, {String? mime}) {
    _requireActive();
    final actualMime = mime ?? 'audio/wav';
    if (bytes.isEmpty ||
        bytes.length > maxVoiceUtteranceBytes ||
        !voiceUtteranceMimeTypes.contains(actualMime) ||
        ((actualMime == 'audio/wav' || actualMime == 'audio/x-wav') &&
            !_looksLikeWav(bytes))) {
      throw ArgumentError('offline utterance is invalid');
    }
    final generation = _generation;
    final operation = _turnChain.then(
      (_) => _runUtterance(bytes, actualMime, generation),
    );
    _turnChain = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> _runUtterance(
    Uint8List bytes,
    String mime,
    int generation,
  ) async {
    if (!_canProcess(generation)) return;
    final turn = _host._createTurn();
    _activeTurn = turn;
    try {
      final rawTranscript = await turn.speechToText.transcribe(
        bytes,
        mime: mime,
      );
      if (!_canProcess(generation)) return;
      final transcript = rawTranscript.trim();
      if (transcript.isEmpty || transcript.length > maxVoiceTranscriptChars) {
        throw const FormatException('empty or oversized transcript');
      }
      _emit(
        VoiceCallTranscriptEvent(
          null,
          role: VoiceCallTranscriptRole.user,
          text: transcript,
          seq: ++_seq,
        ),
      );
      final rawReply = await turn.chat.reply(
        endpoint: _host.config.chatCompletionsEndpoint,
        model: _host.config.model,
        apiKey: _host.config.apiKey,
        persona: _host.config.persona,
        text: transcript,
        history: List<({String user, String assistant})>.unmodifiable(_history),
      );
      if (!_canProcess(generation)) return;
      final reply = rawReply.trim();
      if (reply.isEmpty || reply.length > maxVoiceTranscriptChars) {
        throw const FormatException('empty or oversized reply');
      }
      final speech = await turn.textToSpeech.synthesize(reply);
      if (!_canProcess(generation)) return;
      if (speech.bytes.isEmpty ||
          speech.bytes.length > maxVoiceUtteranceBytes ||
          speech.mime.trim().isEmpty) {
        throw const FormatException('invalid synthesized speech');
      }
      _history.add((user: transcript, assistant: reply));
      if (_history.length > 16) _history.removeAt(0);
      _emit(
        VoiceCallSpeechEvent(
          null,
          seq: ++_seq,
          mime: speech.mime,
          // The direct response has no trustworthy duration metadata; zero is
          // explicitly unknown, not an invented measurement.
          durationMs: 0,
          text: reply,
          mouth: const <double>[],
          bytes: speech.bytes,
        ),
      );
    } on DirectVoiceException catch (error) {
      _turnError(generation, 'direct_${error.kind.name}');
    } on AndroidPrivateModelException catch (error) {
      _turnError(generation, 'direct_chat_${error.kind.name}');
    } on Object {
      _turnError(generation, 'direct_unknown');
    } finally {
      if (identical(_activeTurn, turn)) _activeTurn = null;
      await turn.close();
    }
  }

  void _turnError(int generation, String code) {
    if (!_canProcess(generation)) return;
    _emit(VoiceCallErrorEvent(null, code: code));
  }

  @override
  Future<void> sendVision(
    Uint8List bytes, {
    String? mime,
    required int longEdge,
  }) async {
    _requireActive();
    _unavailableVision();
  }

  @override
  Future<void> sendVisionDisabled() async {
    _requireActive();
    _unavailableVision();
  }

  void _unavailableVision() {
    _emit(
      const VoiceCallVisionEvent(
        null,
        enabled: false,
        summary: null,
        evidence: 'unavailable',
      ),
    );
  }

  Future<void> _closeActiveTurn() async {
    final turn = _activeTurn;
    if (turn != null) await turn.close();
  }

  bool _canProcess(int generation) =>
      generation == _generation &&
      isConnected &&
      _call.state == VoiceCallState.active &&
      !_host._disposed;

  void _requireConnected() {
    if (!isConnected) throw StateError('offline stream is not connected');
  }

  void _requireActive() {
    _requireConnected();
    if (_call.state != VoiceCallState.active) {
      throw StateError('offline call is not active');
    }
  }

  Future<void> _hostEnded() async {
    _generation++;
    await _closeActiveTurn();
    if (!_closed) _emit(VoiceCallStateEvent(null, state: 'ended'));
  }

  void _emit(VoiceCallStreamEvent event) {
    if (!_closed && !_controller.isClosed) _controller.add(event);
  }

  @override
  Future<void> close(int code, String reason) async {
    if (_closed) return;
    _closed = true;
    _generation++;
    _status = VoiceCallStreamStatus.closed;
    await _closeActiveTurn();
    if (!_controller.isClosed) {
      _controller.add(
        VoiceCallStreamClosedEvent(
          code: code,
          reason: reason,
          byPeer: false,
          protocolError: false,
        ),
      );
      // A single-subscription controller without a listener does not complete
      // its close future. Signal closure without blocking screen disposal.
      _controller.close().ignore();
    }
  }

  static bool _looksLikeWav(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;
}
