import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/net/direct_voice_api.dart';
import 'package:flutter_test/flutter_test.dart';

const _asrKey = 'asr-test-secret';
const _ttsKey = 'tts-test-secret';

DirectAsrConfig _asrConfig({String model = 'asr-model-explicit'}) =>
    DirectAsrConfig(
      endpoint: 'https://asr.example.test/v1/audio/transcriptions',
      model: model,
      apiKey: _asrKey,
    );

DirectTtsConfig _ttsConfig({
  String model = 'tts-model-explicit',
  String voice = 'fixed-voice-explicit',
}) => DirectTtsConfig(
  endpoint: 'https://tts.example.test/v1/audio/speech',
  model: model,
  apiKey: _ttsKey,
  voice: voice,
  responseFormat: 'wav',
  mime: 'audio/wav',
);

Uint8List _wav() {
  final bytes = Uint8List(44 + 32);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVE'.codeUnits);
  return bytes;
}

DirectVoiceResponse _json(String value, {int statusCode = 200}) =>
    DirectVoiceResponse(
      statusCode: statusCode,
      headers: const {'content-type': 'application/json'},
      body: Uint8List.fromList(utf8.encode(value)),
    );

class _FakeTransport implements DirectVoiceTransport {
  final requests = <DirectVoiceRequest>[];
  final responses = <DirectVoiceResponse>[];
  bool closed = false;

  @override
  Future<DirectVoiceResponse> send(DirectVoiceRequest request) async {
    requests.add(request);
    if (responses.isEmpty) throw StateError('missing fake response');
    return responses.removeAt(0);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  test(
    'ASR and TTS use only their explicit endpoints, models and fixed voice',
    () async {
      final transport = _FakeTransport()
        ..responses.addAll([
          _json('{"text":"离线转写"}'),
          DirectVoiceResponse(
            statusCode: 200,
            headers: const {'content-type': 'audio/wav'},
            body: Uint8List.fromList([82, 73, 70, 70, 1, 2, 3]),
          ),
        ]);
      final api = DirectVoiceApi(
        asr: _asrConfig(),
        tts: _ttsConfig(),
        transport: transport,
      );
      addTearDown(api.close);

      expect(await api.transcribe(_wav(), mime: 'audio/wav'), '离线转写');
      final asr = transport.requests.single;
      expect(asr.uri, Uri.parse(_asrConfig().endpoint));
      expect(asr.headers['authorization'], 'Bearer $_asrKey');
      expect(asr.headers['accept-encoding'], 'identity');
      expect(
        asr.headers['content-type'],
        startsWith('multipart/form-data; boundary='),
      );
      final multipart = latin1.decode(asr.body);
      expect(multipart, contains('name="model"\r\n\r\nasr-model-explicit\r\n'));
      expect(multipart, contains('filename="utterance.wav"'));
      expect(multipart, contains('RIFF'));

      final speech = await api.synthesize('只读这句话');
      expect(speech.mime, 'audio/wav');
      expect(speech.bytes, [82, 73, 70, 70, 1, 2, 3]);
      final tts = transport.requests[1];
      expect(tts.uri, Uri.parse(_ttsConfig().endpoint));
      expect(tts.headers['authorization'], 'Bearer $_ttsKey');
      expect(tts.headers['content-type'], 'application/json');
      expect(jsonDecode(utf8.decode(tts.body)), {
        'model': 'tts-model-explicit',
        'voice': 'fixed-voice-explicit',
        'input': '只读这句话',
        'response_format': 'wav',
      });
      expect(transport.requests, hasLength(2));
    },
  );

  test('blank ASR/TTS models or voice are rejected instead of defaulted', () {
    expect(() => _asrConfig(model: ' '), throwsArgumentError);
    expect(() => _ttsConfig(model: ''), throwsArgumentError);
    expect(() => _ttsConfig(voice: ' '), throwsArgumentError);
  });

  test('provider failures are bounded and never expose credentials', () async {
    final transport = _FakeTransport()
      ..responses.add(_json('{"error":"$_asrKey"}', statusCode: 401));
    final api = DirectVoiceApi(
      asr: _asrConfig(),
      tts: _ttsConfig(),
      transport: transport,
    );
    addTearDown(api.close);

    await expectLater(
      api.transcribe(_wav(), mime: 'audio/wav'),
      throwsA(
        isA<DirectVoiceException>()
            .having((error) => error.kind, 'kind', DirectVoiceFailure.rejected)
            .having(
              (error) => error.toString(),
              'safe message',
              isNot(anyOf(contains(_asrKey), contains('asr.example.test'))),
            ),
      ),
    );
  });

  test('malformed ASR text and wrong TTS MIME are invalid responses', () async {
    final transport = _FakeTransport()
      ..responses.addAll([
        _json('{"text":" "}'),
        DirectVoiceResponse(
          statusCode: 200,
          headers: const {'content-type': 'audio/mpeg'},
          body: Uint8List.fromList([1, 2, 3]),
        ),
      ]);
    final api = DirectVoiceApi(
      asr: _asrConfig(),
      tts: _ttsConfig(),
      transport: transport,
    );
    addTearDown(api.close);

    await expectLater(
      api.transcribe(_wav(), mime: 'audio/wav'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidResponse,
        ),
      ),
    );
    await expectLater(
      api.synthesize('test'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.invalidResponse,
        ),
      ),
    );
  });

  test(
    'close aborts future use and closes only the direct transport',
    () async {
      final transport = _FakeTransport();
      final api = DirectVoiceApi(
        asr: _asrConfig(),
        tts: _ttsConfig(),
        transport: transport,
      );
      await api.close();
      expect(transport.closed, isTrue);
      await expectLater(
        api.synthesize('not sent'),
        throwsA(
          isA<DirectVoiceException>().having(
            (error) => error.kind,
            'kind',
            DirectVoiceFailure.closed,
          ),
        ),
      );
      expect(transport.requests, isEmpty);
    },
  );

  test('close completes an accepted in-flight request as closed', () async {
    final transport = _NeverTransport();
    final api = DirectVoiceApi(
      asr: _asrConfig(),
      tts: _ttsConfig(),
      transport: transport,
      timeout: const Duration(seconds: 30),
    );
    final pending = api.synthesize('accepted but never played');
    await transport.started.future.timeout(const Duration(seconds: 2));
    final rejection = expectLater(
      pending,
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.closed,
        ),
      ),
    );
    await api.close();
    await rejection.timeout(const Duration(milliseconds: 100));
    expect(transport.closeCalls, 1);
  });

  test('one deadline covers a transport that never completes', () async {
    final transport = _NeverTransport();
    final api = DirectVoiceApi(
      asr: _asrConfig(),
      tts: _ttsConfig(),
      transport: transport,
      timeout: const Duration(milliseconds: 10),
    );
    addTearDown(api.close);
    await expectLater(
      api.synthesize('not played'),
      throwsA(
        isA<DirectVoiceException>().having(
          (error) => error.kind,
          'kind',
          DirectVoiceFailure.timeout,
        ),
      ),
    );
  });
}

class _NeverTransport implements DirectVoiceTransport {
  final started = Completer<void>();
  int closeCalls = 0;

  @override
  Future<DirectVoiceResponse> send(DirectVoiceRequest request) {
    if (!started.isCompleted) started.complete();
    return Completer<DirectVoiceResponse>().future;
  }

  @override
  Future<void> close() async {
    closeCalls++;
  }
}
