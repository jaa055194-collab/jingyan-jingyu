import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/voice/doubao_asr_adapter.dart';
import 'package:jingyu_host/src/voice/doubao_voice_config.dart';
import 'package:jingyu_host/src/voice/doubao_ws_protocol.dart';
import 'package:test/test.dart';

Uint8List _i32(int value) {
  final data = ByteData(4)..setInt32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Uint8List _u32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

/// 服务端 full response：header + sequence + payload size + gzip payload。
Uint8List _serverResponse({
  required int flags,
  required int sequence,
  required Map<String, Object?> payload,
}) {
  final body = gzip.encode(utf8.encode(jsonEncode(payload)));
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte((DoubaoMessageType.fullServerResponse << 4) | flags)
        ..addByte(0x11) // JSON + gzip
        ..addByte(0)
        ..add(_i32(sequence))
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

Uint8List _serverError(int code, String message) {
  final body = utf8.encode(message);
  return (BytesBuilder()
        ..addByte(0x11)
        ..addByte((DoubaoMessageType.error << 4) | 0)
        ..addByte(0x10)
        ..addByte(0)
        ..add(_u32(code))
        ..add(_u32(body.length))
        ..add(body))
      .takeBytes();
}

/// 构造 16-bit PCM 的 WAV 容器（WAV 字段一律小端）。
Uint8List _wav(Uint8List pcm, {int sampleRate = 16000, int channels = 1}) {
  Uint8List le32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.little);
    return data.buffer.asUint8List();
  }

  Uint8List le16(int value) {
    final data = ByteData(2)..setUint16(0, value, Endian.little);
    return data.buffer.asUint8List();
  }

  final header = BytesBuilder()
    ..add(utf8.encode('RIFF'))
    ..add(le32(36 + pcm.length))
    ..add(utf8.encode('WAVE'))
    ..add(utf8.encode('fmt '))
    ..add(le32(16))
    ..add(le16(1)) // PCM
    ..add(le16(channels))
    ..add(le32(sampleRate))
    ..add(le32(sampleRate * channels * 2))
    ..add(le16(channels * 2))
    ..add(le16(16))
    ..add(utf8.encode('data'))
    ..add(le32(pcm.length))
    ..add(pcm);
  return header.takeBytes();
}

class _Received {
  _Received(this.headers, this.frame);
  final Map<String, String> headers;
  final DoubaoFrame frame;
}

class _FakeAsrServer {
  late HttpServer server;
  final List<_Received> received = <_Received>[];
  final List<Map<String, String>> handshakes = <Map<String, String>>[];
  int connections = 0;
  bool failWithError = false;
  final Completer<void> _audioFinished = Completer<void>();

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
      final frames = <DoubaoFrame>[];
      socket.listen((data) {
        if (data is! List<int>) return;
        final frame = DoubaoBinaryProtocol.decodeFrame(
          Uint8List.fromList(data),
        );
        received.add(_Received(headers, frame));
        frames.add(frame);
        if (frame.isLast) {
          if (failWithError) {
            socket.add(_serverError(45000151, 'audio format invalid'));
          } else {
            socket
              ..add(
                _serverResponse(
                  flags: DoubaoMessageFlags.positiveSequence,
                  sequence: 2,
                  payload: const {
                    'result': {'text': '你好，'},
                  },
                ),
              )
              ..add(
                _serverResponse(
                  flags: DoubaoMessageFlags.negativeSequence,
                  sequence: -3,
                  payload: const {
                    'result': {'text': '你好，世界。'},
                  },
                ),
              );
          }
          if (!_audioFinished.isCompleted) _audioFinished.complete();
        }
      });
    });
  }

  Future<void> waitAudioFinished() => _audioFinished.future.timeout(
    const Duration(seconds: 5),
  );

  String get endpoint =>
      'ws://127.0.0.1:${server.port}/api/v3/sauc/bigmodel_nostream';

  Future<void> close() => server.close(force: true);
}

DoubaoVoiceVendorConfig _config(
  _FakeAsrServer server, {
  String apiKey = 'local-secret-token',
  String asrResourceId = 'volc.seedasr.sauc.duration',
}) => DoubaoVoiceVendorConfig(
  apiKey: apiKey,
  asrResourceId: asrResourceId,
  asrEndpoint: server.endpoint,
  defaultSpeaker: 'speaker-1',
);

