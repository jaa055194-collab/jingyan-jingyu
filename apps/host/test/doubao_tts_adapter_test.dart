import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/voice/doubao_tts_adapter.dart';
import 'package:jingyu_host/src/voice/doubao_voice_config.dart';
import 'package:jingyu_host/src/voice/doubao_ws_protocol.dart';
import 'package:jingyu_host/src/voice/voice_gateway.dart';
import 'package:jingyu_host/src/voice/voice_profiles.dart';
import 'package:test/test.dart';

Uint8List _i32(int value) {
  final data = ByteData(4)..setInt32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _u32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

/// 独立构造的服务端帧：`WithEvent` + event + session_id + payload。
Uint8List _serverEvent(
  int eventType, {
  String sessionId = '',
  Map<String, Object?> payload = const {},
}) {
  final body = utf8.encode(jsonEncode(payload));
  final sid = utf8.encode(sessionId);
  final buffer = BytesBuilder()
    ..addByte(0x11)
    ..addByte((DoubaoMessageType.fullServerResponse << 4) | 0x4)
    ..addByte(0x10)
    ..addByte(0)
    ..add(_i32(eventType))
    ..add(_u32(sid.length))
    ..add(sid)
    ..add(_u32(body.length))
    ..add(body);
  return buffer.takeBytes();
}

/// 服务端音频帧：WithEvent + TTSResponse + session_id + 音频 payload。
Uint8List _serverAudio(List<int> audio, {String sessionId = 'session-1'}) {
  final sid = utf8.encode(sessionId);
  final buffer = BytesBuilder()
    ..addByte(0x11)
    ..addByte((DoubaoMessageType.audioOnlyServer << 4) | 0x4)
    ..addByte(0x10)
    ..addByte(0)
    ..add(_i32(DoubaoEventType.ttsResponse))
    ..add(_u32(sid.length))
    ..add(sid)
    ..add(_u32(audio.length))
    ..add(audio);
  return buffer.takeBytes();
}

class _Recv {
  _Recv(this.headers, this.frame);
  final Map<String, String> headers;
  final DoubaoFrame frame;
}

class _FakeDoubaoServer {
  late HttpServer server;
  final List<_Recv> received = <_Recv>[];
  final List<Map<String, String>> handshakes = <Map<String, String>>[];
  int connections = 0;
  int? failSessionEvent;
  List<int> audioResponse = const [1, 2, 3, 4];
  final Map<int, Completer<void>> _eventWaiters = <int, Completer<void>>{};
  final Set<int> _seenEvents = <int>{};

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final headers = <String, String>{};
      request.headers.forEach(
        (name, values) => headers[name.toLowerCase()] = values.join(','),
      );
      final socket = await WebSocketTransformer.upgrade(request);
      connections++;
      handshakes.add(headers);
      socket.listen((data) {
        if (data is! List<int>) return;
        final frame = DoubaoBinaryProtocol.decodeFrame(
          Uint8List.fromList(data),
        );
        received.add(_Recv(headers, frame));
        final event = frame.event;
        if (event != null) {
          _seenEvents.add(event);
          _eventWaiters.remove(event)?.complete();
        }
        switch (event) {
          case DoubaoEventType.startConnection:
            socket.add(
              _serverEvent(
                DoubaoEventType.connectionStarted,
                payload: const {},
              ),
            );
          case DoubaoEventType.startSession:
            final failed = failSessionEvent;
            socket.add(
              _serverEvent(
                failed ?? DoubaoEventType.sessionStarted,
                sessionId: frame.sessionId ?? '',
                payload: const {},
              ),
            );
          case DoubaoEventType.taskRequest:
            socket.add(
              _serverEvent(
                DoubaoEventType.ttsSentenceStart,
                sessionId: frame.sessionId ?? '',
                payload: const {},
              ),
            );
            socket.add(
              _serverAudio(audioResponse, sessionId: frame.sessionId ?? ''),
            );
            socket.add(
              _serverEvent(
                DoubaoEventType.ttsSentenceEnd,
                sessionId: frame.sessionId ?? '',
                payload: const {},
              ),
            );
            socket.add(
              _serverEvent(
                DoubaoEventType.sessionFinished,
                sessionId: frame.sessionId ?? '',
                payload: const {
                  'usage': {'text_words': 4},
                },
              ),
            );
          case DoubaoEventType.finishConnection:
            socket.add(
              _serverEvent(
                DoubaoEventType.connectionFinished,
                payload: const {},
              ),
            );
        }
      });
    });
  }

  String get endpoint => 'ws://127.0.0.1:${server.port}/api/v3/tts/bidirection';

  Future<void> waitForEvent(
    int eventType, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_seenEvents.contains(eventType)) return;
    final waiter = _eventWaiters.putIfAbsent(eventType, Completer<void>.new);
    if (_seenEvents.contains(eventType)) {
      _eventWaiters.remove(eventType)?.complete();
      return;
    }
    try {
      await waiter.future.timeout(timeout);
    } finally {
      if (waiter.isCompleted) _eventWaiters.remove(eventType);
    }
  }

  Future<void> close() => server.close(force: true);
}

