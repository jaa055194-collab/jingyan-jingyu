import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/direct_doubao_voice_api.dart';
import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

DirectDoubaoVoiceConfig _config() => DirectDoubaoVoiceConfig(
  apiKey: 'doubao-test-secret',
  asrEndpoint: 'wss://asr.example/v3/sauc/Moonshot_nostream',
  asrResourceId: 'volc.seedasr.sauc.concurrent',
  ttsEndpoint: 'wss://tts.example/v3/tts/bidirection',
  ttsResourceId: 'seed-tts-2.0',
  voice: 'owner-fixed-voice',
  model: 'seed-tts-2.0-standard',
  format: 'mp3',
  sampleRate: 24000,
);

Uint8List _wav({int bytes = 6400}) {
  final pcm = Uint8List(bytes);
  final header = BytesBuilder()
    ..add(utf8.encode('RIFF'))
    ..add(_le32(36 + pcm.length))
    ..add(utf8.encode('WAVE'))
    ..add(utf8.encode('fmt '))
    ..add(_le32(16))
    ..add(_le16(1))
    ..add(_le16(1))
    ..add(_le32(16000))
    ..add(_le32(32000))
    ..add(_le16(2))
    ..add(_le16(16))
    ..add(utf8.encode('data'))
    ..add(_le32(pcm.length))
    ..add(pcm);
  return header.takeBytes();
}

Uint8List _le32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.little);
  return data.buffer.asUint8List();
}

Uint8List _le16(int value) {
  final data = ByteData(2)..setUint16(0, value, Endian.little);
  return data.buffer.asUint8List();
}