void main() {
  late _FakeAsrServer server;

  setUp(() async {
    server = _FakeAsrServer();
    await server.start();
  });
  tearDown(() => server.close());

  test('streams chunked PCM over v3 protocol and returns final transcript',
      () async {
    final adapter = DoubaoWebSocketAsrAdapter(config: _config(server));
    final pcm = Uint8List.fromList(
      List<int>.generate(6400, (index) => index % 256),
    );
    final result = await adapter.transcribe(audio: _wav(pcm));
    await server.waitAudioFinished();
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(result.value.text, '你好，世界。');
    expect(server.handshakes, hasLength(1));
    final headers = server.handshakes.single;
    expect(headers['x-api-key'], 'local-secret-token');
    expect(headers['x-api-resource-id'], 'volc.seedasr.sauc.duration');
    expect(headers['x-api-request-id'], isNotEmpty);
    expect(headers['x-api-connect-id'], isNotEmpty);

    final frames = server.received.map((r) => r.frame).toList();
    expect(frames, isNotEmpty);
    final first = frames.first;
    expect(first.messageType, DoubaoMessageType.fullClientRequest);
    expect(first.hasEvent, isFalse);
    expect(first.sequence, 1);
    final metadata = jsonDecode(utf8.decode(first.payload)) as Map;
    expect((metadata['audio'] as Map)['format'], 'pcm');
    expect((metadata['audio'] as Map)['rate'], 16000);
    expect((metadata['request'] as Map)['model_name'], 'bigmodel');
    final audioFrames = frames.skip(1).toList();
    expect(audioFrames, hasLength(2));
    expect(audioFrames[0].sequence, 2);
    expect(audioFrames[1].sequence, -3);
    expect(audioFrames[1].isLast, isTrue);
    expect(first.payload, isNot(contains('top-secret')));
  });

  test('rejects non-16kHz WAV without opening a connection', () async {
    final adapter = DoubaoWebSocketAsrAdapter(config: _config(server));
    final pcm = Uint8List.fromList(const [0, 0, 0, 0]);
    final result = await adapter.transcribe(
      audio: _wav(pcm, sampleRate: 44100),
    );
    expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    expect(server.connections, 0);
  });

  test('rejects raw PCM over the 60s budget', () async {
    final adapter = DoubaoWebSocketAsrAdapter(config: _config(server));
    final tooLong = Uint8List.fromList(
      List<int>.filled(16000 * 2 * 61, 0),
    );
    final result = await adapter.transcribe(audio: tooLong);
    expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    expect(server.connections, 0);
  });

  test('missing api key fails closed without connecting', () async {
    final adapter = DoubaoWebSocketAsrAdapter(
      config: _config(server, apiKey: ''),
    );
    final result = await adapter.transcribe(
      audio: Uint8List.fromList(const [0, 0]),
    );
    expect(result.failureOrNull?.code, FailureCode.unavailable);
    expect(server.connections, 0);
  });

  test('vendor error frame maps to unavailable without leaking credentials',
      () async {
    server.failWithError = true;
    final adapter = DoubaoWebSocketAsrAdapter(
      config: _config(server, apiKey: 'top-secret-token'),
    );
    final result = await adapter.transcribe(
      audio: _wav(Uint8List.fromList(List<int>.generate(6400, (i) => i))),
    );
    expect(result.failureOrNull?.code, FailureCode.unavailable);
    expect(result.toString().contains('top-secret-token'), isFalse);
    expect(
      result.failureOrNull!.details.toString().contains('top-secret-token'),
      isFalse,
    );
  });

  test('uses configured ASR endpoint and resource id', () async {
    final adapter = DoubaoWebSocketAsrAdapter(
      config: _config(server, asrResourceId: 'volc.seedasr.sauc.concurrent'),
    );
    final result = await adapter.transcribe(
      audio: _wav(Uint8List.fromList(List<int>.generate(3200, (i) => i))),
    );
    expect(result.isOk, isTrue);
    expect(
      server.handshakes.single['x-api-resource-id'],
      'volc.seedasr.sauc.concurrent',
    );
  });
}