DoubaoVoiceVendorConfig _config(
  _FakeDoubaoServer server, {
  String apiKey = 'local-secret-token',
  String ttsResourceId = 'seed-tts-2.0',
  String defaultSpeaker = 'speaker-1',
}) => DoubaoVoiceVendorConfig(
  apiKey: apiKey,
  ttsResourceId: ttsResourceId,
  ttsEndpoint: server.endpoint,
  defaultSpeaker: defaultSpeaker,
);

void main() {
  late _FakeDoubaoServer server;

  setUp(() async {
    server = _FakeDoubaoServer();
    await server.start();
  });
  tearDown(() => server.close());

  test('official v3 frame layout: WithEvent, event, session id, payload', () {
    final start = DoubaoBinaryProtocol.encodeEvent(
      event: DoubaoEventType.startConnection,
      payload: const {},
    );
    expect(start[0], 0x11); // version 1, header 1 word
    expect(start[1] >> 4, DoubaoMessageType.fullClientRequest);
    expect(start[1] & 0x0F, 0x4); // WithEvent（官方协议，不是 0x1）
    expect(start[2] >> 4, 0x1); // JSON, no compression
    final startView = ByteData.sublistView(start);
    var offset = 4;
    expect(startView.getInt32(offset), DoubaoEventType.startConnection);
    offset += 4;
    // 连接事件没有 session id 字段，直接是 payload 长度。
    expect(startView.getUint32(offset), 2);
    offset += 4;
    expect(utf8.decode(start.sublist(offset, offset + 2)), '{}');

    final session = DoubaoBinaryProtocol.encodeEvent(
      event: DoubaoEventType.startSession,
      sessionId: 'sid-1',
      payload: const {'req_params': <String, Object?>{}},
    );
    final sessionView = ByteData.sublistView(session);
    var sessionOffset = 4;
    expect(sessionView.getInt32(sessionOffset), DoubaoEventType.startSession);
    sessionOffset += 4;
    expect(sessionView.getUint32(sessionOffset), 5);
    sessionOffset += 4;
    expect(session[sessionOffset], 0x73); // 's'
    final decoded = DoubaoBinaryProtocol.decodeFrame(start);
    expect(decoded.event, DoubaoEventType.startConnection);
    expect(decoded.hasEvent, isTrue);
  });

  test('audio-only frames carry sequence and last flag', () {
    final first = DoubaoBinaryProtocol.encodeAudio(
      payload: Uint8List.fromList(const [9, 8, 7]),
      sequence: 1,
      compressed: true,
    );
    expect(first[1] >> 4, DoubaoMessageType.audioOnlyRequest);
    expect(first[1] & 0x0F, DoubaoMessageFlags.positiveSequence);
    expect(first[2] & 0x0F, 1); // gzip
    final view = ByteData.sublistView(first);
    expect(view.getInt32(4), 1);
    final last = DoubaoBinaryProtocol.encodeAudio(
      payload: Uint8List.fromList(const [1]),
      sequence: 3,
      last: true,
      compressed: false,
    );
    expect(last[1] & 0x0F, DoubaoMessageFlags.negativeSequence);
    expect(ByteData.sublistView(last).getInt32(4), -3);
  });

  test('completes streaming handshake, events and returns real audio bytes',
      () async {
    final adapter = DoubaoWebSocketTtsAdapter(config: _config(server));
    final result = await adapter.synthesize(
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      text: '你好世界',
      params: const {'format': 'mp3', 'sample_rate': 16000, 'speech_rate': 20},
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(result.value.ref, startsWith('doubao-tts:'));
    expect(result.value.audio, isNotNull);
    expect(result.value.audio, orderedEquals([1, 2, 3, 4]));
    expect(result.value.mimeType, 'audio/mpeg');
    expect(adapter.vendorKey, isEmpty);

    final handshake = server.handshakes.single;
    expect(handshake['x-api-key'], 'local-secret-token');
    expect(handshake['x-api-resource-id'], 'seed-tts-2.0');
    expect(handshake['x-api-connect-id'], isNotEmpty);
    expect(handshake['x-control-require-usage-tokens-return'], '*');
    expect(handshake.containsKey('x-api-app-id'), isFalse);

    await server.waitForEvent(DoubaoEventType.finishConnection);
    final events = server.received
        .map((r) => r.frame.event)
        .whereType<int>()
        .toList();
    expect(
      events,
      containsAllInOrder([
        DoubaoEventType.startConnection,
        DoubaoEventType.startSession,
        DoubaoEventType.taskRequest,
        DoubaoEventType.finishSession,
        DoubaoEventType.finishConnection,
      ]),
    );
    final startSession = server.received
        .firstWhere((r) => r.frame.event == DoubaoEventType.startSession)
        .frame
        .payloadJson();
    final req = startSession['req_params']! as Map;
    expect(req['speaker'], 'speaker-1');
    expect(req['model'], 'seed-tts-2.0-standard');
    final audioParams = req['audio_params']! as Map;
    expect(audioParams['format'], 'mp3');
    expect(audioParams['sample_rate'], 16000);
    expect(audioParams['speech_rate'], 20);
    final task = server.received
        .firstWhere((r) => r.frame.event == DoubaoEventType.taskRequest)
        .frame
        .payloadJson();
    expect(((task['req_params']! as Map)['text']), '你好世界');
  });

  test('wav output produces audio/wav and parsed duration', () async {
    server.audioResponse = const [
      0x52, 0x49, 0x46, 0x46, // RIFF
      0x24, 0x00, 0x00, 0x00, // size
      0x57, 0x41, 0x56, 0x45, // WAVE
      0x66, 0x6d, 0x74, 0x20, // fmt
      16, 0, 0, 0, // fmt size
      1, 0, // PCM
      1, 0, // mono
      0x80, 0x3e, 0, 0, // 16000
      0x80, 0x3e, 0, 0, // byte rate
      2, 0, // block align
      16, 0, // bits
      0x64, 0x61, 0x74, 0x61, // data
      8, 0, 0, 0, // data size
      0, 0, // sample
      0xff, 0x7f, // sample
      0, 0, // sample
      0xff, 0x7f, // sample
    ];
    final adapter = DoubaoWebSocketTtsAdapter(config: _config(server));
    final result = await adapter.synthesize(
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      text: '你好',
      params: const {'format': 'wav', 'sample_rate': 16000},
    );
    expect(result.isOk, isTrue);
    expect(result.value.mimeType, 'audio/wav');
    expect(result.value.duration.inMilliseconds, closeTo(1, 1));
  });

  test('audio accumulation is bounded and fails before unbounded growth',
      () async {
    server.audioResponse = List<int>.filled(64, 7);
    final adapter = DoubaoWebSocketTtsAdapter(
      config: _config(server),
      maxAudioBytes: 16,
    );
    final result = await adapter.synthesize(
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      text: '你好',
      params: const {},
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.failureOrNull?.message, contains('音频过大'));
  });

  test('session failure maps to safe modelUnavailable without leaking token',
      () async {
    server.failSessionEvent = DoubaoEventType.sessionFailed;
    final adapter = DoubaoWebSocketTtsAdapter(
      config: _config(server, apiKey: 'top-secret-token'),
    );
    final result = await adapter.synthesize(
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      text: 'hi',
      params: const {},
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(result.toString().contains('top-secret-token'), isFalse);
    expect(
      result.failureOrNull!.details.toString().contains('top-secret-token'),
      isFalse,
    );
    expect(
      jsonEncode(server.handshakes).contains('top-secret-token'),
      isTrue,
      reason: '握手在传输中携带 key，但应用错误/日志绝不出现',
    );
  });

  test('unreachable endpoint maps to modelUnavailable', () async {
    final adapter = DoubaoWebSocketTtsAdapter(
      config: const DoubaoVoiceVendorConfig(
        apiKey: 'k',
        ttsEndpoint: 'ws://127.0.0.1:1/api/v3/tts/bidirection',
        defaultSpeaker: 'speaker-1',
      ),
      timeout: const Duration(seconds: 2),
    );
    final result = await adapter.synthesize(
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      text: 'hi',
      params: const {},
    );
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
  });

  test('missing api key or speaker fails closed without connecting', () async {
    for (final config in [
      _config(server, apiKey: ''),
      _config(server, defaultSpeaker: ''),
    ]) {
      final adapter = DoubaoWebSocketTtsAdapter(config: config);
      final result = await adapter.synthesize(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        text: 'hi',
        params: const {},
      );
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    }
    expect(server.connections, 0);
  });

  test('gateway speaks with bound voice and degrades keeping voice_id', () async {
    final clock = FakeClock(DateTime.utc(2026, 1, 1));
    final profiles = InMemoryVoiceProfiles(clock: clock);
    await profiles.create(
      ai: AiId.parse('ai1'),
      provider: 'doubao',
      model: 'seed-tts-2.0-standard',
      voiceId: 'speaker-1',
      consentRef: 'consent-1',
      grantedBy: 'owner',
    );
    final okGateway = VoiceGateway(
      profiles: profiles,
      tts: DoubaoWebSocketTtsAdapter(config: _config(server)),
      asr: FakeAsrAdapter(),
      clock: clock,
    );
    final spoken = await okGateway.speak(ai: AiId.parse('ai1'), text: '你好');
    expect(spoken.value.spoken, isTrue);
    expect(spoken.value.hasPlayableAudio, isTrue);
    expect(spoken.value.voiceId, 'speaker-1');
    expect(spoken.value.provider, 'doubao');

    server.failSessionEvent = DoubaoEventType.sessionFailed;
    final failGateway = VoiceGateway(
      profiles: profiles,
      tts: DoubaoWebSocketTtsAdapter(config: _config(server)),
      asr: FakeAsrAdapter(),
      clock: clock,
    );
    final degraded = await failGateway.speak(
      ai: AiId.parse('ai1'),
      text: '你好',
    );
    expect(degraded.isOk, isTrue);
    expect(degraded.value.spoken, isFalse);
    expect(degraded.value.degraded, isTrue);
    expect(degraded.value.voiceId, 'speaker-1');
    expect(degraded.value.provider, 'doubao');
    expect(
      (await profiles.get(ai: AiId.parse('ai1'))).value.voiceId,
      'speaker-1',
    );
  });

  test('gateway lazily binds the configured default voice once', () async {
    final clock = FakeClock(DateTime.utc(2026, 1, 1));
    final profiles = InMemoryVoiceProfiles(clock: clock);
    final gateway = VoiceGateway(
      profiles: profiles,
      tts: DoubaoWebSocketTtsAdapter(config: _config(server)),
      asr: FakeAsrAdapter(),
      clock: clock,
      defaultBinding: const VoiceProfileDefaults(
        provider: 'doubao',
        model: 'seed-tts-2.0-standard',
        voiceId: 'speaker-1',
        consentRef: 'local-owner-doubao-voice',
        params: {'format': 'mp3', 'sample_rate': 24000},
      ),
    );
    expect((await profiles.get(ai: AiId.parse('ai1'))).isErr, isTrue);
    final spoken = await gateway.speak(ai: AiId.parse('ai1'), text: '你好');
    expect(spoken.value.spoken, isTrue);
    final profile = (await profiles.get(ai: AiId.parse('ai1'))).value;
    expect(profile.provider, 'doubao');
    expect(profile.voiceId, 'speaker-1');
    expect(profile.consentRef, 'local-owner-doubao-voice');
    // 第二次不会重建 revision。
    await gateway.speak(ai: AiId.parse('ai1'), text: '再见');
    expect((await profiles.get(ai: AiId.parse('ai1'))).value.revision, 1);
  });
}
