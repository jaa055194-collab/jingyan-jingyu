import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_message_api.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'support/voice_wav_fixture.dart';

const transcriptionPath = '/api/v1/voice/transcription';

void main() {
  late HttpServer server;
  late HostConnection session;
  late VoiceTranscriptionApi api;
  late Future<void> Function(HttpRequest) respond;
  late List<(String, String, String, String?)> requests;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests = [];
    session = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'transcription-fixture-token',
    );
    api = VoiceTranscriptionApi(session);
    respond = (request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'text': '合成转写结果'}));
      await request.response.close();
    };
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      requests.add((
        request.method,
        request.uri.toString(),
        raw,
        request.headers.value(HttpHeaders.authorizationHeader),
      ));
      await respond(request);
    });
  });

  tearDown(() async {
    await session.close();
    await server.close(force: true);
  });

  test('posts the exact WAV envelope and parses the text', () async {
    final bytes = wavPcm(samples: 1600);
    final result = await api.transcribe(bytes: bytes);
    expect(result.text, '合成转写结果');
    expect(result.confidence, isNull);
    expect(requests, hasLength(1));
    final (method, uri, raw, auth) = requests.single;
    expect(method, 'POST');
    expect(uri, transcriptionPath);
    expect(auth, 'Bearer transcription-fixture-token');
    final body = jsonDecode(raw) as Map<String, Object?>;
    expect(body, {
      'mime': 'audio/wav',
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
      'dataBase64': base64Encode(bytes),
    });
  });

  test('accepts the maximum 60 s clip and rejects a valid WAV above the 2 MiB bound', () async {
    final maxClip = wavPcm(samples: 960000); // 60 s, 16 kHz mono 16-bit PCM
    expect(maxClip.length, 1920044);
    expect(maxClip.length, lessThanOrEqualTo(VoiceTranscriptionApi.maxBytes));
    final result = await api.transcribe(bytes: maxClip);
    expect(result.text, '合成转写结果');
    expect(requests, hasLength(1));
    final body = jsonDecode(requests.single.$3) as Map<String, Object?>;
    expect(body['mime'], 'audio/wav');
    expect(body['size'], maxClip.length);

    // A structurally valid WAV just over 2 MiB is rejected before any request.
    final tooLong = wavPcm(samples: 1048577);
    expect(tooLong.length, greaterThan(VoiceTranscriptionApi.maxBytes));
    await expectLater(api.transcribe(bytes: tooLong), throwsFormatException);
    expect(requests, hasLength(1));
  });

  test('parses an optional confidence inside its bounds', () async {
    respond = (request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'text': ' 你好 ', 'confidence': 0.9}));
      await request.response.close();
    };
    final result = await api.transcribe(bytes: wavPcm(samples: 160));
    expect(result.text, '你好');
    expect(result.confidence, 0.9);
  });

  test('rejects malformed audio before any request', () async {
    for (final bytes in <Uint8List>[
      Uint8List(0),
      Uint8List(44),
      Uint8List(VoiceTranscriptionApi.maxBytes + 1),
      Uint8List.fromList([...wavPcm(samples: 16)]..setAll(0, 'JUNK'.codeUnits)),
    ]) {
      await expectLater(api.transcribe(bytes: bytes), throwsFormatException);
    }
    expect(requests, isEmpty);
  });

  test('strict DTO rejects bad response shapes', () async {
    for (final body in <Object>[
      <String, Object?>{},
      {'text': ''},
      {'text': '   '},
      {'text': 42},
      {'text': 'ok', 'confidence': 1.5},
      {'text': 'ok', 'confidence': 'high'},
      {'text': 'ok', 'degraded': false},
      {'text': 'ok', 'confidence': 0.5, 'path': '/x'},
      {'text': 'x' * (VoiceTranscription.maxTextLength + 1)},
    ]) {
      respond = (request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(body));
        await request.response.close();
      };
      await expectLater(
        api.transcribe(bytes: wavPcm(samples: 160)),
        throwsFormatException,
        reason: 'reject $body',
      );
    }
  });

  test('host failures are classified by code', () async {
    for (final (status, failure) in [
      (401, FailureCode.unauthenticated),
      (403, FailureCode.forbidden),
      (503, FailureCode.unavailable),
    ]) {
      respond = (request) async {
        request.response.statusCode = status;
        request.response.write('{"error":"unavailable"}');
        await request.response.close();
      };
      await expectLater(
        api.transcribe(bytes: wavPcm(samples: 160)),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'failure',
            failure,
          ),
        ),
      );
    }
  });
}