Uint8List _i32(int value) {
  final data = ByteData(4)..setInt32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _u32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _serverResponse(Map<String, Object?> payload) {
  final body = gzip.encode(utf8.encode(jsonEncode(payload)));
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte(
          (DirectDoubaoMessageType.fullServerResponse << 4) |
              DirectDoubaoMessageFlags.positiveSequence,
        )
        ..addByte(0x11)
        ..addByte(0)
        ..add(_i32(1))
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

Uint8List _serverEvent(
  int event, {
  String sessionId = '',
  Map<String, Object?> payload = const <String, Object?>{},
}) {
  final sid = utf8.encode(sessionId);
  final body = utf8.encode(jsonEncode(payload));
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte(
          (DirectDoubaoMessageType.fullServerResponse << 4) |
              DirectDoubaoMessageFlags.withEvent,
        )
        ..addByte(0x10)
        ..addByte(0)
        ..add(_i32(event))
        ..add(_u32(sid.length))
        ..add(sid)
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

Uint8List _serverAudio(List<int> audio, {String sessionId = 'session-1'}) {
  final sid = utf8.encode(sessionId);
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte(
          (DirectDoubaoMessageType.audioOnlyServer << 4) |
              DirectDoubaoMessageFlags.withEvent,
        )
        ..addByte(0)
        ..addByte(0)
        ..add(_i32(DirectDoubaoEventType.ttsResponse))
        ..add(_u32(sid.length))
        ..add(sid)
        ..add(_u32(audio.length))
        ..add(audio))
      .takeBytes();
}

class _FakeSocket implements DirectDoubaoSocket {
  _FakeSocket();

  final controller = StreamController<List<int>>();
  final frames = <DirectDoubaoFrame>[];
  final handshakes = <Map<String, String>>[];
  int closeCalls = 0;
  void Function(DirectDoubaoFrame frame, _FakeSocket socket)? onFrame;

  void addServerFrame(List<int> frame) => controller.add(frame);

  @override
  void add(List<int> frame) {
    final decoded = DirectDoubaoBinaryProtocol.decodeFrame(
      Uint8List.fromList(frame),
    );
    frames.add(decoded);
    onFrame?.call(decoded, this);
  }

  @override
  Stream<List<int>> get stream => controller.stream;

  @override
  Future<void> close() async {
    closeCalls++;
    if (!controller.isClosed) await controller.close();
  }
}

class _Connector {
  final sockets = <_FakeSocket>[];
  Completer<_FakeSocket>? gate;
  void Function(_FakeSocket socket)? configure;
  int calls = 0;

  Future<DirectDoubaoSocket> connect(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
  }) async {
    calls++;
    final socket = _FakeSocket();
    final normalized = <String, String>{
      for (final entry in headers.entries) entry.key.toLowerCase(): entry.value,
    };
    socket.handshakes.add({...normalized, 'endpoint': uri.toString()});
    sockets.add(socket);
    configure?.call(socket);
    final waiter = gate;
    return waiter == null ? socket : waiter.future;
  }
}

Future<void> _pump() async {
  await Future<void>.delayed(const Duration(milliseconds: 2));
}

void main() {
  test(
    'explicit Doubao config validates WSS endpoints and redacts its key',
    () {
      final config = _config();
      expect(config.toString(), isNot(contains('doubao-test-secret')));
      expect(config.sampleRate, 24000);

      for (final endpoint in [
        'https://asr.example/socket',
        'ws://asr.example/socket',
        '',
      ]) {
        expect(
          () => DirectDoubaoVoiceConfig(
            apiKey: 'key',
            asrEndpoint: endpoint,
            asrResourceId: 'asr-resource',
            ttsEndpoint: 'wss://tts.example/socket',
            ttsResourceId: 'tts-resource',
            voice: 'voice',
            model: 'model',
            format: 'mp3',
            sampleRate: 24000,
          ),
          throwsArgumentError,
        );
      }
      expect(
        () => DirectDoubaoVoiceConfig(
          apiKey: 'key',
          asrEndpoint: 'wss://asr.example/socket',
          asrResourceId: 'asr-resource',
          ttsEndpoint: 'wss://tts.example/socket',
          ttsResourceId: 'tts-resource',
          voice: 'voice',
          model: 'model',
          format: 'aac',
          sampleRate: 24000,
        ),
        throwsArgumentError,
      );
      expect(
        () => DirectDoubaoVoiceConfig(
          apiKey: 'key',
          asrEndpoint: 'wss://asr.example/socket',
          asrResourceId: 'asr-resource',
          ttsEndpoint: 'wss://tts.example/socket',
          ttsResourceId: 'tts-resource',
          voice: 'voice',
          model: 'model',
          format: 'mp3',
          sampleRate: 12345,
        ),
        throwsArgumentError,
      );
    },
  );

  test('ASR streams bounded WAV over WSS and reads one full result', () async {
    final connector = _Connector();
    connector.configure = (socket) {
      socket.onFrame = (frame, socket) {
        if (frame.flags & DirectDoubaoMessageFlags.negativeSequence != 0) {
          socket.addServerFrame(
            _serverResponse({
              'result': {'text': '你好，鲸言'},
            }),
          );
        }
      };
    };
    final api = DirectDoubaoVoiceApi(
      config: _config(),
      connect: connector.connect,
    );

    final text = await api.transcribe(_wav(), mime: 'audio/wav');
    expect(text, '你好，鲸言');
    expect(connector.sockets, hasLength(1));

    final socket = connector.sockets.single;
    expect(socket.handshakes.single['endpoint'], _config().asrEndpoint);
    expect(socket.handshakes.single['x-api-key'], 'doubao-test-secret');
    expect(
      socket.handshakes.single['x-api-resource-id'],
      'volc.seedasr.sauc.concurrent',
    );
    expect(socket.handshakes.single['x-api-request-id'], isNot(isEmpty));
    expect(socket.frames, hasLength(3));

    final metadata = socket.frames.first;
    expect(metadata.payloadJson(), {
      'user': {'uid': 'jingyu-android'},
      'audio': {
        'format': 'pcm',
        'codec': 'raw',
        'rate': 16000,
        'bits': 16,
        'channel': 1,
      },
      'request': {'model_name': 'seed-tts-2.0-standard'},
    });
    expect(
      jsonEncode(socket.frames.first.payload),
      isNot(contains('doubao-test-secret')),
    );

    expect(
      socket.frames[1].messageType,
      DirectDoubaoMessageType.audioOnlyRequest,
    );
    expect(socket.frames[1].sequence, 2);
    expect(socket.frames[2].sequence, -3);
    expect(
      socket.frames[2].flags & DirectDoubaoMessageFlags.negativeSequence,
      isNot(0),
    );
    expect(socket.closeCalls, 1);
  });

  test(
    'TTS drives bidirectional events and returns explicit fixed voice',
    () async {
      final connector = _Connector();
      connector.configure = (socket) {
        socket.onFrame = (frame, socket) {
          switch (frame.event) {
            case DirectDoubaoEventType.startConnection:
              socket.addServerFrame(
                _serverEvent(DirectDoubaoEventType.connectionStarted),
              );
            case DirectDoubaoEventType.startSession:
              socket.addServerFrame(
                _serverEvent(
                  DirectDoubaoEventType.sessionStarted,
                  sessionId: frame.sessionId ?? '',
                ),
              );
            case DirectDoubaoEventType.taskRequest:
              socket.addServerFrame(_serverAudio([1, 2, 3, 4]));
              socket.addServerFrame(
                _serverEvent(
                  DirectDoubaoEventType.sessionFinished,
                  sessionId: frame.sessionId ?? '',
                ),
              );
          }
        };
      };
      final api = DirectDoubaoVoiceApi(
        config: _config(),
        connect: connector.connect,
      );

      final speech = await api.synthesize('只合成这一句');
      expect(speech.bytes, [1, 2, 3, 4]);
      expect(speech.mime, 'audio/mpeg');
      expect(connector.sockets, hasLength(1));

      final socket = connector.sockets.single;
      expect(socket.handshakes.single['endpoint'], _config().ttsEndpoint);
      expect(socket.handshakes.single['x-api-key'], 'doubao-test-secret');
      expect(socket.handshakes.single['x-api-resource-id'], 'seed-tts-2.0');
      expect(socket.closeCalls, 1);

      final types = [for (final frame in socket.frames) frame.event];
      expect(types, [
        DirectDoubaoEventType.startConnection,
        DirectDoubaoEventType.startSession,
        DirectDoubaoEventType.taskRequest,
        DirectDoubaoEventType.finishSession,
        DirectDoubaoEventType.finishConnection,
      ]);
      final startSession = socket.frames[1];
      expect(startSession.sessionId, isNot(isEmpty));
      expect(startSession.payloadJson()['req_params'], {
        'speaker': 'owner-fixed-voice',
        'model': 'seed-tts-2.0-standard',
        'audio_params': {'format': 'mp3', 'sample_rate': 24000},
      });
      expect(
        jsonEncode(startSession.payload),
        isNot(contains('doubao-test-secret')),
      );
    },
  );

  test(
    'close cancels an accepted in-flight request and forbids reuse',
    () async {
      final connector = _Connector();
      final api = DirectDoubaoVoiceApi(
        config: _config(),
        connect: connector.connect,
      );
      final result = api.synthesize('cancel this speech');

      await _pump();
      final socket = connector.sockets.single;
      expect(socket.frames, isNotEmpty);

      final expectation = expectLater(
        result,
        throwsA(isA<DirectVoiceException>()),
      );
      await api.close();
      await expectation;
      expect(socket.closeCalls, 1);

      await expectLater(
        api.transcribe(_wav(), mime: 'audio/wav'),
        throwsA(
          isA<DirectVoiceException>().having(
            (error) => error.kind,
            'kind',
            DirectVoiceFailure.closed,
          ),
        ),
      );
      expect(connector.calls, 1);
    },
  );

  test('interrupt-style close cancels an accepted ASR request', () async {
    final connector = _Connector();
    final api = DirectDoubaoVoiceApi(
      config: _config(),
      connect: connector.connect,
    );
    final result = api.transcribe(_wav(), mime: 'audio/wav');

    await _pump();
    final socket = connector.sockets.single;
    expect(socket.frames, isNotEmpty);

    final expectation = expectLater(
      result,
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.closed,
        ),
      ),
    );
    await api.close();
    await expectation;
    expect(socket.closeCalls, 1);
  });

  test('invalid inputs never open a WSS connection', () async {
    final connector = _Connector();
    final api = DirectDoubaoVoiceApi(
      config: _config(),
      connect: connector.connect,
    );

    await expectLater(
      api.transcribe(Uint8List(maxVoiceUtteranceBytes + 1), mime: 'audio/wav'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidInput,
        ),
      ),
    );
    await expectLater(
      api.transcribe(Uint8List(16), mime: 'audio/mpeg'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidInput,
        ),
      ),
    );
    await expectLater(
      api.synthesize('use doubao-test-secret in text'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidInput,
        ),
      ),
    );
    expect(connector.calls, 0);
  });

  test('close resolves a pending handshake and closes a late socket', () async {
    final connector = _Connector()..gate = Completer<_FakeSocket>();
    final api = DirectDoubaoVoiceApi(
      config: _config(),
      connect: connector.connect,
    );
    final result = api.synthesize('handshake is still pending');
    await _pump();
    expect(connector.calls, 1);

    final expectation = expectLater(
      result.timeout(const Duration(milliseconds: 100)),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.closed,
        ),
      ),
    );
    await api.close();
    await expectation;

    connector.gate!.complete(connector.sockets.single);
    await _pump();
    expect(connector.sockets.single.closeCalls, 1);
  });

  test('oversized ASR text and TTS audio are rejected', () async {
    final asrConnector = _Connector();
    asrConnector.configure = (socket) {
      socket.onFrame = (frame, socket) {
        if (frame.flags & DirectDoubaoMessageFlags.negativeSequence != 0) {
          socket.addServerFrame(
            _serverResponse({
              'result': {'text': 'a' * (maxVoiceTranscriptChars + 1)},
            }),
          );
        }
      };
    };
    final asr = DirectDoubaoVoiceApi(
      config: _config(),
      connect: asrConnector.connect,
    );
    await expectLater(
      asr.transcribe(_wav(), mime: 'audio/wav'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidResponse,
        ),
      ),
    );

    final ttsConnector = _Connector();
    ttsConnector.configure = (socket) {
      socket.onFrame = (frame, socket) {
        switch (frame.event) {
          case DirectDoubaoEventType.startConnection:
            socket.addServerFrame(
              _serverEvent(DirectDoubaoEventType.connectionStarted),
            );
          case DirectDoubaoEventType.startSession:
            socket.addServerFrame(
              _serverEvent(
                DirectDoubaoEventType.sessionStarted,
                sessionId: frame.sessionId ?? '',
              ),
            );
          case DirectDoubaoEventType.taskRequest:
            socket.addServerFrame(
              _serverAudio(List<int>.filled(maxVoiceUtteranceBytes + 1, 1)),
            );
        }
      };
    };
    final tts = DirectDoubaoVoiceApi(
      config: _config(),
      connect: ttsConnector.connect,
    );
    await expectLater(
      tts.synthesize('bounded result'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidResponse,
        ),
      ),
    );
  });
}
